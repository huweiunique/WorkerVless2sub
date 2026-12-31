# 仅在独立的受信任任务目录运行。节点配置仅通过匿名管道传给 Xray。
param(
    [Parameter(Mandatory)][string]$Pool,
    [Parameter(Mandatory)][string]$Report,
    [string]$PrivateFile = "$env:ProgramData\WorkerVless2sub-Private\probe.dpapi",
    [ValidateRange(1, 120)][int]$Limit = 120,
    [ValidateRange(1, 60)][int]$Finalists = 40,
    [ValidateRange(1, 5)][int]$Rounds = 3,
    [ValidateRange(0, 50000000)][long]$Bytes = 15000000,
    [ValidateRange(3, 30)][int]$DownloadWindowSeconds = 8,
    [ValidateRange(1, 16)][int]$ProbeConcurrency = 10,
    [string]$ProbeUrl = 'https://www.gstatic.com/generate_204',
    [string[]]$DownloadMirrors = @(
        'https://cachefly.cachefly.net/100mb.test',
        'https://hil-speed.hetzner.com/100MB.bin',
        'https://ash-speed.hetzner.com/100MB.bin',
        'https://speed.cloudflare.com/__down?bytes={bytes}'
    ),
    [double]$MaxWarmLatency = 450,
    [ValidateRange(0, 5)][int]$DownloadRounds = 0
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'xhttp-common.ps1')

if (!(Test-SafeHttpsUrl -Url $ProbeUrl)) { throw '延迟探测 URL 无效，仅允许 HTTPS' }
if ($env:XHTTP_DOWNLOAD_URL) {
    $DownloadMirrors = @($env:XHTTP_DOWNLOAD_URL) + @($DownloadMirrors | Where-Object { $_ -ne $env:XHTTP_DOWNLOAD_URL })
}
$validMirrors = @($DownloadMirrors | Where-Object { Test-SafeHttpsUrl -Url $_ })
if ($Bytes -gt 0 -and $validMirrors.Count -eq 0) { throw '无有效 HTTPS 下载镜像' }

function Invoke-CurlRaw {
    param([string[]]$Arguments, [int]$HardTimeoutSeconds)
    $info = [Diagnostics.ProcessStartInfo]::new("$env:SystemRoot\System32\curl.exe")
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($arg in $Arguments) { $info.ArgumentList.Add([string]$arg) }
    $curl = [Diagnostics.Process]::Start($info)
    try {
        $stdoutTask = $curl.StandardOutput.ReadToEndAsync()
        $null = $curl.StandardError.ReadToEndAsync()
        if (!$curl.WaitForExit($HardTimeoutSeconds * 1000)) {
            return [pscustomobject]@{ TimedOut = $true; ExitCode = -1; Output = '' }
        }
        return [pscustomobject]@{ TimedOut = $false; ExitCode = $curl.ExitCode; Output = $stdoutTask.GetAwaiter().GetResult() }
    }
    finally {
        try {
            if (!$curl.HasExited) { $curl.Kill($true); [void]$curl.WaitForExit(3000) }
        }
        finally { $curl.Dispose() }
    }
}

$bin = Join-Path $PSScriptRoot 'xray.exe'
if ((Get-FileHash -LiteralPath $bin -Algorithm SHA256).Hash -ne '1CA7A2CF61BA2C5D20B21A80D405B57933939751081CB289F07BD8DDF7CC3185') {
    throw 'Xray 校验失败'
}
$bytesIn = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($PrivateFile), $null, 'CurrentUser')
try {
    $node = [Text.Encoding]::UTF8.GetString($bytesIn) | ConvertFrom-Json
}
catch {
    throw '节点格式错误'
}
finally {
    [Array]::Clear($bytesIn)
}
if ($node.network -ne 'xhttp' -or $node.security -ne 'tls' -or [int]$node.port -ne 443 -or !$node.server -or !$node.uuid -or !$node.path) {
    throw '节点格式错误'
}

