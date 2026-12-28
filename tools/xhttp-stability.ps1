function Merge-XhttpStabilitySamples {
    param([object[]]$InitialRows, [object[]]$RunoffRows, [bool]$InitialAnomalous = $false, [bool]$RunoffAnomalous = $false)
    $covered = @{}
    foreach ($row in $RunoffRows) {
        if (!$row -or !$row.IP) { continue }
        $ip = "$($row.IP)".Trim()
        if (!$ip) { continue }
        $covered[$ip] = $true
        if (!$RunoffAnomalous) { $row }
    }
    if (!$InitialAnomalous) {
        foreach ($row in $InitialRows) {
            if (!$row -or !$row.IP) { continue }
            $ip = "$($row.IP)".Trim()
            if ($ip -and !$covered.ContainsKey($ip)) { $row }
        }
    }
}

# 每次任务每个 IP 只记一次。以 UTC 文件名确定时效，复制目录不会延长样本寿命。
function Save-XhttpSample {
    param([string]$Directory, [object[]]$Rows, [datetime]$At, [double]$MinSpeed = 5, [double]$MaxWarmLatency = 300)
    $stamp = $At.ToString('yyyyMMddHHmmssfffffff')
    $file = Join-Path $Directory "$stamp.csv"
    $records = foreach ($group in ($Rows | Group-Object IP)) {
        $failed = $false
        $warm = 0.0
        foreach ($row in $group.Group) {
            $warm = [math]::Max($warm, [double]$row.Warm)
            if (!(Test-XhttpLatencyQualified -Row $row -MaxWarmLatency $MaxWarmLatency) -or
                ([int]$row.Attempts -gt 0 -and !(Test-XhttpDownloadQualified -Row $row -MinSpeed $MinSpeed))) {
                $failed = $true
            }
        }
        [pscustomobject]@{ IP = $group.Name; Warm = $warm; Failed = [int]$failed }
    }
    $lines = $records | ConvertTo-Csv -NoTypeInformation
    if (!$lines) { throw '没有有效的延迟探测记录' }
    Save-XhttpFile -Path $file -Lines $lines
    $cutoff = $At.AddHours(-24).ToString('yyyyMMddHHmmssfffffff')
    Get-ChildItem -LiteralPath $Directory -File -Filter '*.csv' |
        Where-Object { $_.BaseName -match '^\d{21}$' -and $_.BaseName -lt $cutoff } |
        Remove-Item -Force
}

function Get-XhttpStability {
    param([string]$Directory, [int]$MinCongestionSamples = 10, [double]$MinPassRate = 0.05)
    $stats = @{}
    if (!$Directory -or !(Test-Path -LiteralPath $Directory -PathType Container)) { return $stats }
    $now = [datetime]::UtcNow
    $start = $now.AddHours(-24).ToString('yyyyMMddHHmmssfffffff')
    $end = $now.ToString('yyyyMMddHHmmssfffffff')
    $files = Get-ChildItem -LiteralPath $Directory -File -Filter '*.csv' |
        Where-Object { $_.BaseName -match '^\d{21}$' -and $_.BaseName -ge $start -and $_.BaseName -le $end } |
        Sort-Object Name
    $byIp = @{}
    foreach ($file in $files) {
        $passedCount = 0
        $valid = @(foreach ($sample in (Import-Csv -LiteralPath $file.FullName -Encoding UTF8)) {
            if (!$sample -or [string]::IsNullOrWhiteSpace("$($sample.IP)")) { continue }
            $warm = 0.0
            $passed = $sample.Failed -eq '0' -and
                [double]::TryParse($sample.Warm, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$warm) -and
                [double]::IsFinite($warm) -and $warm -gt 0
            if ($passed) { $passedCount++ }
            @{ IP = "$($sample.IP)".Trim(); Passed = $passed; Warm = $warm }
        })
        $congested = $valid.Count -ge $MinCongestionSamples -and ($passedCount / $valid.Count) -lt $MinPassRate
        foreach ($row in $valid) {
            if ($congested -and !$row.Passed) { continue }
            $ip = $row.IP
            if (!$byIp.ContainsKey($ip)) {
                $byIp[$ip] = @{ Passed = [Collections.Generic.List[double]]::new(); Missed = 0 }
            }
            if ($row.Passed) { $byIp[$ip].Passed.Add($row.Warm) }
            else { $byIp[$ip].Missed++ }
        }
    }
    foreach ($ip in $byIp.Keys) {
        $passed = $byIp[$ip].Passed
        $missed = $byIp[$ip].Missed
        $stats[$ip] = [pscustomobject]@{
            PassedRuns = $passed.Count
            MissedRuns = $missed
            Median = Get-XhttpMedian -Values $passed.ToArray()
            Penalty = [math]::Min(8, 4 * $missed)
        }
    }
    return $stats
}
