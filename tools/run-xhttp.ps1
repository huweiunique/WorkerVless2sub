# 候选池、地区映射缓存与测速历史在专用任务目录下，不写进 Git 检出目录。
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [Parameter(Mandatory)][string]$StateDir,
    [ValidateSet('Full', 'Refresh', 'Light')][string]$Mode,
    [string]$CloudflareST = '',
    [int]$MinCount = 3,
    [int]$MaxNodes = 120,
    [double]$MaxLatency = 400,
    [double]$MinSpeed = 5,
    [ValidateRange(1, 720)][int]$MapHours = 48,
    [switch]$ForceCensus,
    [ValidateRange(0, 100000000000)][long]$DailyBytes = 0
)
$ErrorActionPreference = 'Stop'
if (!$Mode) {
    $hour = (Get-Date).Hour
    $Mode = if ($hour -eq 8) { 'Full' } elseif ($hour -eq 23) { 'Light' } else { 'Refresh' }
}
if (-not $PSBoundParameters.ContainsKey('DailyBytes') -and $env:XHTTP_DAILY_BUDGET_BYTES -match '^\d+$') {
    $DailyBytes = [long]$env:XHTTP_DAILY_BUDGET_BYTES
}

. (Join-Path $PSScriptRoot 'xhttp-common.ps1')
. "$PSScriptRoot/xhttp-stability.ps1"
$StateDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StateDir)
[void][IO.Directory]::CreateDirectory($StateDir)