$rows = @()
$cfg = @{ log = @{ loglevel = 'none' }; inbounds = @(); outbounds = @(); routing = @{ rules = @() } }
$listeners = [Collections.Generic.List[Net.Sockets.TcpListener]]::new()
$seenIps = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
try {
    foreach ($item in @(Import-Csv -LiteralPath $Pool -Encoding UTF8)) {
        $ip = if ($item.PSObject.Properties['IP 地址']) { "$($item.'IP 地址')".Trim() } elseif ($item.PSObject.Properties['IP']) { "$($item.IP)".Trim() } else { '' }
        if (!(Test-CloudflareIpv4 -Ip $ip) -or $seenIps.Contains($ip)) { continue }
        [void]$seenIps.Add($ip)
        $region = if ($item.PSObject.Properties['地区码']) { "$($item.'地区码')".Trim().ToUpperInvariant() } elseif ($item.PSObject.Properties['Region']) { "$($item.Region)".Trim().ToUpperInvariant() } else { '' }
        if ($region -notmatch '^[A-Z]{0,3}$') { $region = '' }
        $weight = 0.5
        if ($item.PSObject.Properties['Weight'] -and "$($item.Weight)" -ne '') {
            [void][double]::TryParse("$($item.Weight)", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$weight)
        }
        $i = $rows.Count
        $listener = New-ProbeListener
        $listeners.Add($listener)
        $port = $listener.LocalEndpoint.Port
        $rows += [pscustomobject]@{
            Index      = $i
            IP         = $ip
            Port       = $port
            Region     = $region
            Order      = $i + 1
            Weight     = $weight
            Payload    = 0L
            Attempts   = 0
            Reused     = 0
            ColdTimes  = [Collections.Generic.List[double]]::new()
            WarmTimes  = [Collections.Generic.List[double]]::new()
            Speeds     = [Collections.Generic.List[double]]::new()
            Rates      = [Collections.Generic.List[double]]::new()
            FirstBytes = [Collections.Generic.List[double]]::new()
        }
        $cfg.inbounds += @{ tag = "in$i"; listen = '127.0.0.1'; port = $port; protocol = 'socks'; settings = @{ auth = 'noauth' } }
        $cfg.outbounds += @{
            tag            = "out$i"
            protocol       = 'vless'
            settings       = @{ vnext = @(@{ address = $ip; port = 443; users = @(@{ id = $node.uuid; encryption = 'none' }) }) }
            streamSettings = @{
                network       = 'xhttp'
                security      = 'tls'
                tlsSettings   = @{ serverName = $node.server; alpn = @('h2') }
                xhttpSettings = @{ host = $node.server; path = $node.path; mode = 'auto' }
            }
        }
        $cfg.routing.rules += @{ type = 'field'; inboundTag = @("in$i"); outboundTag = "out$i" }
        if ($rows.Count -ge $Limit) { break }
    }
    if (!$rows.Count) { throw '无可用候选' }
    $start = [Diagnostics.ProcessStartInfo]::new($bin, 'run -format json -config stdin:')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
}
finally {
    foreach ($listener in $listeners) { $listener.Stop() }
}

