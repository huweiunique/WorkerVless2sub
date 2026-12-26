param(
    [string]$CloudflareST = "",
    [Alias("Top")]
    [int]$MaxNodes = 0,
    [double]$MaxLatency = 200,
    [double]$MinSpeed = 5,
    [int]$MinCount = 3,
    [string]$Branch = "main",
    [switch]$MeasureOnly,
    [string]$CsvPath,
    [switch]$MergeOnly,
    [string]$LocalCsvPath,
    [string]$RemoteCsvPath,
    [ValidateRange(1, 2147483)]
    [int]$CfstTimeoutSeconds = 1800,
    [switch]$Census,
    [string]$IpListFile = "",
    [ValidateRange(1, 256)]
    [int]$CensusThreads = 128
)

$ErrorActionPreference = "Stop"

$TestUrl = $env:BEST_IP_TEST_URL
# 优先可缓存大文件（CF-Cache-Status: HIT），避免 DYNAMIC 回源拖高 HTTPing 延迟。
# 来源 CloudflareSpeedTest#168；小文件测不满高带宽，官方 speed.cloudflare.com 过大约 95MB 会 403。
if ([string]::IsNullOrWhiteSpace($TestUrl)) { $TestUrl = "https://cloudflare.cdn.openbsd.org/pub/OpenBSD/7.9/src.tar.gz" }
# 默认 HTTPing（与下载共用 -url）；设 BEST_IP_HTTPING=0 可退回 TCPing。
$UseHttping = $env:BEST_IP_HTTPING -ne '0'

function Resolve-MaxNodes {
    param([int]$Requested)
    if ($Requested -gt 0) { return $Requested }
    $fromEnv = $env:BEST_IP_MAX
    if ($fromEnv -match '^\d+$' -and [int]$fromEnv -gt 0) { return [int]$fromEnv }
    return 30
}

function Wait-CfstPortHeadroom {
    if ($env:OS -ne 'Windows_NT') { return [pscustomobject]@{ Degraded = $false } }

    try {
        $setting = Get-NetTCPSetting -SettingName Internet -ErrorAction Stop
        $firstPort = [int]$setting.DynamicPortRangeStartPort
        $portCount = [int]$setting.DynamicPortRangeNumberOfPorts
        if ($firstPort -lt 1 -or $portCount -lt 1) { throw '动态端口范围无效。' }
        $lastPort = $firstPort + $portCount - 1
    }
    catch {
        return [pscustomobject]@{ Degraded = $true }
    }

    $minimumFree = [Math]::Ceiling($portCount / 4)
    $maxChecks = 5
    for ($check = 1; $check -le $maxChecks; $check++) {
        try {
            $usedPorts = @(Get-NetTCPConnection -ErrorAction Stop |
                Where-Object { $_.LocalPort -ge $firstPort -and $_.LocalPort -le $lastPort } |
                Select-Object -ExpandProperty LocalPort -Unique).Count
        }
        catch {
            return [pscustomobject]@{ Degraded = $true }
        }
        $free = $portCount - $usedPorts
        if ($free -ge $minimumFree) {
            Write-Host "动态 TCP 端口余量估算: $free / $portCount。"
            return [pscustomobject]@{ Degraded = $false }
        }
        if ($check -lt $maxChecks) {
            Write-Warning "动态 TCP 端口余量估算仅 $free / $portCount。等待 15 秒后重查。"
            Start-Sleep -Seconds 15
        }
    }
    throw "等待 60 秒后动态 TCP 端口余量估算仍仅 $free / $portCount。本轮停止新增测速连接。"
}

function Get-RowIp {
    param($Row)
    $ip = $Row.'IP 地址'
    if (-not $ip) { $ip = $Row.IP }
    if (-not $ip) { $ip = $Row.'地址' }
    return "$ip".Trim()
}