$lock = [IO.File]::Open((Join-Path $StateDir 'xhttp.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    $sample = @{
        Directory = Join-Path $StateDir 'stability'
        At = [datetime]::UtcNow
        MinSpeed = $MinSpeed
    }
    $ranking = @{
        SampleDir = $sample.Directory
        MinSpeed = $MinSpeed
        MaxWarmLatency = 300
    }
    $pool = Join-Path $StateDir 'pool.csv'
    $archive = Join-Path $StateDir 'weekly.csv'
    $history = Join-Path $StateDir 'history.csv'
    $mapPath = Join-Path $StateDir 'colo-map.csv'
    $recent = Join-Path $StateDir 'last-download.csv'
    $report = Join-Path $StateDir ('probe-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fffffff') + '.csv')
    $stale = Join-Path $StateDir 'stale'
    [IO.File]::WriteAllText($stale, (Get-Date).ToString('o'))

    $light = $Mode -eq 'Light'
    $size = if ($light) { 0L } elseif ($Mode -eq 'Full') { 15000000L } else { 10000000L }
    $windowSec = if ($Mode -eq 'Full') { 8 } else { 7 }
    $budgetFile = Join-Path $StateDir ('daily-bytes-' + (Get-Date -Format 'yyyyMMdd') + '.txt')
    $used = 0L
    if (!$light -and (Test-Path -LiteralPath $budgetFile)) {
        $record = Get-Content -LiteralPath $budgetFile -Raw
        if ($record -and $record -match '^\s*(\d+)\s*$') { $used = [long]$Matches[1] }
        elseif ($record) { throw '预算记录无效' }
    }

    $slots = Get-DownloadPlan -Budget $DailyBytes -Used $used -Size (2 * $size) -Finalists 40 -Rounds 3
    $inputFile = $CsvPath
    $mapRows = if (Test-Path -LiteralPath $mapPath) { @(Import-Csv -LiteralPath $mapPath -Encoding UTF8) } else { @() }

    if (!$light) {
        if ($slots -lt $MinCount) { throw '剩余预算不足以生成榜单' }
        $nowUtc = [DateTime]::UtcNow
        if ($ForceCensus -or !(Test-ColoMapFresh -Rows $mapRows -TtlHours $MapHours -NowUtc $nowUtc)) {
            $censusRaw = @(& "$PSScriptRoot/update-cf-ip.ps1" -MeasureOnly -Census -CsvPath $mapPath -CloudflareST $CloudflareST -MaxLatency $MaxLatency -CfstTimeoutSeconds 900)
            $stamp = $nowUtc.ToString('o')
            $fresh = @(foreach ($row in $censusRaw) {
                $ip = "$($row.'IP 地址')".Trim()
                $reg = "$($row.'地区码')".Trim().ToUpperInvariant()
                if ($reg -notmatch '^[A-Z]{3}$' -or !(Test-CloudflareIpv4 -Ip $ip)) { continue }
                $latVal = 0.0
                [void][double]::TryParse("$($row.'平均延迟')", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$latVal)
                [pscustomobject]@{
                    IP         = $ip
                    Subnet     = ($ip -replace '\.\d+$', '')
                    Region     = $reg
                    Latency    = [math]::Round($latVal, 2)
                    Source     = 'census'
                    UpdatedUtc = $stamp
                }
            })
            if ($fresh.Count -lt $MinCount) { throw '普查样本不足' }

            # 稀有地区（<=4 个 /24，例如 NRT/DEN）自动扩展主机位并用 ~3 秒轻量 HTTPing 复验真实地区与零丢包。
            $extraIps = @(Get-RareColoExpansionIps -MapRows $fresh -RarePrefixLimit 4 -HostsPerPrefix 4)
            if ($extraIps.Count -gt 0) {
                $extraFile = Join-Path $StateDir ('.rare-' + [guid]::NewGuid().ToString('N') + '.txt')
                try {
                    [IO.File]::WriteAllLines($extraFile, [string[]]$extraIps, [Text.UTF8Encoding]::new($false))
                    $extraRaw = @(& "$PSScriptRoot/update-cf-ip.ps1" -MeasureOnly -Census -IpListFile $extraFile -CsvPath $mapPath -CloudflareST $CloudflareST -MaxLatency $MaxLatency -CfstTimeoutSeconds 120)
                    foreach ($er in $extraRaw) {
                        $eip = "$($er.'IP 地址')".Trim()
                        $ereg = "$($er.'地区码')".Trim().ToUpperInvariant()
                        if ($ereg -notmatch '^[A-Z]{3}$' -or !(Test-CloudflareIpv4 -Ip $eip)) { continue }
                        $elat = 0.0
                        [void][double]::TryParse("$($er.'平均延迟')", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$elat)
                        $fresh += [pscustomobject]@{
                            IP         = $eip
                            Subnet     = ($eip -replace '\.\d+$', '')
                            Region     = $ereg
                            Latency    = [math]::Round($elat, 2)
                            Source     = 'census'
                            UpdatedUtc = $stamp
                        }
                    }
                }
                catch {
                    Write-Warning "稀有地区扩展复验失败，继续使用主普查结果。$($_.Exception.Message)"
                }
                finally {
                    Remove-Item -LiteralPath $extraFile -Force -ErrorAction SilentlyContinue
                }
            }

            $mapRows = @(Merge-ColoMapRows -ExistingRows $mapRows -FreshCensusRows $fresh -ProbeReportRows @() -NowUtc $nowUtc)
            Save-XhttpFile -Path $mapPath -Lines ($mapRows | ConvertTo-Csv -NoTypeInformation)
        }

        $past = if (Test-FreshFile -Path $history -Hours 36) { @(Import-Csv -LiteralPath $history -Encoding UTF8) } else { @() }
        $last = if (Test-FreshFile -Path $recent -Hours 36) { @(Import-Csv -LiteralPath $recent -Encoding UTF8) } else { @() }
        $returning = @(Get-XhttpArchive -Path $archive -Now $sample.At)
        $candidates = @(New-XhttpPool -Map $mapRows -HistoryRows $past -LastReport $last -ArchiveRows $returning -Count ([math]::Min(120, $MaxNodes)))
        if ($candidates.Count -lt $MinCount) { throw '候选不足' }
        Save-XhttpFile -Path $pool -Lines ($candidates | ConvertTo-Csv -NoTypeInformation)
        $inputFile = $pool
        if ($DailyBytes -gt 0) {
            Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $size * $slots * 3))
        }
    }

    & "$PSScriptRoot/measure-xhttp.ps1" -Pool $inputFile -Report $report -MaxWarmLatency $ranking.MaxWarmLatency -Bytes $size -DownloadWindowSeconds $windowSec -Finalists ([math]::Max(1, $slots))

    if (!$light) {
        $results = @(Import-Csv -LiteralPath $report -Encoding UTF8)
        $actual = [long](($results | Measure-Object Payload -Sum).Sum)
        Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $actual))
        Save-XhttpFile -Path $recent -Lines ($results | ConvertTo-Csv -NoTypeInformation)
        Save-XhttpSample @sample -Rows $results
        $updatedMap = @(Merge-ColoMapRows -ExistingRows $mapRows -FreshCensusRows @() -ProbeReportRows $results -NowUtc ([DateTime]::UtcNow))
        if ($updatedMap.Count -gt 0) {
            Save-XhttpFile -Path $mapPath -Lines ($updatedMap | ConvertTo-Csv -NoTypeInformation)
        }

        # 重新启动探测进程，防止短时间内的高速结果直接取代上期稳定节点。
        $shortlist = Join-Path $StateDir 'shortlist.csv'
        & "$PSScriptRoot/rank-xhttp.ps1" @ranking -Report $report -OutputPath $shortlist -MinCount 1
        $freshRows = @(Import-Csv -LiteralPath $shortlist -Encoding UTF8)
        $incumbents = if (Test-Path -LiteralPath $CsvPath) { @(Import-Csv -LiteralPath $CsvPath -Encoding UTF8) } else { @() }
        $runoff = @(New-XhttpRunoffPool -Challengers $freshRows -Incumbents $incumbents)
        if ($runoff.Count -lt $MinCount) { throw '复核候选不足，保留旧结果' }
        $used += $actual
        if ($DailyBytes -gt 0) {
            $available = Get-DownloadPlan -Budget $DailyBytes -Used $used -Size $size -Finalists $runoff.Count -Rounds 3
            if ($available -lt $runoff.Count) { throw '剩余预算不足以复核，保留旧结果' }
            $reserved = $size * $runoff.Count * 3
            Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $reserved))
        }
        $runoffPath = Join-Path $StateDir 'runoff.csv'
        Save-XhttpFile -Path $runoffPath -Lines ($runoff | ConvertTo-Csv -NoTypeInformation)
        $report = Join-Path $StateDir ('probe-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fffffff') + '.csv')
        & "$PSScriptRoot/measure-xhttp.ps1" -Pool $runoffPath -Report $report -MaxWarmLatency $ranking.MaxWarmLatency -Bytes $size -DownloadWindowSeconds $windowSec -Finalists $runoff.Count
        $verified = @(Import-Csv -LiteralPath $report -Encoding UTF8)
        $actual = [long](($verified | Measure-Object Payload -Sum).Sum)
        Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $actual))
    }

    # 同一次任务的初筛和复核只算一次，第二次写入原子替换初筛快照。
    $samples = if ($light) { Import-Csv -LiteralPath $report -Encoding UTF8 } else { $results + $verified }
    Save-XhttpSample @sample -Rows $samples
    & "$PSScriptRoot/rank-xhttp.ps1" @ranking -Report $report -OutputPath $CsvPath -History $history -MinCount $MinCount -Light:$light -ArchivePath $archive
    Remove-Item -LiteralPath $stale -Force -ErrorAction SilentlyContinue

    # 滚动清理旧探测报告，最多保留最近 30 份。
    Get-ChildItem -LiteralPath $StateDir -Filter 'probe-*.csv' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -Skip 30 |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
finally {
    $lock.Dispose()
}
