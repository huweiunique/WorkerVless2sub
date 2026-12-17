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
    [string]$ArchivePath
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'xhttp-common.ps1')

. "$PSScriptRoot/xhttp-stability.ps1"
$stability = Get-XhttpStability -Directory $SampleDir -MaxWarmLatency $MaxWarmLatency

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

$ranked = foreach ($row in @(Import-Csv -LiteralPath $Report -Encoding UTF8)) {
    $n = [int](To-Double $row.Rounds 0)
    $ok = [int](To-Double $row.OK 0)
    $ip = "$($row.IP)".Trim()
    $region = if ($row.PSObject.Properties['Region']) { "$($row.Region)".Trim().ToUpperInvariant() } else { '' }
    if ($n -lt 1 -or $ok -lt [math]::Ceiling(2.0 * $n / 3.0) -or $region -notmatch '^[A-Z]{0,3}$' -or $ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { continue }

    $lat = To-Double $row.Latency 0
    $warm = if ($row.PSObject.Properties['Warm']) { To-Double $row.Warm 0 } else { 0 }
    $cold = if ($row.PSObject.Properties['Cold']) { To-Double $row.Cold 0 } else { 0 }
    if ($warm -le 0) { $warm = $lat }
    if ($cold -le 0) { $cold = $lat }
    if ($warm -le 0 -or ![double]::IsFinite($warm) -or $warm -gt $MaxWarmLatency) { continue }

    $jitter = To-Double $row.Jitter 0
    if ($cold -gt 1500 -or $jitter -gt [math]::Min(350.0, $warm) -or $ok -ne $n) { continue }
    $prior = if ($past.ContainsKey($ip)) { $past[$ip] } else { $null }
    $downloads = [int](To-Double $row.Downloads 0)
    $sustained = 0.0
    $worst = 0.0
    $success = 0.0

    if ($Light) {
        if (!$prior) { continue }
        $sustained = if ($prior.PSObject.Properties['Sustained']) { To-Double $prior.Sustained 0 } else { To-Double $prior.Speed 0 }
        $worst = if ($prior.PSObject.Properties['Worst']) { To-Double $prior.Worst $sustained } else { $sustained }
        $priorSucc = To-Double $prior.Success 0.5
        $success = ([math]::Min(1.0, $ok / [double]$n) + $priorSucc) / 2.0
    }
    else {
        if ($downloads -lt [math]::Ceiling(2.0 * $n / 3.0)) { continue }
        $sustained = if ($row.PSObject.Properties['Sustained'] -and (To-Double $row.Sustained 0) -gt 0) {
            To-Double $row.Sustained 0
        }
        else {
            To-Double $row.Speed 0
        }
        $worst = if ($row.PSObject.Properties['Worst'] -and (To-Double $row.Worst 0) -gt 0) {
            To-Double $row.Worst 0
        }
        else { $sustained }
        $success = ([math]::Min($n, $ok) + [math]::Min($n, $downloads)) / (2.0 * $n)
    }

    if (![double]::IsFinite($sustained) -or $sustained -lt $MinSpeed -or $worst -lt ($MinSpeed * 0.5)) { continue }

    $priorStab = if ($prior) {
        if ($prior.PSObject.Properties['HistorySuccess']) { To-Double $prior.HistorySuccess 0.5 } else { To-Double $prior.Success 0.5 }
    }
    else { 0.5 }
    $nextHist = if ($prior) { 0.6 * $success + 0.4 * $priorStab } else { $success }

    # 计入请求等待时间，旧版报告缺少全程速度时沿用持续速度。
    $source = if ($Light) { $prior } else { $row }
    $totalSpeed = To-Double $source.TotalSpeed $sustained
    if (![double]::IsFinite($totalSpeed) -or $totalSpeed -le 0) { continue }
    $track = $stability[$ip]
    if ($track -and $track.Reject) { continue }
    # 历史只用于降权，不能把本轮慢节点抬高，也不修改对外展示的实测延迟。
    $ratedWarm = if ($track) { [math]::Max($warm, $track.Median) } else { $warm }
    # 历史项按独立达标时段逐步给分，不额外增加总分或改变入选比例。
    if ($track) { $priorStab = [math]::Min($nextHist, 0.25 * (1 + $track.PassedRuns)) }
    $score = Get-XhttpScore -WarmLatency $ratedWarm -ColdLatency $cold -Jitter $jitter `
        -SuccessRate $success -HistoryStability $priorStab -SustainedSpeed ([math]::Min($sustained, $totalSpeed)) -WorstSpeed $worst
    if ($track) { $score = [math]::Round($score - $track.Penalty, 3) }
    if ($score -le 0) { continue }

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
if ($sorted.Count -lt $MinCount) {
    throw '通过真实链路复测的节点不足，保留旧结果'
}

$bestScore = [double]$sorted[0].Score
$regionCap = [int][math]::Ceiling($Top / 2.0)
$chosen = [Collections.Generic.List[object]]::new()
$chosenIps = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

# 两轮使用相同分数线。先分散地区和网段，再按原分数线放宽到同段 4 个。
foreach ($preferDiversity in $true, $false) {
    $subnetCap = if ($preferDiversity) { 2 } else { 4 }
    foreach ($item in $sorted) {
        if ($chosen.Count -ge $Top -or $item.Score -lt 0.72 * $bestScore) { break }
        if ($chosenIps.Contains($item.IP)) { continue }
        if (@($chosen | Where-Object { $_.Subnet -eq $item.Subnet }).Count -ge $subnetCap) { continue }
        if ($preferDiversity -and @($chosen | Where-Object { $_.Region -eq $item.Region }).Count -ge $regionCap) { continue }
        $chosen.Add($item)
        [void]$chosenIps.Add($item.IP)
    }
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