function Import-SpeedRows {
    param(
        [string]$Path,
        [switch]$AllIps,
        [switch]$ApplyLatencyLimit
    )
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $rows = @(Import-Csv -LiteralPath $Path -Encoding UTF8)
    foreach ($row in $rows) {
        $ip = Get-RowIp -Row $row
        if (-not $ip) { continue }
        if ($AllIps) {
            [pscustomobject]@{ Ip = $ip }
            continue
        }
        $speedText = $row.'下载速度(MB/s)'
        if ($null -eq $speedText) { $speedText = $row.'下载速度' }
        $latencyText = $row.'平均延迟'
        $lossText = $row.'丢包率'
        $region = $row.'地区码'
        $speed = 0.0
        $latency = 0.0
        $loss = 1.0
        $speedValid = [double]::TryParse("$speedText", [ref]$speed)
        $latencyValid = [double]::TryParse("$latencyText", [ref]$latency)
        $lossValid = [double]::TryParse("$lossText", [ref]$loss)
        if ($ApplyLatencyLimit -and (-not ($speedValid -and $latencyValid -and $lossValid) -or
            -not ($latency -ge 0 -and $latency -le $MaxLatency) -or
            [double]::IsInfinity($speed) -or $loss -ne 0)) { continue }
        if ($ip -and $speed -ge $MinSpeed -and $loss -le 0) {
            [pscustomobject]@{
                Ip        = $ip
                Sent      = $row.'已发送'
                Received  = $row.'已接收'
                Loss      = $loss
                Latency   = $latency
                Speed     = $speed
                Region    = "$region"
            }
        }
    }
}

function Merge-SpeedRows {
    param(
        [object[]]$Rows,
        [int]$Limit
    )
    $best = @{}
    foreach ($row in $Rows) {
        $key = $row.Ip.ToLowerInvariant()
        if (-not $best.ContainsKey($key)) {
            $best[$key] = $row
            continue
        }
        $current = $best[$key]
        if ($row.Speed -gt $current.Speed -or ($row.Speed -eq $current.Speed -and $row.Latency -lt $current.Latency)) {
            $best[$key] = $row
        }
    }
    return @($best.Values |
        Sort-Object -Property @{ Expression = 'Speed'; Descending = $true }, @{ Expression = 'Latency'; Descending = $false } |
        Select-Object -First $Limit)
}

function Export-SpeedRows {
    param(
        [object[]]$Rows,
        [string]$Path
    )
    $exportRows = foreach ($row in $Rows) {
        [pscustomobject]@{
            'IP 地址'          = $row.Ip
            '已发送'           = $row.Sent
            '已接收'           = $row.Received
            '丢包率'           = ('{0:0.00}' -f $row.Loss)
            '平均延迟'         = ('{0:0.00}' -f $row.Latency)
            '下载速度(MB/s)'   = ('{0:0.00}' -f $row.Speed)
            '地区码'           = $row.Region
        }
    }
    $exportRows | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
}

