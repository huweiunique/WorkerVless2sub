# XHTTP 优选流水线共享基础函数（无敏感凭据、无硬编码地区）。

$script:CloudflareIpv4Networks = @(
    '173.245.48.0/20', '103.21.244.0/22', '103.22.200.0/22', '103.31.4.0/22',
    '141.101.64.0/18', '108.162.192.0/18', '190.93.240.0/20', '188.114.96.0/20',
    '197.234.240.0/22', '198.41.128.0/17', '162.158.0.0/15', '104.16.0.0/13',
    '104.24.0.0/14', '172.64.0.0/13', '131.0.72.0/22'
) | ForEach-Object { [Net.IPNetwork]::Parse($_) }

function Get-XhttpMedian {
    param([double[]]$Values)
    if (!$Values -or $Values.Count -eq 0) { return 0.0 }
    $sorted = @($Values | Sort-Object)
    $mid = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
    return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

function Save-XhttpFile {
    param([string]$Path, [string[]]$Lines)
    $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $parent = Split-Path -Parent $target
    if ($parent) { [void][IO.Directory]::CreateDirectory($parent) }
    $temp = "$target.$([guid]::NewGuid().ToString('N')).tmp"
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    try {
        [IO.File]::WriteAllLines($temp, [string[]]$Lines, $utf8NoBom)
        [IO.File]::Move($temp, $target, $true)
    }
    finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Test-FreshFile {
    param([string]$Path, [double]$Hours)
    if (!$Path -or !(Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    return (Get-Item -LiteralPath $Path).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddHours(-$Hours)
}

function Test-CloudflareIpv4 {
    param([string]$Ip)
    if ([string]::IsNullOrWhiteSpace($Ip)) { return $false }
    $trimmed = $Ip.Trim()
    if ($trimmed -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $false }
    $addr = $null
    if (![ipaddress]::TryParse($trimmed, [ref]$addr) -or $addr.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { return $false }
    if ($addr.ToString() -ne $trimmed) { return $false }
    foreach ($net in $script:CloudflareIpv4Networks) {
        if ($net.Contains($addr)) { return $true }
    }
    return $false
}

function Test-SafeHttpsUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url) -or $Url -match '[\s\r\n]') { return $false }
    $check = $Url.Replace('{bytes}', '1000000')
    $uri = $null
    if (![uri]::TryCreate($check, [UriKind]::Absolute, [ref]$uri)) { return $false }
    return $uri.Scheme -ceq 'https' -and -not [string]::IsNullOrWhiteSpace($uri.Host) -and -not $uri.UserInfo
}

function New-ProbeListener {
    $listener = [Net.Sockets.TcpListener]::new([ipaddress]::Loopback, 0)
    $listener.ExclusiveAddressUse = $true
    $listener.Start()
    return $listener
}

function Wait-XhttpPortHeadroom {
    param([scriptblock]$ReadPorts, [scriptblock]$Sleep = { param($seconds) Start-Sleep -Seconds $seconds })
    $result = [pscustomobject]@{ Checked=$false; Free=$null; Total=$null; Degraded=$false }
    if (!$ReadPorts) {
        if ($env:OS -ne 'Windows_NT') { return $result }
        $ReadPorts = {
            $setting = Get-NetTCPSetting -SettingName Internet -ErrorAction Stop
            $first = [int]$setting.DynamicPortRangeStartPort
            $total = [int]$setting.DynamicPortRangeNumberOfPorts
            if ($first -lt 1 -or $total -lt 1) { throw '动态端口范围无效' }
            $used = @(Get-NetTCPConnection -ErrorAction Stop |
                Where-Object { $_.LocalPort -ge $first -and $_.LocalPort -lt ($first + $total) } |
                Select-Object -ExpandProperty LocalPort -Unique).Count
            @{ Free=$total - $used; Total=$total }
        }
    }
    for ($check = 1; $check -le 5; $check++) {
        try {
            $ports = & $ReadPorts
            if ($ports.Total -lt 1 -or $null -eq $ports.Free) { throw '动态端口数据无效' }
        }
        catch {
            $result.Degraded = $true
            return $result
        }
        if ($ports.Free -ge [math]::Ceiling($ports.Total / 4)) {
            $result.Checked = $true
            $result.Free = $ports.Free
            $result.Total = $ports.Total
            return $result
        }
        if ($check -lt 5) { & $Sleep 15 }
    }
    throw [TimeoutException]::new("等待 60 秒后动态端口余量仍仅 $($ports.Free)/$($ports.Total)，停止探测")
}

function Test-XhttpBatchAnomaly {
    param([object[]]$Rows, [int]$MinSamples = 10, [double]$MinFullPassRate = 0.10)
    if (!$Rows.Count -or $Rows.Count -lt $MinSamples) { return $false }
    $full = @($Rows | Where-Object { [int]$_.Rounds -ge 1 -and [int]$_.OK -eq [int]$_.Rounds }).Count
    return ($full / $Rows.Count) -lt $MinFullPassRate
}

function Test-XhttpLatencyQualified {
    param($Row, [double]$MaxWarmLatency)
    $warm = [double]$Row.Warm
    $cold = [double]$Row.Cold
    $jitter = [double]$Row.Jitter
    return [int]$Row.Rounds -ge 1 -and [int]$Row.OK -eq [int]$Row.Rounds -and
        [double]::IsFinite($warm) -and $warm -gt 0 -and $warm -le $MaxWarmLatency -and
        [double]::IsFinite($cold) -and $cold -gt 0 -and $cold -le 1500 -and
        [double]::IsFinite($jitter) -and $jitter -le [math]::Min(350.0, $warm)
}

function Get-XhttpDownloadRounds {
    param($Row)
    if ($Row.PSObject.Properties['DownloadRounds'] -and [int]$Row.DownloadRounds -gt 0) {
        return [int]$Row.DownloadRounds
    }
    return [int]$Row.Rounds
}

function Test-XhttpDownloadQualified {
    param($Row, [double]$MinSpeed)
    $dlRounds = Get-XhttpDownloadRounds -Row $Row
    $sustained = if ("$($Row.Sustained)" -ne '') { [double]$Row.Sustained } else { [double]$Row.Speed }
    $worst = if ("$($Row.Worst)" -ne '') { [double]$Row.Worst } else { $sustained }
    return $dlRounds -gt 0 -and [int]$Row.Downloads -ge [math]::Ceiling(2.0 * $dlRounds / 3.0) -and
        [double]::IsFinite($sustained) -and $sustained -ge $MinSpeed -and
        [double]::IsFinite($worst) -and $worst -ge $MinSpeed / 2.0
}

function Get-XhttpPeakPenalizedRegions {
    param([object[]]$Rows, [double]$MinSpeed = 5, [double]$MaxWarmLatency = 300, [int]$MinRegionSamples = 3)
    $regions = @{}
    $anyQualified = $false
    foreach ($row in $Rows) {
        $region = if ($row -and $row.PSObject.Properties['Region']) { "$($row.Region)".Trim().ToUpperInvariant() } else { '' }
        if ($region -cnotmatch '^[A-Z]{3}$') { continue }
        if ($row.PSObject.Properties['Attempts'] -and "$($row.Attempts)" -ne '' -and [int]$row.Attempts -le 0) { continue }
        if (!$regions.ContainsKey($region)) { $regions[$region] = @{ Total = 0; Qualified = 0 } }
        $regions[$region].Total++
        if ((Test-XhttpLatencyQualified -Row $row -MaxWarmLatency $MaxWarmLatency) -and
            (Test-XhttpDownloadQualified -Row $row -MinSpeed $MinSpeed)) {
            $regions[$region].Qualified++
            $anyQualified = $true
        }
    }
    $penalized = @{}
    if (!$anyQualified) { return $penalized }
    foreach ($region in $regions.Keys) {
        if ($regions[$region].Total -ge $MinRegionSamples -and $regions[$region].Qualified -eq 0) {
            $penalized[$region] = $true
        }
    }
    return $penalized
}

function Test-ColoMapFresh {
    param([object[]]$Rows, [double]$TtlHours = 47, [DateTime]$NowUtc = [DateTime]::UtcNow)
    if (!$Rows -or $Rows.Count -eq 0) { return $false }
    $cutoff = $NowUtc.AddHours(-$TtlHours)
    $latestCensus = [DateTime]::MinValue
    foreach ($row in $Rows) {
        $src = if ($row.PSObject.Properties['Source'] -and $row.Source) { "$($row.Source)" } else { 'census' }
        if ($src -ne 'census') { continue }
        $stampText = if ($row.PSObject.Properties['UpdatedUtc']) { "$($row.UpdatedUtc)" } else { '' }
        $parsed = [DateTime]::MinValue
        if ([DateTime]::TryParse($stampText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
            $utc = $parsed.ToUniversalTime()
            if ($utc -gt $latestCensus) { $latestCensus = $utc }
        }
    }
    return $latestCensus -gt $cutoff
}

function Merge-ColoMapRows {
    param([object[]]$ExistingRows, [object[]]$FreshCensusRows, [object[]]$ProbeReportRows,
        [DateTime]$NowUtc = [DateTime]::UtcNow, [double]$MaxProbeLatency = 400)
    $byIp = [ordered]@{}
    $stamp = $NowUtc.ToString('o')
    $probeCutoff = $NowUtc.AddHours(-168)

    foreach ($row in $FreshCensusRows) {
        if ($row.IP) { $byIp[$row.IP] = $row }
    }
    foreach ($old in $ExistingRows) {
        if (!$old.IP -or $byIp.Contains($old.IP)) { continue }
        if ($old.Source -ne 'probe') {
            if (!$FreshCensusRows.Count) { $byIp[$old.IP] = $old }
            continue
        }
        $dt = [DateTime]::MinValue
        $lat = 0.0
        if ([double]::TryParse($old.Latency, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$lat) -and
            [double]::IsFinite($lat) -and $lat -gt 0 -and $lat -le $MaxProbeLatency -and
            [DateTime]::TryParse("$($old.UpdatedUtc)", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$dt) -and
            $dt.ToUniversalTime() -ge $probeCutoff) {
            $byIp[$old.IP] = $old
        }
    }

    foreach ($r in $ProbeReportRows) {
        if ([int]$r.Rounds -lt 1 -or [int]$r.OK -ne [int]$r.Rounds) { continue }
        $ip = "$($r.IP)".Trim()
        $reg = "$($r.Region)".Trim().ToUpperInvariant()
        if ($reg -notmatch '^[A-Z]{3}$' -or !(Test-CloudflareIpv4 -Ip $ip)) { continue }
        if ($byIp.Contains($ip) -and $byIp[$ip].Source -ne 'probe') { continue }
        $value = if ("$($r.Warm)" -ne '') { $r.Warm } else { $r.Latency }
        $lat = 0.0
        if (![double]::TryParse($value, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$lat) -or
            ![double]::IsFinite($lat) -or $lat -le 0 -or $lat -gt $MaxProbeLatency) { continue }
        $byIp[$ip] = [pscustomobject]@{
            IP         = $ip
            Subnet     = ($ip -replace '\.\d+$', '')
            Region     = $reg
            Latency    = [math]::Round($lat, 2)
            Source     = 'probe'
            UpdatedUtc = $stamp
        }
    }
    return @($byIp.Values)
}

function Get-RareColoExpansionIps {
    param([object[]]$MapRows, [int]$RarePrefixLimit = 4, [int]$HostsPerPrefix = 4, [object[]]$ArchiveRows = @())
    $existing = [Collections.Generic.HashSet[string]]::new()
    $covered = @{}
    $targets = [ordered]@{}
    foreach ($row in $MapRows) {
        [void]$existing.Add($row.IP)
        $covered[$row.IP -replace '\.\d+$', ''] = $true
    }
    foreach ($grp in ($MapRows | Group-Object Region)) {
        if ($grp.Name -notmatch '^[A-Z]{3}$') { continue }
        $prefixes = @($grp.Group | Select-Object -ExpandProperty Subnet -Unique)
        if ($prefixes.Count -gt $RarePrefixLimit) { continue }
        foreach ($prefix in $prefixes) { $targets[$prefix] = @() }
    }
    foreach ($row in $ArchiveRows) {
        if (!(Test-CloudflareIpv4 -Ip $row.IP)) { continue }
        $prefix = $row.IP -replace '\.\d+$', ''
        if ($covered.ContainsKey($prefix)) { continue }
        if (!$targets.Contains($prefix)) { $targets[$prefix] = @() }
        $targets[$prefix] += $row.IP
    }
    foreach ($prefix in $targets.Keys) {
        $added = 0
        foreach ($ip in $targets[$prefix]) {
            if ($added -ge $HostsPerPrefix) { break }
            if ($existing.Add($ip)) { $ip; $added++ }
        }
        if ($added -ge $HostsPerPrefix) { continue }
        $hosts = 2..253 | Where-Object { !$existing.Contains("$prefix.$_") } | Get-Random -Count ($HostsPerPrefix - $added)
        foreach ($number in $hosts) {
            $ip = "$prefix.$number"
            if (Test-CloudflareIpv4 -Ip $ip) { $ip }
        }
    }
}

function Select-ByRegion {
    param([object[]]$Candidates, [int]$Count)
    $seen = @{}
    $tickets = foreach ($item in @($Candidates)) {
        if (!$item) { continue }
        $region = [string]$item.Region
        $index = if ($seen.ContainsKey($region)) { [int]$seen[$region] } else { 0 }
        $seen[$region] = $index + 1
        $weight = if ($item.PSObject.Properties['Weight']) { [double]$item.Weight } else { 0.5 }
        [pscustomobject]@{ Cost = $index / [math]::Max(0.1, $weight); Item = $item }
    }
    return @($tickets | Sort-Object Cost -Stable | Select-Object -First $Count -ExpandProperty Item)
}

# 已按连接成功次数和冷热延迟排序。保留少量名额探索其他地区。
function Select-XhttpFinalists {
    param([object[]]$Candidates, [int]$Count)
    $priority = [int][math]::Ceiling(0.75 * $Count)
    $Candidates | Select-Object -First $priority
    $remaining = @($Candidates | Select-Object -Skip $priority)
    if ($remaining.Count -and $Count -gt $priority) {
        Select-ByRegion -Candidates $remaining -Count ($Count - $priority)
    }
}

# 历史名单只提供复测资格。按各 IP 上次入榜时间过期，读取不会续期。
function Get-XhttpArchive {
    param([string]$Path, [datetime]$Now)
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $cutoff = $Now.AddDays(-7)
    foreach ($row in (Import-Csv -LiteralPath $Path -Encoding UTF8)) {
        $at = [datetime]::MinValue
        if ([datetime]::TryParseExact($row.VerifiedUtc, 'o', [cultureinfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind, [ref]$at) -and
            $at -gt $cutoff -and $at -le $Now -and (Test-CloudflareIpv4 -Ip $row.IP) -and
            $row.Region -cmatch '^[A-Z]{0,3}$') { $row }
    }
}

function Save-XhttpArchive {
    param([string]$Path, [object[]]$Winners, [datetime]$Now)
    $index = @{}
    foreach ($row in (Get-XhttpArchive -Path $Path -Now $Now)) { $index[$row.IP] = $row }
    foreach ($winner in $Winners) {
        $ip = $winner.'IP 地址'
        if (Test-CloudflareIpv4 -Ip $ip) {
            $index[$ip] = [pscustomobject]@{ IP=$ip; Region=$winner.'地区码'; VerifiedUtc=$Now.ToString('o') }
        }
    }
    Save-XhttpFile -Path $Path -Lines ($index.Values | Sort-Object IP | ConvertTo-Csv -NoTypeInformation)
}

function New-XhttpPool {
    param([object[]]$Map, [object[]]$HistoryRows, [object[]]$LastReport, [int]$Count, [object[]]$ArchiveRows, [double]$MinSpeed = 5)
    $weights = @{}
    foreach ($group in @($LastReport | Where-Object { [int]$_.Attempts -gt 0 } | Group-Object Region)) {
        $qualified = @($group.Group | Where-Object { Test-XhttpDownloadQualified -Row $_ -MinSpeed $MinSpeed })
        $dlRate = (1.0 + $qualified.Count) / (2.0 + $group.Count)
        $warmVals = @($group.Group | Where-Object { [double]$_.Warm -gt 0 } | ForEach-Object { [double]$_.Warm })
        $latBonus = if ($warmVals.Count -gt 0) {
            $medWarm = Get-XhttpMedian -Values $warmVals
            0.7 + 0.6 * (400.0 / ($medWarm + 400.0))
        }
        else { 1.0 }
        # 少数偶然的快样本不能垄断候选池。按地区命中率增加名额，保留探索权重。
        $hits = @($qualified | Where-Object {
            [int]$_.OK -eq [int]$_.Rounds -and
            [int]$_.Downloads -eq (Get-XhttpDownloadRounds -Row $_) -and [double]$_.Warm -gt 0 -and
            [double]$_.Warm -lt 200 -and [double]$_.Jitter -le 100
        }).Count
        $focus = 1.0 + 3.0 * $hits / ($group.Count + 2.0)
        $weights[$group.Name] = [math]::Round($dlRate * $latBonus * $focus, 4)
    }

    $known = @{}
    foreach ($entry in @($Map)) {
        if ($entry -and $entry.Subnet -and -not $known.ContainsKey($entry.Subnet)) {
            $known[$entry.Subnet] = $entry
        }
    }

    # 最多拿十分之一名额复测近期落榜节点，排除本来就会优先探测的上轮节点。
    $unique = @{}
    $reserve = [int][math]::Floor($Count / 10)
    if ($reserve -gt 0 -and $ArchiveRows) {
        $knownIps = @($HistoryRows | ForEach-Object { if ($_) { $_.IP } })
        $returning = @($ArchiveRows | Where-Object { $_.IP -notin $knownIps } | Get-Random -Count $reserve)
        foreach ($row in $returning) {
            $unique[$row.IP] = $true
            $region = $row.Region
            $prefix = $row.IP -replace '\.\d+$', ''
            if ($known.ContainsKey($prefix)) { $region = $known[$prefix].Region }
            [pscustomobject]@{ 'IP 地址'=$row.IP; '地区码'=$region; Region=$region; Weight=0.5 }
        }
        $Count -= $returning.Count
    }
    $options = foreach ($old in @($HistoryRows | Select-Object -First 30)) {
        if (!$old -or !$old.IP) { continue }
        $prefix = "$($old.IP)" -replace '\.\d+$', ''
        if (!$known.ContainsKey($prefix)) { continue }
        $reg = $known[$prefix].Region
        [pscustomobject]@{ IP = "$($old.IP)"; Region = $reg; Priority = 0 }
        [pscustomobject]@{ IP = "$prefix.$(Get-Random -Minimum 2 -Maximum 254)"; Region = $reg; Priority = 1 }
    }

    $seen16 = @{}
    $sample = foreach ($entry in @($Map | Sort-Object { [int]($_.Source -eq 'probe') }, { [double]$_.Latency })) {
        $key = "$($entry.Region)|$($entry.Subnet -replace '\.\d+$','')"
        $index = if ($seen16.ContainsKey($key)) { [int]$seen16[$key] } else { 0 }
        $seen16[$key] = $index + 1
        [pscustomobject]@{ IP = "$($entry.IP)"; Region = "$($entry.Region)"; Priority = 2 + $index }
        if ($index -lt 4) {
            [pscustomobject]@{ IP = "$($entry.Subnet).$(Get-Random -Minimum 2 -Maximum 254)"; Region = "$($entry.Region)"; Priority = 6 + $index }
        }
    }

    $choices = foreach ($entry in ((@($options) + @($sample)) | Sort-Object Priority -Stable)) {
        if (!$entry -or !$entry.IP -or $unique.ContainsKey($entry.IP)) { continue }
        $unique[$entry.IP] = $true
        $weight = if ($weights.ContainsKey($entry.Region)) { [double]$weights[$entry.Region] } else { 0.5 }
        [pscustomobject]@{ 'IP 地址' = $entry.IP; '地区码' = $entry.Region; Region = $entry.Region; Weight = $weight }
    }
    return @(Select-ByRegion -Candidates $choices -Count $Count)
}

# 上期节点只获得复测资格，不能靠旧成绩入榜。
function New-XhttpRunoffPool {
    param([object[]]$Challengers, [object[]]$Incumbents)
    $seen = [Collections.Generic.HashSet[string]]::new()
    foreach ($group in @($Challengers, $Incumbents)) {
        foreach ($row in @($group | Select-Object -First 30)) {
            $ip = "$($row.'IP 地址')".Trim()
            if ((Test-CloudflareIpv4 -Ip $ip) -and $seen.Add($ip)) {
                [pscustomobject]@{ 'IP 地址' = $ip; '地区码' = $row.'地区码' }
            }
        }
    }
}

function Get-DownloadPlan {
    param([long]$Budget, [long]$Used, [long]$Size, [int]$Finalists, [int]$Rounds = 3)
    if ($Used -lt 0) { throw '预算记录无效' }
    if ($Size -le 0) { return 0 }
    if ($Budget -le 0) { return [int]$Finalists }
    $slots = [math]::Floor(($Budget - $Used) / ($Rounds * $Size))
    if ($slots -lt 1) { throw '今日下载预算已用完' }
    return [int][math]::Min([double]$Finalists, [double]$slots)
}

function Parse-DualProbeOutput {
    param([string]$Output)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $lines = @($Output -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if ($lines.Count -lt 2) {
        return [pscustomobject]@{ Success = $false; ColdMs = 0.0; WarmMs = 0.0; Reused = $false }
    }
    $p1 = $lines[0] -split '\s+'
    $p2 = $lines[1] -split '\s+'
    if ($p1.Count -lt 2 -or $p2.Count -lt 2 -or $p1[0] -ne '204' -or $p2[0] -ne '204') {
        return [pscustomobject]@{ Success = $false; ColdMs = 0.0; WarmMs = 0.0; Reused = $false }
    }
    $cold = 0.0; $warm = 0.0
    if (![double]::TryParse($p1[1], [Globalization.NumberStyles]::Float, $inv, [ref]$cold) -or
        ![double]::TryParse($p2[1], [Globalization.NumberStyles]::Float, $inv, [ref]$warm) -or
        $cold -le 0 -or $warm -le 0) {
        return [pscustomobject]@{ Success = $false; ColdMs = 0.0; WarmMs = 0.0; Reused = $false }
    }
    $reused = $false
    if ($p2.Count -ge 3) {
        $conns = 1
        if ([int]::TryParse($p2[2], [Globalization.NumberStyles]::Integer, $inv, [ref]$conns)) {
            $reused = ($conns -eq 0)
        }
    }
    return [pscustomobject]@{
        Success = $true
        ColdMs  = [math]::Round(1000.0 * $cold, 2)
        WarmMs  = [math]::Round(1000.0 * $warm, 2)
        Reused  = $reused
    }
}

function Parse-WindowDownloadOutput {
    param([string]$Output, [int]$ExitCode, [long]$TargetBytes, [long]$MinWindowBytes = 500000)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $empty = [pscustomobject]@{ Success = $false; IsMirrorError = $false; Status = '000'; Bytes = 0L; TtfbMs = 0.0; TotalSpeed = 0.0; SustainedSpeed = 0.0 }
    if ([string]::IsNullOrWhiteSpace($Output)) { return $empty }
    $parts = $Output.Trim() -split '\s+'
    if ($parts.Count -lt 4) { return $empty }

    $status = $parts[0]
    $first = 0.0; $length = 0L; $total = 0.0
    if (![double]::TryParse($parts[1], [Globalization.NumberStyles]::Float, $inv, [ref]$first) -or
        ![long]::TryParse($parts[2], [Globalization.NumberStyles]::Integer, $inv, [ref]$length) -or
        ![double]::TryParse($parts[3], [Globalization.NumberStyles]::Float, $inv, [ref]$total)) {
        return $empty
    }

    $mirrorError = $status -in @('403', '429', '500', '502', '503', '504', '520', '521', '522', '523', '524', '525', '526')
    if ($mirrorError) {
        return [pscustomobject]@{ Success = $false; IsMirrorError = $true; Status = $status; Bytes = $length; TtfbMs = [math]::Round(1000.0 * $first, 2); TotalSpeed = 0.0; SustainedSpeed = 0.0 }
    }

    $validStatus = $status -in @('200', '206')
    $fullOk = ($ExitCode -eq 0) -and $validStatus -and ($length -ge [math]::Min($TargetBytes, $MinWindowBytes))
    $windowOk = ($ExitCode -eq 28) -and $validStatus -and ($length -ge $MinWindowBytes) -and (($total - $first) -ge 0.3)
    if (!($fullOk -or $windowOk) -or $total -le 0) {
        return [pscustomobject]@{ Success = $false; IsMirrorError = $false; Status = $status; Bytes = $length; TtfbMs = [math]::Round(1000.0 * $first, 2); TotalSpeed = 0.0; SustainedSpeed = 0.0 }
    }

    $xfer = [math]::Max(0.15, $total - $first)
    $totSpeed = ($length / 1e6) / $total
    $sustSpeed = ($length / 1e6) / $xfer
    return [pscustomobject]@{
        Success        = $true
        IsMirrorError  = $false
        Status         = $status
        Bytes          = $length
        TtfbMs         = [math]::Round(1000.0 * $first, 2)
        TotalSpeed     = [math]::Round($totSpeed, 3)
        SustainedSpeed = [math]::Round($sustSpeed, 3)
    }
}

function Get-XhttpScore {
    param(
        [double]$WarmLatency,
        [double]$ColdLatency,
        [double]$Jitter,
        [double]$SuccessRate,
        [double]$HistoryStability,
        [double]$SustainedSpeed,
        [double]$WorstSpeed
    )
    # 低延时与稳定性优先（75 分）：热延迟 28 + 冷延迟 10 + 可靠性 20 + 抖动 12 + 历史稳定 5。
    # 持续下载能力（25 分）：几何有效速度 20（8 MB/s≈64 Mbps 封顶）+ 最差轮保底 5（4 MB/s 封顶）。
    # 28 分内留 8 分给目标区间，避免 199 与 201 ms 之间出现跳变。
    $nearTarget = [math]::Clamp((220.0 - $WarmLatency) / 50.0, 0.0, 1.0)
    $warmPts = 20.0 * (350.0 / ([math]::Max(1.0, $WarmLatency) + 350.0)) + 8.0 * $nearTarget
    # 只有全程成功且波动小的线路，才额外奖励 200 ms 以下的优势。
    if ($SuccessRate -eq 1.0 -and $WarmLatency -lt 200.0) {
        $lead = [math]::Clamp((200.0 - $WarmLatency) / 100.0, 0.0, 1.0)
        $steady = [math]::Clamp((60.0 - $Jitter) / 40.0, 0.0, 1.0)
        $warmPts = [math]::Min(28.0, $warmPts + 4.0 * $lead * $steady)
    }
    $coldPts = 10.0 * (900.0 / ([math]::Max(1.0, $ColdLatency) + 900.0))
    $rel = [math]::Min(1.0, [math]::Max(0.0, $SuccessRate))
    $relPts = 20.0 * $rel * $rel
    $jitPts = 12.0 * (120.0 / ([math]::Max(0.0, $Jitter) + 120.0))
    $histPts = 5.0 * [math]::Min(1.0, [math]::Max(0.0, $HistoryStability))

    $safeSust = [math]::Max(0.0, $SustainedSpeed)
    $safeWorst = if ($WorstSpeed -gt 0.0) { $WorstSpeed } else { $safeSust }
    $effSpeed = [math]::Sqrt($safeSust * $safeWorst)
    $speedPts = 20.0 * [math]::Min(1.0, [math]::Log2(1.0 + $effSpeed) / [math]::Log2(9.0))
    $worstPts = 5.0 * [math]::Min(1.0, $safeWorst / 4.0)

    $score = $warmPts + $coldPts + $relPts + $jitPts + $histPts + $speedPts + $worstPts
    if (![double]::IsFinite($score)) { return 0.0 }
    return [math]::Round($score, 3)
}
