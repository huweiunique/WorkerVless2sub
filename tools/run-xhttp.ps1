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
    [ValidateRange(1, 720)][int]$MapHours = 47,
    [switch]$ForceCensus,
    [ValidateRange(0, 100000000000)][long]$DailyBytes = 0
)
$ErrorActionPreference = 'Stop'
$hour = (Get-Date).Hour
if (!$Mode) {
    $Mode = if ($hour -eq 8) { 'Full' } elseif ($hour -eq 23) { 'Light' } else { 'Refresh' }
}
$effectiveMinSpeed = $MinSpeed
if (-not $PSBoundParameters.ContainsKey('MinSpeed') -and $Mode -eq 'Refresh' -and $hour -ge 19 -and $hour -lt 23) {
    $effectiveMinSpeed = 3.0
}
if (-not $PSBoundParameters.ContainsKey('DailyBytes') -and $env:XHTTP_DAILY_BUDGET_BYTES -match '^\d+$') {
    $DailyBytes = [long]$env:XHTTP_DAILY_BUDGET_BYTES
}

. (Join-Path $PSScriptRoot 'xhttp-common.ps1')
. "$PSScriptRoot/xhttp-stability.ps1"
$StateDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StateDir)
[void][IO.Directory]::CreateDirectory($StateDir)