function Save-SpeedRows {
    param(
        [object[]]$Rows,
        [string]$Path
    )
    $scratch = Join-Path (Split-Path -Parent $Path) ('.cfst-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($scratch)
    try {
        $newCsv = Join-Path $scratch 'result.csv'
        Export-SpeedRows -Rows $Rows -Path $newCsv
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($newCsv, $Path, (Join-Path $scratch 'previous.csv'))
        }
        else {
            [IO.File]::Move($newCsv, $Path)
        }
    }
    finally {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
$targetCsv = Join-Path $repoRoot "cloudflare-result.csv"
if ($PSBoundParameters.ContainsKey('CsvPath')) {
    if (-not ($MeasureOnly -or $MergeOnly) -or [string]::IsNullOrWhiteSpace($CsvPath)) {
        throw "-CsvPath 仅用于 -MeasureOnly 或 -MergeOnly，且必须指定 CSV 路径。"
    }
    $targetCsv = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CsvPath)
}
$maxNodes = Resolve-MaxNodes -Requested $MaxNodes

if ($Census -and (-not $MeasureOnly -or -not $CsvPath -or $MergeOnly)) {
    throw '地区普查需要独立的测速输出文件。'
}

if ($MergeOnly) {
    if ($MeasureOnly -or -not $CsvPath -or -not $LocalCsvPath -or -not $RemoteCsvPath) {
        throw '-MergeOnly 需要指定 -CsvPath、-LocalCsvPath 和 -RemoteCsvPath。'
    }
    if ($MinCount -lt 1 -or -not ($MaxLatency -ge 0 -and $MinSpeed -ge 0) -or
        [double]::IsInfinity($MaxLatency) -or [double]::IsInfinity($MinSpeed)) {
        throw '合并需要正整数 MinCount、有限且非负的 MaxLatency 和 MinSpeed。'
    }
    foreach ($snapshot in @($LocalCsvPath, $RemoteCsvPath)) {
        if (-not (Test-Path -LiteralPath $snapshot -PathType Leaf)) {
            throw '合并需要两份测速 CSV 快照。'
        }
    }
    $rows = @(Import-SpeedRows -Path $LocalCsvPath -ApplyLatencyLimit) +
        @(Import-SpeedRows -Path $RemoteCsvPath -ApplyLatencyLimit)
    $mergedRows = @(Merge-SpeedRows -Rows $rows -Limit $maxNodes)
    if ($mergedRows.Count -lt $MinCount) {
        throw "合并后有效测速结果仅 $($mergedRows.Count) 条，小于最低要求 $MinCount。"
    }
    Save-SpeedRows -Rows $mergedRows -Path $targetCsv
    return
}

if ([string]::IsNullOrWhiteSpace($CloudflareST)) {
    $candidates = @(
        (Join-Path $repoRoot "tools\CloudflareSpeedTest\cfst.exe"),
        (Join-Path $repoRoot "cfst.exe"),
        (Join-Path $repoRoot "CloudflareST.exe"),
        (Join-Path $PSScriptRoot "cfst.exe"),
        (Join-Path $PSScriptRoot "CloudflareST.exe")
    )
    $CloudflareST = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
}

if (-not $CloudflareST -or -not (Test-Path -LiteralPath $CloudflareST -PathType Leaf)) {
    throw "找不到 CloudflareSpeedTest。请把 cfst.exe 放到仓库根目录，或使用 -CloudflareST 指定路径。"
}
$CloudflareST = (Resolve-Path -LiteralPath $CloudflareST).Path

$workDir = $repoRoot
Push-Location -LiteralPath $repoRoot
try {
    if ($MeasureOnly) {
        $workDir = Join-Path (Split-Path -Parent $targetCsv) ('.cfst-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($workDir)
    }
    $workNewCsv = Join-Path $workDir "result-new.csv"
    $workPrevCsv = Join-Path $workDir "result-prev.csv"
    $prevIpsFile = Join-Path $workDir "prev-ips.txt"

    Write-Host "运行 CloudflareSpeedTest"
    Write-Host "节点上限: $maxNodes（BEST_IP_MAX）"

    $cfstDir = Split-Path -Parent $CloudflareST
    $cfstExe = Split-Path -Leaf $CloudflareST

    function Invoke-Cfst {
        param(
            [string[]]$Arguments,
            [string]$Label
        )
        Write-Host "测速（$Label）..."
        if ($MeasureOnly) {
            $portStatus = Wait-CfstPortHeadroom
            $threads = if ($Census) { $CensusThreads } else { 64 }
            if ($portStatus.Degraded) {
                $threads = [Math]::Min(64, $threads)
                Write-Warning "无法读取动态 TCP 端口信息，本轮使用 $threads 并发测速。"
            }
            $Arguments += @('-n', "$threads")
            $discardCfstOutput = [bool]$Census
            $startInfo = New-Object Diagnostics.ProcessStartInfo
            $startInfo.FileName = $CloudflareST
            $startInfo.WorkingDirectory = $cfstDir
            $startInfo.UseShellExecute = $false
            if ($discardCfstOutput) {
                $startInfo.RedirectStandardOutput = $true
                $startInfo.RedirectStandardError = $true
            }
            if ($PSVersionTable.PSEdition -eq 'Desktop') {
                # PowerShell 5.1 没有 ArgumentList，按 Windows 命令行规则转义。
                $startInfo.Arguments = ($Arguments | ForEach-Object {
                    '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
                }) -join ' '
            }
            else {
                foreach ($argument in $Arguments) {
                    $startInfo.ArgumentList.Add($argument)
                }
            }

            $process = New-Object Diagnostics.Process
            $process.StartInfo = $startInfo
            $started = $false
            try {
                $started = $process.Start()
                if ($discardCfstOutput) {
                    $null = $process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
                    $null = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
                }
                if (-not $process.WaitForExit($CfstTimeoutSeconds * 1000)) {
                    throw [TimeoutException]::new("CloudflareSpeedTest 测速（$Label）超过 $CfstTimeoutSeconds 秒。")
                }
                if ($process.ExitCode -ne 0) {
                    throw "CloudflareSpeedTest 运行失败（$Label），退出码: $($process.ExitCode)"
                }
            }
            finally {
                try {
                    if ($started -and -not $process.HasExited) {
                        if ($env:OS -eq 'Windows_NT') {
                            $taskkillExitCode = & {
                                $ErrorActionPreference = 'Continue'
                                $PSNativeCommandUseErrorActionPreference = $false
                                & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $process.Id /T /F 2>&1 | Out-Null
                                $LASTEXITCODE
                            }
                            if ($taskkillExitCode -ne 0 -and -not $process.HasExited) {
                                $process.Kill()
                                [void]$process.WaitForExit(5000)
                                throw "测速进程树清理未得到确认，taskkill 退出码: $taskkillExitCode。"
                            }
                        }
                        else {
                            $process.Kill($true)
                        }
                        if (-not $process.WaitForExit(5000)) {
                            throw '测速进程仍未退出。'
                        }
                    }
                    if ($started -and $process.HasExited) {
                        Write-Host "测速进程已退出（$Label），PID: $($process.Id)。"
                    }
                }
                catch {
                    $cleanupError = [InvalidOperationException]::new("未确认测速进程树（$Label）已释放，PID: $($process.Id)。", $_.Exception)
                    $cleanupError.Data['CfstCleanupFailed'] = $true
                    throw $cleanupError
                }
                finally {
                    $process.Dispose()
                }
            }
            return
        }

        Push-Location -LiteralPath $cfstDir
        try {
            & ".\$cfstExe" @Arguments
            if ($LASTEXITCODE -ne 0) {
                throw "CloudflareSpeedTest 运行失败（$Label），退出码: $LASTEXITCODE"
            }
        }
        finally {
            Pop-Location
        }
    }

    if ($Census) {
        $censusArgs = @(
            '-httping', '-httping-code', '200', '-dd', '-url', $TestUrl,
            '-tl', "$MaxLatency", '-tlr', '0', '-p', '0', '-o', $workNewCsv
        )
        if (-not [string]::IsNullOrWhiteSpace($IpListFile)) {
            $censusArgs += @('-f', $IpListFile)
        }
        Invoke-Cfst -Label '地区普查' -Arguments $censusArgs
        if (Test-Path -LiteralPath $workNewCsv) {
            Import-Csv -LiteralPath $workNewCsv -Encoding UTF8
        }
        return
    }

    $httpingArgs = @()
    if ($UseHttping) { $httpingArgs = @("-httping", "-httping-code", "200") }

    # 第一轮：默认 IP 池，最多测出 MaxNodes 条合格结果
    Invoke-Cfst -Label "默认池" -Arguments @($httpingArgs + @(
        "-url", $TestUrl,
        "-tl", "$MaxLatency",
        "-tlr", "0",
        "-sl", "$MinSpeed",
        "-dn", "$maxNodes",
        "-p", "0",
        "-o", $workNewCsv
    ))

    if (-not (Test-Path -LiteralPath $workNewCsv)) {
        throw "未生成测速结果: $workNewCsv"
    }

    $newRows = @(Import-SpeedRows -Path $workNewCsv)

    # 第二轮：复测上一轮 cloudflare-result.csv 中的 IP，合格的参与合并
    $prevRows = @()
    $prevIps = @()
    if (Test-Path -LiteralPath $targetCsv) {
        $prevIps = @(
            Import-SpeedRows -Path $targetCsv -AllIps |
                ForEach-Object { $_.Ip } |
                Where-Object { $_ } |
                Select-Object -Unique
        )
    }

    if ($prevIps.Count -gt 0) {
        # cfst 解析 IP 列表不容忍 UTF-8 BOM
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllLines($prevIpsFile, [string[]]$prevIps, $utf8NoBom)
        try {
            Invoke-Cfst -Label "上一轮 IP 复测" -Arguments @($httpingArgs + @(
                "-url", $TestUrl,
                "-f", $prevIpsFile,
                "-tl", "$MaxLatency",
                "-tlr", "0",
                "-sl", "$MinSpeed",
                "-dn", "$($prevIps.Count)",
                "-p", "0",
                "-o", $workPrevCsv
            ))
            if (Test-Path -LiteralPath $workPrevCsv) {
                $prevRows = @(Import-SpeedRows -Path $workPrevCsv)
            }
            else {
                Write-Warning "上一轮 IP 复测未生成结果文件，本轮仅保留新测 IP。"
            }
        }
        catch {
            if ($_.Exception.Data['CfstCleanupFailed']) { throw }
            Write-Warning "上一轮 IP 复测失败，本轮仅保留新测 IP。$($_.Exception.Message)"
        }
        finally {
            Remove-Item -LiteralPath $prevIpsFile -Force -ErrorAction SilentlyContinue
        }
    }

    $mergedRows = @(Merge-SpeedRows -Rows @($newRows + $prevRows) -Limit $maxNodes)
    if ($MeasureOnly) { $MinCount = [Math]::Max(1, $MinCount) }

    if ($mergedRows.Count -lt $MinCount) {
        throw "合并后有效测速结果仅 $($mergedRows.Count) 条，小于最低要求 $MinCount；本次不覆盖旧结果。"
    }

    if ($MeasureOnly) {
        Save-SpeedRows -Rows $mergedRows -Path $targetCsv
        Write-Host "测速完成。保留 IP 数量: $($mergedRows.Count) / 上限 $maxNodes（新测 $($newRows.Count) + 复测合格 $($prevRows.Count)）"
        return
    }

    Export-SpeedRows -Rows $mergedRows -Path $targetCsv

    Remove-Item -LiteralPath $workNewCsv -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $workPrevCsv -Force -ErrorAction SilentlyContinue

    git add -- cloudflare-result.csv
    git diff --cached --quiet

    if ($LASTEXITCODE -eq 0) {
        Write-Host "优选 IP 无变化，无需提交。"
        exit 0
    }

    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    git commit -m "chore: update Cloudflare best IPs $stamp"
    if ($LASTEXITCODE -ne 0) {
        throw "git commit 失败"
    }

    git push origin $Branch
    if ($LASTEXITCODE -ne 0) {
        throw "git push 失败"
    }

    Write-Host ""
    Write-Host "完成：cloudflare-result.csv 已更新并推送到 GitHub。"
    Write-Host "保留 IP 数量: $($mergedRows.Count) / 上限 $maxNodes（新测 $($newRows.Count) + 复测合格 $($prevRows.Count)）"
}
finally {
    Pop-Location
    if ($MeasureOnly -and $workDir -ne $repoRoot) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $clearScript = Join-Path $PSScriptRoot "clear-cf-net.ps1"
    if (-not $MeasureOnly -and (Test-Path -LiteralPath $clearScript)) {
        Write-Host ""
        Write-Host "清理测速网络残留..."
        & $clearScript
    }
}
