param(
    [Parameter(Mandatory)][string]$Report,
    [Parameter(Mandatory)][string]$OutputPath,
    [string]$History,
    [string]$SampleDir,
    [ValidateRange(1, 30)][int]$Top = 30,
    [int]$MinCount = 3,
    [switch]$Light,
    [double]$MinSpeed = 0.4,
    [double]$MaxWarmLatency = 450,
    [string]$ArchivePath,
    [string]$PeakReport,
    [double]$PeakMaxWarmLatency = 300
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'xhttp-common.ps1')

. "$PSScriptRoot/xhttp-stability.ps1"
$stability = Get-XhttpStability -Directory $SampleDir
$peakPenalized = @{}
if (!$Light -and $PeakReport -and (Test-Path -LiteralPath $PeakReport -PathType Leaf)) {
    $peakRows = @(Import-Csv -LiteralPath $PeakReport -Encoding UTF8)
    $peakPenalized = Get-XhttpPeakPenalizedRegions -Rows $peakRows -MinSpeed $MinSpeed -MaxWarmLatency $PeakMaxWarmLatency
}

$inv = [Globalization.CultureInfo]::InvariantCulture
function To-Double($val, [double]$fallback = 0.0) {
    $out = $fallback
    if ($null -ne $val -and "$val" -ne '') {
        [void][double]::TryParse("$val", [Globalization.NumberStyles]::Float, $inv, [ref]$out)
    }
    return $out
}

$past = @{}
if ($History -and (Test-FreshFile -Path $History -Hours 36)) {
    foreach ($old in @(Import-Csv -LiteralPath $History -Encoding UTF8)) {
        if ($old -and $old.IP) { $past["$($old.IP)".Trim()] = $old }
    }
}