function Convert-CensusRows {
    param([object[]]$Rows, [datetime]$NowUtc)
    foreach ($row in $Rows) {
        $ip = "$($row.'IP 地址')".Trim()
        $reg = "$($row.'地区码')".Trim().ToUpperInvariant()
        if ($reg -notmatch '^[A-Z]{3}$' -or !(Test-CloudflareIpv4 -Ip $ip)) { continue }
        $lat = 0.0
        if (![double]::TryParse("$($row.'平均延迟')", [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$lat) -or
            ![double]::IsFinite($lat) -or $lat -le 0) { continue }
        [pscustomobject]@{
            IP=$ip; Subnet=($ip -replace '\.\d+$', ''); Region=$reg; Latency=[math]::Round($lat, 2)
            Source='census'; UpdatedUtc=$NowUtc.ToString('o')
        }
    }
}

function Write-XhttpStageSummary {
    param([string]$Stage, [object[]]$Rows, [bool]$Anomalous, [string]$Ledger, [double]$MaxWarmLatency, [double]$MinSpeed)
    $zero = @($Rows | Where-Object { [int]$_.OK -eq 0 }).Count
    $full = @($Rows | Where-Object { [int]$_.Rounds -ge 1 -and [int]$_.OK -eq [int]$_.Rounds }).Count
    $eligible = @($Rows | Where-Object { Test-XhttpLatencyQualified -Row $_ -MaxWarmLatency $MaxWarmLatency }).Count
    $attempted = @($Rows | Where-Object { [int]$_.Attempts -gt 0 })
    $qualified = @($attempted | Where-Object { Test-XhttpDownloadQualified -Row $_ -MinSpeed $MinSpeed }).Count
    $reused = [int]($Rows | Measure-Object Reused -Sum).Sum
    $ok = [int]($Rows | Measure-Object OK -Sum).Sum
    Write-Host ("$Stage 总数=$($Rows.Count) OK=0节点=$zero OK=Rounds节点=$full 延迟抖动合格=$eligible " +
        "实际下载=$($attempted.Count) 速度达标=$qualified Reused=$reused/$ok 整批异常=$Anomalous 账本=$Ledger")
}

$lock = [IO.File]::Open((Join-Path $StateDir 'xhttp.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    $profile = @{
        Full = @{
            MaxWarmLatency = 300; InitialFinalists = 24
            InitialBytes = 8000000L; InitialWindowSec = 6; InitialDownloadRounds = 1
            RunoffBytes = 8000000L; RunoffWindowSec = 6; RunoffDownloadRounds = 2
        }
        Refresh = @{
            MaxWarmLatency = 300; InitialFinalists = 20
            InitialBytes = 8000000L; InitialWindowSec = 6; InitialDownloadRounds = 1
            RunoffBytes = 8000000L; RunoffWindowSec = 6; RunoffDownloadRounds = 2
        }
        Light = @{
            MaxWarmLatency = 300; InitialFinalists = 0
            InitialBytes = 0L; InitialWindowSec = 6; InitialDownloadRounds = 0
            RunoffBytes = 0L; RunoffWindowSec = 6; RunoffDownloadRounds = 0
        }
    }[$Mode]
    $sample = @{
        Directory = Join-Path $StateDir 'stability'
        At = [datetime]::UtcNow
        MaxWarmLatency = $profile.MaxWarmLatency
        MinSpeed = $effectiveMinSpeed
    }
    $ranking = @{
        SampleDir = $sample.Directory
        MinSpeed = $effectiveMinSpeed
        MaxWarmLatency = $profile.MaxWarmLatency
    }
    $pool = Join-Path $StateDir 'pool.csv'
    $archive = Join-Path $StateDir 'weekly.csv'
    $history = Join-Path $StateDir 'history.csv'
    $mapPath = Join-Path $StateDir 'colo-map.csv'
    $recent = Join-Path $StateDir "last-download-$Mode.csv"
    $refreshRecent = Join-Path $StateDir 'last-download-Refresh.csv'
    if ($Mode -eq 'Full' -and (Test-FreshFile -Path $refreshRecent -Hours 36)) {
        $ranking.PeakReport = $refreshRecent
    }
    $report = Join-Path $StateDir ('probe-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fffffff') + '.csv')
    $stale = Join-Path $StateDir 'stale'
    [IO.File]::WriteAllText($stale, (Get-Date).ToString('o'))

    $light = $Mode -eq 'Light'
    $budgetFile = Join-Path $StateDir ('daily-bytes-' + (Get-Date -Format 'yyyyMMdd') + '.txt')
    $used = 0L
    if (!$light -and (Test-Path -LiteralPath $budgetFile)) {
        $record = Get-Content -LiteralPath $budgetFile -Raw
        if ($record -and $record -match '^\s*(\d+)\s*$') { $used = [long]$Matches[1] }
        elseif ($record) { throw '预算记录无效' }
    }

    $initialCost = $profile.InitialBytes * $profile.InitialDownloadRounds
    $slotCost = $initialCost + $profile.RunoffBytes * $profile.RunoffDownloadRounds
    $slots = Get-DownloadPlan -Budget $DailyBytes -Used $used -Size $slotCost -Finalists $profile.InitialFinalists -Rounds 1
    $inputFile = $CsvPath
    $mapRows = @()
    $censusReason = 'Light 跳过'
    $census = $false
    $mainTimer = [Diagnostics.Stopwatch]::new()
    $extraTimer = [Diagnostics.Stopwatch]::new()
    $headroom = '未检查'
    if (!$light) {
        if ($slots -lt $MinCount) { throw '剩余预算不足以生成榜单' }
        $nowUtc = $sample.At
        $returning = @(Get-XhttpArchive -Path $archive -Now $nowUtc)
        if (Test-Path -LiteralPath $mapPath) {
            $cached = @(Import-Csv -LiteralPath $mapPath -Encoding UTF8 | Where-Object {
                $_.Region -cmatch '^[A-Z]{3}$' -and (Test-CloudflareIpv4 -Ip $_.IP)
            })
            $mapRows = @(Merge-ColoMapRows -ExistingRows $cached -NowUtc $nowUtc)
        }
        $initialize = $mapRows.Count -lt $MinCount
        $expired = $Mode -eq 'Full' -and !(Test-ColoMapFresh -Rows $mapRows -TtlHours $MapHours -NowUtc $nowUtc)
        $census = $ForceCensus -or $initialize -or $expired
        $censusReason = if ($ForceCensus) { '强制' }
            elseif ($initialize) { '初始化' }
            elseif ($expired) { '普查到期' }
            elseif ($Mode -eq 'Refresh') { '刷新复用' }
            else { '缓存新鲜' }
    }
    try {
        if ($census) {
            $mainTimer.Start()
            $censusRaw = @(& "$PSScriptRoot/update-cf-ip.ps1" -MeasureOnly -Census -CensusThreads 64 -CsvPath $mapPath -CloudflareST $CloudflareST -MaxLatency $MaxLatency -CfstTimeoutSeconds 900)
            $mainTimer.Stop()
            $fresh = @(Convert-CensusRows -Rows $censusRaw -NowUtc $nowUtc)
            if ($fresh.Count -lt $MinCount) { throw '普查样本不足' }

            $extraIps = @(Get-RareColoExpansionIps -MapRows $fresh -ArchiveRows $returning -RarePrefixLimit 4 -HostsPerPrefix 4)
            if ($extraIps.Count -gt 0) {
                $extraFile = Join-Path $StateDir ('.rare-' + [guid]::NewGuid().ToString('N') + '.txt')
                $extraTimer.Start()
                try {
                    [IO.File]::WriteAllLines($extraFile, [string[]]$extraIps, [Text.UTF8Encoding]::new($false))
                    $extraRaw = @(& "$PSScriptRoot/update-cf-ip.ps1" -MeasureOnly -Census -CensusThreads 64 -IpListFile $extraFile -CsvPath $mapPath -CloudflareST $CloudflareST -MaxLatency $MaxLatency -CfstTimeoutSeconds 120)
                    $fresh += @(Convert-CensusRows -Rows $extraRaw -NowUtc $nowUtc)
                }
                catch {
                    if ($_.Exception.Data['CfstCleanupFailed']) { throw }
                    Write-Warning '扩展复验失败，继续使用主普查结果'
                }
                finally {
                    $extraTimer.Stop()
                    Remove-Item -LiteralPath $extraFile -Force -ErrorAction SilentlyContinue
                }
            }

            $mapRows = @(Merge-ColoMapRows -ExistingRows $mapRows -FreshCensusRows $fresh -NowUtc $nowUtc)
            $censusCooldownSeconds = 30
            Start-Sleep -Seconds $censusCooldownSeconds
        }
        if (!$light) {
            $headroom = '端口检查失败'
            $ports = Wait-XhttpPortHeadroom
            $headroom = if ($ports.Checked) { "$($ports.Free)/$($ports.Total)" }
                elseif ($ports.Degraded) { '读取失败，降级' } else { '非 Windows 跳过' }
        }
    }
    finally {
        $mainSeconds = [math]::Round($mainTimer.Elapsed.TotalSeconds, 2)
        $extraSeconds = [math]::Round($extraTimer.Elapsed.TotalSeconds, 2)
        $prefixCounts = foreach ($group in ($mapRows | Group-Object Region | Sort-Object Name)) {
            "$($group.Name)=$(@($group.Group.Subnet | Sort-Object -Unique).Count)"
        }
        if (!$prefixCounts) { $prefixCounts = '无' }
        $concurrency = if ($census) { '64' } else { '无' }
        Write-Host ("普查 触发=$census 原因=$censusReason 并发=$concurrency 主普查=$($mainSeconds)秒 扩展=$($extraSeconds)秒 " +
            "地区/24数=$($prefixCounts -join ',') 探测前端口余量=$headroom")
    }

    if (!$light) {
        $past = if (Test-FreshFile -Path $history -Hours 36) { @(Import-Csv -LiteralPath $history -Encoding UTF8) } else { @() }
        $last = if (Test-FreshFile -Path $recent -Hours 36) { @(Import-Csv -LiteralPath $recent -Encoding UTF8) } else { @() }
        $candidates = @(New-XhttpPool -MinSpeed $effectiveMinSpeed -Map $mapRows -HistoryRows $past -LastReport $last -ArchiveRows $returning -Count ([math]::Min(120, $MaxNodes)))
        if ($candidates.Count -lt $MinCount) { throw '候选不足' }
        Save-XhttpFile -Path $pool -Lines ($candidates | ConvertTo-Csv -NoTypeInformation)
        $inputFile = $pool
        if ($DailyBytes -gt 0) {
            Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $initialCost * $slots))
        }
    }

    & "$PSScriptRoot/measure-xhttp.ps1" -Pool $inputFile -Report $report -MaxWarmLatency $profile.MaxWarmLatency `
        -Bytes $profile.InitialBytes -DownloadWindowSeconds $profile.InitialWindowSec `
        -DownloadRounds $profile.InitialDownloadRounds -Finalists ([math]::Max(1, $slots))

    $results = @(Import-Csv -LiteralPath $report -Encoding UTF8)
    $initialAnomalous = Test-XhttpBatchAnomaly -Rows $results
    if ($light) {
        Write-XhttpStageSummary -Stage 'Light' -Rows $results -Anomalous $initialAnomalous -Ledger '跳过轻量任务' -MaxWarmLatency $profile.MaxWarmLatency -MinSpeed $effectiveMinSpeed
        if ($initialAnomalous) { throw '轻量探测整批异常，保留旧结果' }
    }
    else {
        $actual = [long](($results | Measure-Object Payload -Sum).Sum)
        Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $actual))
        $ledger = if ($initialAnomalous) { '跳过异常批次' } else { '待复核后合并' }
        Write-XhttpStageSummary -Stage '初筛' -Rows $results -Anomalous $initialAnomalous -Ledger $ledger -MaxWarmLatency $profile.MaxWarmLatency -MinSpeed $effectiveMinSpeed
        if ($initialAnomalous) { throw '初筛整批异常，保留旧结果' }
        if ($results | Where-Object { [int]$_.Attempts -gt 0 } | Select-Object -First 1) {
            Save-XhttpFile -Path $recent -Lines ($results | ConvertTo-Csv -NoTypeInformation)
        }
        $updatedMap = @(Merge-ColoMapRows -ExistingRows $mapRows -FreshCensusRows @() -ProbeReportRows $results -NowUtc ([DateTime]::UtcNow))
        if ($updatedMap.Count -gt 0) {
            $mapCsv = $updatedMap | Select-Object IP,Subnet,Region,Latency,Source,UpdatedUtc | ConvertTo-Csv -NoTypeInformation
            Save-XhttpFile -Path $mapPath -Lines $mapCsv
        }

        # 重新启动探测进程，防止短时间内的高速结果直接取代上期稳定节点。
        $shortlist = Join-Path $StateDir 'shortlist.csv'
        if (Test-Path -LiteralPath $shortlist) { Remove-Item -LiteralPath $shortlist -Force }
        & "$PSScriptRoot/rank-xhttp.ps1" @ranking -Report $report -OutputPath $shortlist -MinCount 0
        $freshRows = @()
        if ((Get-Item -LiteralPath $shortlist).Length) {
            $freshRows = @(Import-Csv -LiteralPath $shortlist -Encoding UTF8)
        }
        $incumbents = if (Test-Path -LiteralPath $CsvPath) { @(Import-Csv -LiteralPath $CsvPath -Encoding UTF8) } else { @() }
        $runoff = @(New-XhttpRunoffPool -Challengers $freshRows -Incumbents $incumbents)
        if ($runoff.Count -lt $MinCount) { throw '复核候选不足，保留旧结果' }
        $used += $actual
        if ($DailyBytes -gt 0) {
            $available = Get-DownloadPlan -Budget $DailyBytes -Used $used -Size $profile.RunoffBytes `
                -Finalists $runoff.Count -Rounds $profile.RunoffDownloadRounds
            if ($available -lt $runoff.Count) { throw '剩余预算不足以复核，保留旧结果' }
            $reserved = $profile.RunoffBytes * $runoff.Count * $profile.RunoffDownloadRounds
            Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $reserved))
        }
        $runoffPath = Join-Path $StateDir 'runoff.csv'
        Save-XhttpFile -Path $runoffPath -Lines ($runoff | ConvertTo-Csv -NoTypeInformation)
        $report = Join-Path $StateDir ('probe-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fffffff') + '.csv')
        & "$PSScriptRoot/measure-xhttp.ps1" -Pool $runoffPath -Report $report -MaxWarmLatency $profile.MaxWarmLatency `
            -Bytes $profile.RunoffBytes -DownloadWindowSeconds $profile.RunoffWindowSec `
            -DownloadRounds $profile.RunoffDownloadRounds -Finalists $runoff.Count
        $verified = @(Import-Csv -LiteralPath $report -Encoding UTF8)
        $actual = [long](($verified | Measure-Object Payload -Sum).Sum)
        Save-XhttpFile -Path $budgetFile -Lines @([string]($used + $actual))

        $runoffAnomalous = Test-XhttpBatchAnomaly -Rows $verified
        $samples = @(Merge-XhttpStabilitySamples -InitialRows $results -RunoffRows $verified -RunoffAnomalous $runoffAnomalous)
        if ($samples.Count) { Save-XhttpSample @sample -Rows $samples }
        $ledger = if (!$samples.Count) { '跳过，无可写样本' }
            elseif ($runoffAnomalous) { "跳过异常复核，仅写未复核初筛$($samples.Count)条" }
            else { "合并写入$($samples.Count)条" }
        Write-XhttpStageSummary -Stage '复核' -Rows $verified -Anomalous $runoffAnomalous -Ledger $ledger -MaxWarmLatency $profile.MaxWarmLatency -MinSpeed $effectiveMinSpeed
        if ($runoffAnomalous) { throw '复核整批异常，保留旧结果' }
    }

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