$minPass = [int][math]::Ceiling($Rounds * 2.0 / 3.0)
$dlRounds = if ($DownloadRounds -gt 0) { $DownloadRounds } else { $Rounds }
$minDlPass = [int][math]::Ceiling($dlRounds * 2.0 / 3.0)
$commonPath = Join-Path $PSScriptRoot 'xhttp-common.ps1'
$curlRawCode = ${function:Invoke-CurlRaw}.ToString()
$mirrorCounts = @{}
$statusCounts = @{}
$hardTimeouts = $windowCuts = $switches = 0
$p = [Diagnostics.Process]::Start($start)
try {
    $null = $p.StandardOutput.ReadToEndAsync()
    $null = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.Write(($cfg | ConvertTo-Json -Depth 16 -Compress))
    $p.StandardInput.Close()
    $cfg = $null

    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($p.HasExited) { throw '客户端启动失败' }
        $activePorts = @(Get-NetTCPConnection -LocalAddress 127.0.0.1 -State Listen -OwningProcess $p.Id -ErrorAction SilentlyContinue | Select-Object -ExpandProperty LocalPort)
        if (-not @($rows | Where-Object { $_.Port -notin $activePorts }).Count) { break }
        if ($timer.Elapsed.TotalSeconds -gt 12) { throw '客户端监听超时' }
        Start-Sleep -Milliseconds 100
    } while ($true)

    # 阶段 2A：单进程双 204 长连接冷热延迟探测，每轮随机顺序并提前剪枝必败节点。
    for ($round = 0; $round -lt $Rounds; $round++) {
        if ($p.HasExited) { throw '客户端提前退出' }
        $rem = $Rounds - $round
        $active = @($rows | Where-Object { ($_.WarmTimes.Count + $rem) -ge $minPass } | ForEach-Object { [pscustomobject]@{ Index = $_.Index; Port = $_.Port } })
        if ($active.Count -eq 0) { break }
        $shuffled = if ($active.Count -gt 1) { @($active | Get-Random -Count $active.Count) } else { $active }
        $roundRes = @($shuffled | ForEach-Object -ThrottleLimit $ProbeConcurrency -Parallel {
            . $using:commonPath
            $invoke = [scriptblock]::Create($using:curlRawCode)
            $argsList = @(
                '-q', '-s', '--globoff', '--noproxy', 'localhost',
                '--proxy', "socks5h://127.0.0.1:$($_.Port)",
                '--connect-timeout', '4', '--max-time', '8',
                '-o', 'NUL', '-w', '%{http_code} %{time_starttransfer} %{num_connects}\n',
                '--url', $using:ProbeUrl,
                '-o', 'NUL', '--url', $using:ProbeUrl
            )
            $raw = & $invoke $argsList 11
            $parsed = if (!$raw.TimedOut) { Parse-DualProbeOutput -Output $raw.Output } else { $null }
            [pscustomobject]@{ Index = $_.Index; Parsed = $parsed }
        })
        foreach ($res in $roundRes) {
            if ($res -and $res.Parsed -and $res.Parsed.Success) {
                $target = $rows[$res.Index]
                $target.ColdTimes.Add($res.Parsed.ColdMs)
                $target.WarmTimes.Add($res.Parsed.WarmMs)
                if ($res.Parsed.Reused) { $target.Reused++ }
            }
        }
    }

    # 阶段 2B：只有双请求全部成功才可能入榜，避免给已淘汰节点分配下载名额。
    $eligible = @(
        $rows | Where-Object {
            if ($_.WarmTimes.Count -ne $Rounds) { return $false }
            $warm = Get-XhttpMedian $_.WarmTimes.ToArray()
            $cold = Get-XhttpMedian $_.ColdTimes.ToArray()
            $range = $_.WarmTimes | Measure-Object -Minimum -Maximum
            $warm -gt 0 -and $warm -le $MaxWarmLatency -and $cold -le 1500 -and
                ($range.Maximum - $range.Minimum) -le [math]::Min(350.0, $warm)
        } |
            Sort-Object { 0.65 * (Get-XhttpMedian $_.WarmTimes.ToArray()) + 0.35 * (Get-XhttpMedian $_.ColdTimes.ToArray()) }
    )
    $selectedFinalists = @(Select-XhttpFinalists -Candidates $eligible -Count $Finalists)

    # 阶段 2C：逐个随机顺序窗口化持续吞吐下载；遇镜像 403/429/5xx 当次切换下一镜像重试，不误伤节点。
    if ($Bytes -gt 0 -and $selectedFinalists.Count -gt 0) {
        $mirrorIdx = 0
        for ($round = 0; $round -lt $dlRounds; $round++) {
            $rem = $dlRounds - $round
            $activeGood = @($selectedFinalists | Where-Object { ($_.Rates.Count + $rem) -ge $minDlPass })
            if ($activeGood.Count -eq 0) { break }
            $orderedGood = if ($activeGood.Count -gt 1) { @($activeGood | Get-Random -Count $activeGood.Count) } else { $activeGood }
            foreach ($row in $orderedGood) {
                if ($p.HasExited) { throw '客户端提前退出' }
                $row.Attempts++
                for ($tryMirror = 0; $tryMirror -lt $validMirrors.Count; $tryMirror++) {
                    $tpl = $validMirrors[$mirrorIdx]
                    $useRange = -not $tpl.Contains('{bytes}')
                    $dlUrl = if ($useRange) { $tpl } else { $tpl.Replace('{bytes}', [string]$Bytes) }
                    $dlArgs = @(
                        '-q', '-s', '--globoff', '--noproxy', 'localhost',
                        '--proxy', "socks5h://127.0.0.1:$($row.Port)",
                        '--connect-timeout', '4',
                        '--max-time', [string]$DownloadWindowSeconds,
                        '--speed-limit', '150000', '--speed-time', '4'
                    )
                    if ($useRange) { $dlArgs += @('-r', "0-$($Bytes - 1)") }
                    $dlArgs += @('-o', 'NUL', '-w', '%{http_code} %{time_starttransfer} %{size_download} %{time_total}', '--url', $dlUrl)
                    $raw = Invoke-CurlRaw -Arguments $dlArgs -HardTimeoutSeconds ($DownloadWindowSeconds + 4)
                    $mirrorCounts[$mirrorIdx]++
                    if ($raw.TimedOut) { $hardTimeouts++; break }
                    if ($raw.ExitCode -eq 28) { $windowCuts++ }
                    $parsed = Parse-WindowDownloadOutput -Output $raw.Output -ExitCode $raw.ExitCode -TargetBytes $Bytes
                    $status = if ($parsed.Status -match '^[0-9]{3}$') { $parsed.Status } else { '000' }
                    $statusCounts[$status]++
                    if ($parsed.Bytes -gt 0) { $row.Payload += $parsed.Bytes }
                    if ($parsed.IsMirrorError -and $validMirrors.Count -gt 1) {
                        $switches++
                        $mirrorIdx = ($mirrorIdx + 1) % $validMirrors.Count
                        continue
                    }
                    if ($parsed.Success) {
                        $row.Speeds.Add($parsed.TotalSpeed)
                        $row.Rates.Add($parsed.SustainedSpeed)
                        $row.FirstBytes.Add($parsed.TtfbMs)
                    }
                    break
                }
            }
        }
    }
    if ($p.HasExited) { throw '客户端提前退出' }
}
finally {
    try {
        if (!$p.HasExited) { $p.Kill($true); [void]$p.WaitForExit(3000) }
    }
    finally { $p.Dispose() }
}