$rows = @(Import-Csv -LiteralPath $Report -Encoding UTF8)
$cut = @{ Connection=0; Warm=0; ColdJitter=0; Downloads=0; Speed=0; Other=0; Penalties=0; Points=0; PeakPenalties=0; PeakPoints=0; Subnet=0 }
$ranked = foreach ($row in $rows) {
    $n = [int](To-Double $row.Rounds 0)
    $ok = [int](To-Double $row.OK 0)
    $ip = "$($row.IP)".Trim()
    $region = if ($row.PSObject.Properties['Region']) { "$($row.Region)".Trim().ToUpperInvariant() } else { '' }
    if ($n -lt 1 -or $ok -ne $n) { $cut.Connection++; continue }
    if ($region -notmatch '^[A-Z]{0,3}$' -or $ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $cut.Other++; continue }

    $lat = To-Double $row.Latency
    $warm = To-Double $row.Warm $lat
    $cold = To-Double $row.Cold $lat
    if ($warm -le 0 -or ![double]::IsFinite($warm) -or $warm -gt $MaxWarmLatency) { $cut.Warm++; continue }

    $jitter = To-Double $row.Jitter
    if (![double]::IsFinite($cold) -or $cold -le 0 -or $cold -gt 1500 -or
        ![double]::IsFinite($jitter) -or $jitter -gt [math]::Min(350.0, $warm)) { $cut.ColdJitter++; continue }
    $prior = if ($past.ContainsKey($ip)) { $past[$ip] } else { $null }
    $downloads = [int](To-Double $row.Downloads 0)
    if ($Light) {
        if (!$prior) { $cut.Other++; continue }
        $priorSucc = To-Double $prior.Success 0.5
        $success = (1.0 + $priorSucc) / 2.0
        $source = $prior
    }
    else {
        $dlRounds = Get-XhttpDownloadRounds -Row $row
        if ($downloads -lt [math]::Ceiling(2.0 * $dlRounds / 3.0)) { $cut.Downloads++; continue }
        $success = (1.0 + [math]::Min($dlRounds, $downloads) / [double]$dlRounds) / 2.0
        $source = $row
    }
    $sustained = To-Double $source.Sustained (To-Double $source.Speed)
    $worst = To-Double $source.Worst $sustained
    if (![double]::IsFinite($sustained) -or $sustained -lt $MinSpeed -or
        ![double]::IsFinite($worst) -or $worst -lt ($MinSpeed * 0.5)) { $cut.Speed++; continue }

    $priorStab = if ($prior) {
        if ($prior.PSObject.Properties['HistorySuccess']) { To-Double $prior.HistorySuccess 0.5 } else { To-Double $prior.Success 0.5 }
    }
    else { 0.5 }
    $nextHist = if ($prior) { 0.6 * $success + 0.4 * $priorStab } else { $success }

    # 计入请求等待时间，旧版报告缺少全程速度时沿用持续速度。
    $totalSpeed = To-Double $source.TotalSpeed $sustained
    if (![double]::IsFinite($totalSpeed) -or $totalSpeed -le 0) { $cut.Other++; continue }
    $track = $stability[$ip]
    # 历史只用于降权，不能把本轮慢节点抬高，也不修改对外展示的实测延迟。
    $ratedWarm = if ($track) { [math]::Max($warm, $track.Median) } else { $warm }
    # 历史项按独立达标时段逐步给分，不额外增加总分或改变入选比例。
    if ($track) { $priorStab = [math]::Min($nextHist, 0.25 * (1 + $track.PassedRuns)) }
    $score = Get-XhttpScore -WarmLatency $ratedWarm -ColdLatency $cold -Jitter $jitter `
        -SuccessRate $success -HistoryStability $priorStab -SustainedSpeed ([math]::Min($sustained, $totalSpeed)) -WorstSpeed $worst
    if ($track -and $track.Penalty -gt 0) {
        $cut.Penalties++
        $cut.Points += $track.Penalty
        $score = [math]::Round($score - $track.Penalty, 3)
    }
    if ($region -and $peakPenalized.ContainsKey($region)) {
        $score = [math]::Round($score - 15, 3)
        $cut.PeakPenalties++
        $cut.PeakPoints += 15
    }
    if ($score -le 0) { $cut.Other++; continue }

    [pscustomobject]@{
        IP             = $ip
        Region         = $region
        Speed          = [math]::Round($sustained, 3)
        Sustained      = [math]::Round($sustained, 3)
        TotalSpeed     = [math]::Round($totalSpeed, 3)
        Worst          = [math]::Round($worst, 3)
        Latency        = [math]::Round($warm, 2)
        Cold           = [math]::Round($cold, 2)
        Jitter         = [math]::Round($jitter, 2)
        Score          = $score
        Success        = [math]::Round($success, 4)
        HistorySuccess = [math]::Round($nextHist, 4)
        Sent           = $n
        Received       = $ok
        Subnet         = ($ip -replace '\.\d+$', '')
    }
}

$sorted = @($ranked | Sort-Object @{ Expression = 'Score'; Descending = $true }, Latency, IP)
$bestScore = if ($sorted.Count) { [double]$sorted[0].Score } else { 0 }
$eligible = @($sorted | Where-Object { $_.Score -ge 0.72 * $bestScore })
$regionCap = [int][math]::Ceiling($Top / 2.0)
$chosen = [Collections.Generic.List[object]]::new()
$chosenIps = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

# 两轮使用相同分数线。先分散地区和网段，再按原分数线放宽到同段 4 个。
foreach ($preferDiversity in $true, $false) {
    $subnetCap = if ($preferDiversity) { 2 } else { 4 }
    foreach ($item in $eligible) {
        if ($chosen.Count -ge $Top) { break }
        if ($chosenIps.Contains($item.IP)) { continue }
        if (@($chosen | Where-Object { $_.Subnet -eq $item.Subnet }).Count -ge $subnetCap) {
            if (!$preferDiversity) { $cut.Subnet++ }
            continue
        }
        if ($preferDiversity -and @($chosen | Where-Object { $_.Region -eq $item.Region }).Count -ge $regionCap) { continue }
        $chosen.Add($item)
        [void]$chosenIps.Add($item.IP)
    }
}

Write-Host ("排名 输入=$($rows.Count) 合格=$($sorted.Count) 淘汰 连通=$($cut.Connection) 热延迟=$($cut.Warm) " +
    "冷延迟/抖动=$($cut.ColdJitter) 下载次数=$($cut.Downloads) 速度=$($cut.Speed) 其他=$($cut.Other) " +
    "历史扣分=$($cut.Penalties)个/$($cut.Points)分 高峰扣分=$($cut.PeakPenalties)个/$($cut.PeakPoints)分 " +
    "72%截断=$($sorted.Count - $eligible.Count) 网段截断=$($cut.Subnet) 入选=$($chosen.Count)")
if (!$sorted.Count -and $MinCount -eq 0) {
    Save-XhttpFile -Path $OutputPath -Lines @()
    return
}
if ($chosen.Count -lt $MinCount) {
    throw '通过真实链路复测的节点不足，保留旧结果'
}

$export = foreach ($item in ($chosen | Sort-Object @{ Expression = 'Score'; Descending = $true }, Latency, IP)) {
    [pscustomobject]@{
        'IP 地址'        = $item.IP
        '已发送'         = $item.Sent
        '已接收'         = $item.Received
        '丢包率'         = [math]::Round(1.0 - ($item.Received / [double]$item.Sent), 3)
        '平均延迟'       = $item.Latency
        '下载速度(MB/s)' = $item.Speed
        '地区码'         = $item.Region
        '综合评分'       = $item.Score
    }
}

# 先写历史再原子替换榜单，避免历史写入失败污染已发布结果。
if ($ArchivePath -and !$Light) {
    Save-XhttpArchive -Path $ArchivePath -Winners $export -Now ([datetime]::UtcNow)
}
if ($History -and !$Light) {
    Save-XhttpFile -Path $History -Lines ($sorted | ConvertTo-Csv -NoTypeInformation)
}
Save-XhttpFile -Path $OutputPath -Lines ($export | ConvertTo-Csv -NoTypeInformation)
