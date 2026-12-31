[CmdletBinding(DefaultParameterSetName = 'Measure')]
param(
    [Parameter(ParameterSetName = 'Measure')]
    [string]$CsvPath,

    [Parameter(ParameterSetName = 'Publish')]
    [switch]$Publish,

    [Parameter(ParameterSetName = 'Publish')]
    [string]$RepositoryPath,

    [Parameter(ParameterSetName = 'Publish')]
    [ValidateRange(1, 2147483)]
    [int]$GitNetworkTimeoutSeconds = 90,

    [switch]$Xhttp,
    [string]$LogDir = '',
    [string]$CloudflareST = '',
    [Alias('Top')]
    [int]$MaxNodes = 0,
    [double]$MaxLatency = 200,
    [double]$MinSpeed = 5,
    [ValidateRange(1, 2147483647)]
    [int]$MinCount = 3
)

$ErrorActionPreference = 'Stop'
$resultName = 'cloudflare-result.csv'
$remoteRef = 'refs/remotes/origin/main'
$measureScript = Join-Path $PSScriptRoot 'update-cf-ip.ps1'

function Invoke-RepositoryGit {
    param([string[]]$Arguments, [switch]$Network, [string]$OutputPath)

    $options = @('-C', $repository, '--no-pager', '-c', 'core.askPass=', '-c', 'credential.interactive=false')
    if ($Network) {
        $options += @('-c', 'http.lowSpeedLimit=1024', '-c', 'http.lowSpeedTime=30', '-c', 'remote.origin.mirror=false')
        if ($proxy) { $options += @('-c', "remote.origin.proxy=$proxy") }
    }

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $git
    # PowerShell 5.1 的 ProcessStartInfo 没有 ArgumentList。
    $startInfo.Arguments = (($options + $Arguments) | ForEach-Object {
        '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
    }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
    $startInfo.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $startInfo.EnvironmentVariables['GCM_INTERACTIVE'] = 'Never'
    $startInfo.EnvironmentVariables.Remove('GIT_ASKPASS')
    $startInfo.EnvironmentVariables.Remove('SSH_ASKPASS')

    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    $fileStream = $null
    $output = $null
    try {
        if ($OutputPath) { $fileStream = [IO.File]::Open($OutputPath, 'CreateNew') }
        [void]$process.Start()
        # 并行读两路输出。Git 的网络输出可能包含 URL 或凭据。
        [void]$process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if ($Network) {
            [void]$process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
            if (-not $process.WaitForExit($GitNetworkTimeoutSeconds * 1000)) {
                if (-not $process.HasExited) {
                    try {
                        if ($env:OS -eq 'Windows_NT') {
                            $ErrorActionPreference = 'Continue'
                            & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $process.Id /T /F 2>&1 | Out-Null
                            $ErrorActionPreference = 'Stop'
                            if (-not $process.HasExited) { $process.Kill() }
                        }
                        else {
                            $process.Kill($true)
                        }
                    }
                    catch {
                        if (-not $process.HasExited) { Write-Warning '无法终止 Git 网络进程。' }
                    }
                }
                throw [TimeoutException]::new("Git $($Arguments[0]) 超过 ${GitNetworkTimeoutSeconds} 秒，已结束等待。")
            }
        }
        else {
            $stdout = if ($fileStream) {
                $process.StandardOutput.BaseStream.CopyToAsync($fileStream)
            }
            else {
                $process.StandardOutput.ReadToEndAsync()
            }
            $process.WaitForExit()
            if ($fileStream) { [void]$stdout.GetAwaiter().GetResult() }
            else { $output = $stdout.GetAwaiter().GetResult() }
        }
        if ($process.ExitCode -ne 0) {
            throw "Git $($Arguments[0]) 失败，退出码 $($process.ExitCode)。"
        }
        if ($output) {
            $output -split '\r?\n' | Where-Object { $_ -ne '' }
        }
    }
    finally {
        $process.Dispose()
        if ($fileStream) { $fileStream.Dispose() }
    }
}

function Update-OriginMain {
    param([string]$Previous, [switch]$AllowOffline)
    try {
        Invoke-RepositoryGit @('fetch', '--no-tags', '--no-recurse-submodules', '--refmap=', 'origin', 'refs/heads/main') -Network
    }
    catch {
        if (-not $AllowOffline) { throw }
        Write-Warning "$($_.Exception.Message) 将使用本地缓存的 origin/main 继续测速，结果保存在本地。"
        return
    }
    $fetched = Invoke-RepositoryGit @('rev-parse', '--verify', 'FETCH_HEAD^{commit}')
    if ($fetched -cne $Previous) {
        $rewritten = Invoke-RepositoryGit @('rev-list', '--count', '-1', "$fetched..$Previous")
        if ($rewritten -ne '0') {
            throw '远端 main 历史已改写。请检查专用克隆中的 origin/main。'
        }
        Invoke-RepositoryGit @('update-ref', $remoteRef, $fetched, $Previous)
    }
    return $fetched
}

function Assert-ResultOnly {
    param([string[]]$Paths)
    if (@($Paths | Where-Object { $_ -and $_ -cne $resultName }).Count -gt 0) {
        throw '待发布的本地改动涉及测速 CSV 以外的文件。请检查专用克隆中的 main。'
    }
}

function Assert-ResultBlob {
    param([string]$Commit)
    $entry = Invoke-RepositoryGit @('ls-tree', $Commit, '--', $resultName)
    if ($entry -notmatch '^100(644|755) blob ') {
        throw 'main 中的测速 CSV 必须是已跟踪的普通文件。'
    }
}

function Assert-PendingResults {
    param([string]$Upstream)
    $range = "$Upstream..HEAD"
    Assert-ResultOnly @(Invoke-RepositoryGit @('log', '--no-merges', '--format=', '--name-only', '--no-renames', $range))
    $merges = Invoke-RepositoryGit @('rev-list', '--min-parents=2', '--parents', $range)
    foreach ($merge in $merges) {
        $commits = $merge -split ' '
        if ($commits.Count -ne 3 -or
            (Invoke-RepositoryGit @('merge-base', $commits[2], $Upstream)) -cne $commits[2]) {
            throw '待发布的合并提交未合入已拉取的 origin/main 历史。'
        }
        Assert-ResultOnly @(Invoke-RepositoryGit @('diff', '--name-only', '--no-renames', $commits[2], $commits[0]))
    }
}

function Save-PendingResult {
    $changed = Invoke-RepositoryGit @('diff', '--name-only', 'HEAD', '--', $resultName)
    if ($changed) {
        $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Invoke-RepositoryGit @('commit', '--only', '--no-gpg-sign', '-m', "chore: 更新 Cloudflare 优选 IP $stamp", '--', $resultName) | Out-Null
    }
    else {
        Write-Host '优选 IP 无变化，本轮无需提交。'
    }
}

function Restore-InterruptedResultMerge {
    if (Test-Path -LiteralPath $mergeHeadPath) {
        $record = @(Get-Content -LiteralPath $mergeRecord -ErrorAction SilentlyContinue)
        $mergeHead = @(Get-Content -LiteralPath $mergeHeadPath)
        if ($record.Count -ne 2 -or $mergeHead.Count -ne 1 -or $record[1] -cne $mergeHead[0]) {
            throw '专用克隆有其他 Git 合并正在进行。请检查后重试。'
        }
        $commits = (Invoke-RepositoryGit @('rev-list', '--parents', '-1', 'HEAD')) -split ' '
        if ($commits[0] -ceq $record[0]) {
            Assert-ResultOnly @(Invoke-RepositoryGit @('diff', '--name-only', '--no-renames'))
            Invoke-RepositoryGit @('checkout-index', '--force', '--index', '--', $resultName) | Out-Null
            Invoke-RepositoryGit @('merge', '--abort') | Out-Null
        }
        elseif ($commits.Count -eq 3 -and $commits[1] -ceq $record[0] -and $commits[2] -ceq $record[1]) {
            Assert-ResultOnly @(Invoke-RepositoryGit @('diff', '--name-only', '--no-renames', $record[1], 'HEAD'))
            Invoke-RepositoryGit @('merge', '--quit') | Out-Null
        }
        else {
            throw '专用克隆有其他 Git 合并正在进行。请检查后重试。'
        }
        Write-Host '已恢复上一次中断的测速结果合并。'
    }
    if (Test-Path -LiteralPath $mergeDir) {
        Remove-Item -LiteralPath $mergeDir -Recurse -Force
    }
}

function Merge-PendingResults {
    param([string]$Head, [string]$Upstream)

    Assert-ResultBlob $Head
    Assert-ResultBlob $Upstream
    [void][IO.Directory]::CreateDirectory($mergeDir)
    try {
        $localCsv = Join-Path $mergeDir 'local.csv'
        $remoteCsv = Join-Path $mergeDir 'remote.csv'
        $mergedCsv = Join-Path $mergeDir 'merged.csv'
        Invoke-RepositoryGit @('cat-file', 'blob', "${Head}:$resultName") -OutputPath $localCsv
        Invoke-RepositoryGit @('cat-file', 'blob', "${Upstream}:$resultName") -OutputPath $remoteCsv

        if ($Xhttp) {
            # 保留本轮真实链路排名，不能与边缘缓存速度混排。
            Copy-Item -LiteralPath $localCsv -Destination $mergedCsv
        } else {
            & $measureScript -MergeOnly -CsvPath $mergedCsv -LocalCsvPath $localCsv -RemoteCsvPath $remoteCsv `
                -MaxNodes $MaxNodes -MaxLatency $MaxLatency -MinSpeed $MinSpeed -MinCount $MinCount
        }

        [IO.File]::WriteAllLines($mergeRecord, [string[]]@($Head, $Upstream))
        Invoke-RepositoryGit @('merge', '--no-commit', '--no-ff', '-s', 'ours', $Upstream) | Out-Null
        # 本地提交只改 CSV。把远端整棵树检出，再放回合并后的 CSV。
        Invoke-RepositoryGit @('read-tree', '-m', '-u', $Head, $Upstream) | Out-Null
        [IO.File]::Replace($mergedCsv, $CsvPath, (Join-Path $mergeDir 'previous.csv'))
        Invoke-RepositoryGit @('add', '--', $resultName) | Out-Null
        Assert-ResultOnly @(Invoke-RepositoryGit @('diff', '--cached', '--name-only', '--no-renames', $Upstream))
        Invoke-RepositoryGit @('commit', '--no-gpg-sign', '-m', 'chore: 合并并发 Cloudflare 优选 IP') | Out-Null
        Write-Host '已合并本地与远端的测速结果。'
    }
    finally {
        Restore-InterruptedResultMerge
    }
}

function Push-Results {
    param([string]$Upstream)

    $attemptLimit = 3
    for ($attempt = 1; $attempt -le $attemptLimit; $attempt++) {
        Assert-PendingResults $Upstream
        $head = Invoke-RepositoryGit @('rev-parse', 'HEAD')
        if ($head -ceq $Upstream) { return }
        $base = Invoke-RepositoryGit @('merge-base', $head, $Upstream)
        if ($base -ceq $head) {
            Invoke-RepositoryGit @('merge', '--ff-only', $Upstream) | Out-Null
            return
        }
        if ($base -cne $Upstream) {
            Merge-PendingResults -Head $head -Upstream $Upstream
            Assert-PendingResults $Upstream
        }
        Assert-ResultOnly @(Invoke-RepositoryGit @('diff', '--name-only', '--no-renames', $Upstream, 'HEAD'))

        try {
            Invoke-RepositoryGit @('push', '--no-force', '--no-follow-tags', '--recurse-submodules=no', 'origin', 'HEAD:refs/heads/main') -Network
            Write-Host '已推送优选 IP 到 origin/main。'
            return
        }
        catch {
            if ($_.Exception -is [TimeoutException] -or $attempt -eq $attemptLimit) { throw }
            $next = Update-OriginMain -Previous $Upstream
            if ($next -ceq $Upstream) { throw }
            $Upstream = $next
            Write-Host '推送期间远端 main 有更新，重新合并后重试。'
        }
    }
}

$logRoot = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($logRoot)) { $logRoot = [IO.Path]::GetTempPath() }
if (!$LogDir) { $logDir = Join-Path $logRoot 'WorkerVless2sub\cfst-logs' }
[void][IO.Directory]::CreateDirectory($logDir)
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logPath = Join-Path $logDir "$stamp-$([guid]::NewGuid().ToString('N')).log"

Start-Transcript -LiteralPath $logPath | Out-Null
$lock = $null
try {
    Write-Host "本次运行日志 $logPath"
    if ($Publish) {
        if ([string]::IsNullOrWhiteSpace($RepositoryPath)) {
            throw '发布模式需要用 -RepositoryPath 指定专用 Git 克隆。'
        }
        $repository = (Resolve-Path -LiteralPath $RepositoryPath).Path
        $gitDir = Join-Path $repository '.git'
        if (-not (Test-Path -LiteralPath $gitDir -PathType Container)) {
            throw '-RepositoryPath 必须指向独立 Git 克隆的根目录。'
        }
        $CsvPath = Join-Path $repository $resultName
    }
    elseif ([string]::IsNullOrWhiteSpace($CsvPath)) {
        throw '请用 -CsvPath 指定仅测速模式的 CSV 路径。'
    }

    $CsvPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CsvPath)
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $pathHash = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($CsvPath.ToUpperInvariant()))
    }
    finally {
        $sha256.Dispose()
    }
    $lockPath = Join-Path $logDir ([BitConverter]::ToString($pathHash) + '.lock')
    try {
        $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'Write', 'None')
    }
    catch [IO.IOException] {
        throw '无法锁定目标 CSV。请检查是否已有一轮测速正在运行。'
    }

    if ($Publish) {
        $git = (Get-Command git -CommandType Application | Select-Object -First 1).Path
        $branch = Invoke-RepositoryGit @('symbolic-ref', '--short', 'HEAD')
        if ($branch -cne 'main') { throw '专用克隆必须检出 main。' }

        $fetchUrls = @(Invoke-RepositoryGit @('remote', 'get-url', '--all', 'origin'))
        $pushUrls = @(Invoke-RepositoryGit @('remote', 'get-url', '--push', '--all', 'origin'))
        $origin = $null
        if ($fetchUrls.Count -ne 1 -or $pushUrls.Count -ne 1 -or $fetchUrls[0] -cne $pushUrls[0] -or
            -not [uri]::TryCreate($fetchUrls[0], [UriKind]::Absolute, [ref]$origin) -or
            -not $origin.Host -or $origin.Query -or $origin.Fragment) {
            throw 'origin 的拉取和推送必须使用同一个 HTTPS 或 SSH URL。'
        }
        $httpsOrigin = $origin.Scheme -eq 'https' -and -not $origin.UserInfo -and $fetchUrls[0] -notmatch '^https://[^/]*@'
        $sshOrigin = $origin.Scheme -eq 'ssh' -and $origin.UserInfo -ceq 'git'
        if (-not ($httpsOrigin -or $sshOrigin)) {
            throw 'origin 必须使用不含凭据的 HTTPS URL，或使用 git 用户的 SSH URL。'
        }

        $proxy = $env:CFST_GIT_PROXY
        if ($proxy) {
            if (-not $httpsOrigin) { throw 'CFST_GIT_PROXY 仅适用于 HTTPS origin。' }
            $proxyUri = $null
            if (-not [uri]::TryCreate($proxy, [UriKind]::Absolute, [ref]$proxyUri) -or
                $proxyUri.Scheme -notin @('http', 'https', 'socks4', 'socks4a', 'socks5', 'socks5h') -or
                -not $proxyUri.Host -or $proxy -match '@' -or $proxyUri.Query -or $proxyUri.Fragment -or
                $proxyUri.AbsolutePath -notin @('', '/')) {
                throw 'CFST_GIT_PROXY 需要指定无凭据的代理 URL。'
            }
        }

        $mergeDir = Join-Path $gitDir 'cfst-merge'
        $mergeRecord = Join-Path $mergeDir 'parents'
        $mergeHeadPath = Join-Path $gitDir 'MERGE_HEAD'
        Restore-InterruptedResultMerge
        foreach ($operation in @('CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-apply', 'rebase-merge', 'sequencer')) {
            if (Test-Path -LiteralPath (Join-Path $gitDir $operation)) {
                throw '专用克隆有 Git 操作正在进行。请检查后重试。'
            }
        }

        $status = @(Invoke-RepositoryGit @('status', '--porcelain=v1', '--untracked-files=no'))
        if (@($status | Where-Object { $_ -cne " M $resultName" }).Count -gt 0) {
            throw '专用克隆有暂存改动或其他已跟踪文件的改动。请检查后重试。'
        }
        Assert-ResultBlob 'HEAD'

        $upstream = Invoke-RepositoryGit @('rev-parse', '--verify', "$remoteRef^{commit}")
        $fetched = Update-OriginMain -Previous $upstream -AllowOffline
        if ($fetched) { $upstream = $fetched }
        Assert-PendingResults $upstream
        $head = Invoke-RepositoryGit @('rev-parse', 'HEAD')
        if ($head -cne $upstream -and (Invoke-RepositoryGit @('merge-base', $head, $upstream)) -ceq $head) {
            Assert-ResultBlob $upstream
            if ($status.Count -gt 0) {
                Save-PendingResult
            }
            else {
                Invoke-RepositoryGit @('merge', '--ff-only', $upstream) | Out-Null
                Write-Host '已将本地 main 快进到 origin/main。'
            }
        }
    }

    $measure = @{
        MeasureOnly = $true
        CsvPath = $CsvPath
        CloudflareST = $CloudflareST
        MaxNodes = $MaxNodes
        MaxLatency = $MaxLatency
        MinSpeed = $MinSpeed
        MinCount = $MinCount
    }
    if ($Xhttp) {
        $measure.Remove('MeasureOnly')
        if (-not $PSBoundParameters.ContainsKey('MaxLatency')) { $measure.MaxLatency = 400 }
        if (-not $PSBoundParameters.ContainsKey('MinSpeed')) { $measure.Remove('MinSpeed') }
        if (!$MaxNodes) { $measure.MaxNodes = 120 }
        & "$PSScriptRoot/run-xhttp.ps1" @measure -StateDir $logDir
    } else {
        & $measureScript @measure
    }

    if ($Publish) {
        Save-PendingResult
        if (-not $fetched) {
            throw '本轮测速结果已保存在本地。Git fetch 失败或超时，本轮发布未完成。'
        }
        if ((Invoke-RepositoryGit @('rev-parse', 'HEAD')) -cne $upstream) {
            try {
                $upstream = Update-OriginMain -Previous $upstream
                Push-Results -Upstream $upstream
            }
            catch {
                throw "$($_.Exception.Message) CSV 提交已保存在本地，下次发布将重试。"
            }
        }
    }
}
catch {
    Write-Host "定时测速失败。$($_.Exception.Message)"
    throw
}
finally {
    if ($lock) { $lock.Dispose() }
    Stop-Transcript | Out-Null
}