if ($Bytes -gt 0) {
    $mirrors = @($mirrorCounts.Keys | Sort-Object | ForEach-Object { "#$($_):$($mirrorCounts[$_])" })
    $statuses = @($statusCounts.Keys | Sort-Object | ForEach-Object { "$($_):$($statusCounts[$_])" })
    $mirrorText = if ($mirrors.Count) { $mirrors -join ',' } else { '无' }
    $statusText = if ($statuses.Count) { $statuses -join ',' } else { '无' }
    Write-Host ("下载 镜像=$mirrorText 状态码=$statusText 硬超时=$hardTimeouts " +
        "窗口截断(exit 28)=$windowCuts 镜像切换=$switches")
}

$reportRows = foreach ($row in $rows) {
    $cold = Get-XhttpMedian -Values $row.ColdTimes.ToArray()
    $warm = Get-XhttpMedian -Values $row.WarmTimes.ToArray()
    $lat = if ($warm -gt 0) { $warm } else { $cold }
    $jitter = if ($row.WarmTimes.Count -ge 2) {
        $m = $row.WarmTimes | Measure-Object -Minimum -Maximum
        [double]$m.Maximum - [double]$m.Minimum
    }
    else { 0.0 }
    $totalSpeed = Get-XhttpMedian -Values $row.Speeds.ToArray()
    $sustSpeed = Get-XhttpMedian -Values $row.Rates.ToArray()
    $worst = if ($row.Rates.Count -gt 0) { [double](($row.Rates | Measure-Object -Minimum).Minimum) } else { 0.0 }
    $dlTtfb = Get-XhttpMedian -Values $row.FirstBytes.ToArray()
    [pscustomobject]@{
        IP           = $row.IP
        Region       = $row.Region
        Order        = $row.Order
        Rounds       = $Rounds
        OK           = $row.WarmTimes.Count
        Downloads    = $row.Rates.Count
        Attempts     = $row.Attempts
        Latency      = [math]::Round($lat, 2)
        Cold         = [math]::Round($cold, 2)
        Warm         = [math]::Round($warm, 2)
        Jitter       = [math]::Round($jitter, 2)
        Speed        = [math]::Round($sustSpeed, 3)
        TotalSpeed   = [math]::Round($totalSpeed, 3)
        Sustained    = [math]::Round($sustSpeed, 3)
        Worst        = [math]::Round($worst, 3)
        DownloadTTFB = [math]::Round($dlTtfb, 2)
        Reused       = $row.Reused
        Payload      = $row.Payload
        DownloadRounds = $dlRounds
    }
}
Save-XhttpFile -Path $Report -Lines ($reportRows | ConvertTo-Csv -NoTypeInformation)
