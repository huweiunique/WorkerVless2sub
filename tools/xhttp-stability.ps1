# 每次任务每个 IP 只记一次。以 UTC 文件名确定时效，复制目录不会延长样本寿命。
function Save-XhttpSample {
    param([string]$Directory, [object[]]$Rows, [datetime]$At, [double]$MinSpeed = 5)
    $stamp = $At.ToString('yyyyMMddHHmmssfffffff')
    $file = Join-Path $Directory "$stamp.csv"
    $records = foreach ($group in ($Rows | Group-Object IP)) {
        $failed = $false
        $warm = 0.0
        foreach ($row in $group.Group) {
            $warm = [math]::Max($warm, [double]$row.Warm)
            if ([int]$row.OK -ne [int]$row.Rounds -or [double]$row.Warm -le 0 -or
                [double]$row.Cold -le 0 -or [double]$row.Cold -gt 1500 -or
                [double]$row.Jitter -gt [math]::Min(350.0, [double]$row.Warm)) { $failed = $true }
            # 未分到下载名额和轻量任务都没有下载样本，不记为低速。
            if ([int]$row.Attempts -gt 0 -and ([int]$row.Downloads -lt [math]::Ceiling(2.0 * $row.Rounds / 3) -or
                [double]$row.Sustained -lt $MinSpeed -or [double]$row.Worst -lt $MinSpeed / 2)) { $failed = $true }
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
    param([string]$Directory, [double]$MaxWarmLatency)
    $stats = @{}
    if (!$Directory -or !(Test-Path -LiteralPath $Directory -PathType Container)) { return $stats }
    $now = [datetime]::UtcNow
    $start = $now.AddHours(-24).ToString('yyyyMMddHHmmssfffffff')
    $end = $now.ToString('yyyyMMddHHmmssfffffff')
    $files = Get-ChildItem -LiteralPath $Directory -File -Filter '*.csv' |
        Where-Object { $_.BaseName -match '^\d{21}$' -and $_.BaseName -ge $start -and $_.BaseName -le $end } |
        Sort-Object Name
    $samples = foreach ($file in $files) { Import-Csv -LiteralPath $file.FullName -Encoding UTF8 }
    foreach ($group in ($samples | Group-Object IP)) {
        $passed = [Collections.Generic.List[double]]::new()
        foreach ($sample in $group.Group) {
            if ($sample.Failed -eq '0' -and [double]$sample.Warm -gt 0 -and [double]$sample.Warm -le $MaxWarmLatency) {
                $passed.Add([double]$sample.Warm)
            }
        }
        $missed = $group.Count - $passed.Count
        # 一次异常抵消 170 至 220 ms 区间的全部速度奖励，重复异常直接淘汰。
        $stats[$group.Name] = [pscustomobject]@{
            PassedRuns = $passed.Count
            Reject = $missed -ge 2
            Median = Get-XhttpMedian -Values $passed.ToArray()
            Penalty = 8 * $missed
        }
    }
    return $stats
}
