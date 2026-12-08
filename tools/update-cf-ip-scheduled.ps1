[CmdletBinding(DefaultParameterSetName = 'Measure')]
param(
    [Parameter(ParameterSetName = 'Measure')]
    [string]$CsvPath,

    [Parameter(ParameterSetName = 'Publish')]
    [switch]$Publish,

    [Parameter(ParameterSetName = 'Publish')]
    [string]$RepositoryPath,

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

function Invoke-RepositoryGit {
    param([string[]]$Arguments, [switch]$Network)

    $options = @('-c', 'core.askPass=', '-c', 'credential.interactive=false')
    if ($Network) {
        $options += @('-c', 'http.lowSpeedLimit=1024', '-c', 'http.lowSpeedTime=30', '-c', 'remote.origin.mirror=false')
        if ($proxy) { $options += @('-c', "remote.origin.proxy=$proxy") }
    }

    $nonInteractive = @{
        GIT_TERMINAL_PROMPT = '0'
        GCM_INTERACTIVE = 'Never'
        GIT_ASKPASS = $null
        SSH_ASKPASS = $null
    }
    $savedEnvironment = @{}
    try {
        foreach ($name in $nonInteractive.Keys) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $nonInteractive[$name])
        }
        # 在 Windows PowerShell 中保留 Git 的原生退出码，并避免把 URL 或凭据带进日志。
        $ErrorActionPreference = 'Continue'
        $output = @(& $git -C $repository --no-pager @options @Arguments 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "Git $($Arguments[0]) 失败，退出码 $LASTEXITCODE。"
        }
        $output | Where-Object { $_ -is [string] }
    }
    finally {
        foreach ($name in $savedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
        }
    }
}

function Push-Results {
    $range = "$remoteRef..HEAD"
    $merges = Invoke-RepositoryGit @('rev-list', '--count', '--merges', $range)
    $files = Invoke-RepositoryGit @('log', '--format=', '--name-only', '--no-renames', $range)
    $otherFiles = @($files | Where-Object { $_ -and $_ -cne $resultName })
    if ($merges -ne '0' -or $otherFiles.Count -gt 0) {
        throw '待推送提交包含合并提交或其他文件。请检查专用克隆中的 main。'
    }

    try {
        Invoke-RepositoryGit @('push', '--no-force', '--no-follow-tags', '--recurse-submodules=no', 'origin', 'HEAD:refs/heads/main') -Network | Out-Null
    }
    catch {
        throw "$($_.Exception.Message) CSV 提交已保存在本地，下次发布将重试。"
    }
    Write-Host '已推送优选 IP 到 origin/main。'
}

$logRoot = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($logRoot)) { $logRoot = [IO.Path]::GetTempPath() }
$logDir = Join-Path $logRoot 'WorkerVless2sub\cfst-logs'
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

        $status = @(Invoke-RepositoryGit @('status', '--porcelain=v1', '--untracked-files=no'))
        if (@($status | Where-Object { $_ -cne " M $resultName" }).Count -gt 0) {
            throw '专用克隆有暂存改动或其他已跟踪文件的改动。请检查后重试。'
        }
        Invoke-RepositoryGit @('ls-files', '--error-unmatch', '--', $resultName) | Out-Null

        Invoke-RepositoryGit @('rev-parse', '--verify', "$remoteRef^{commit}") | Out-Null
        $fetchSucceeded = $true
        try {
            Invoke-RepositoryGit @('fetch', '--no-tags', '--no-recurse-submodules', 'origin', "+refs/heads/main:$remoteRef") -Network | Out-Null
        }
        catch {
            $fetchSucceeded = $false
            Write-Warning "$($_.Exception.Message) 将使用本地缓存的 origin/main 继续测速，结果保存在本地。"
        }
        $ahead, $behind = (Invoke-RepositoryGit @('rev-list', '--left-right', '--count', "HEAD...$remoteRef")) -split '\s+'
        if ([int]$ahead -gt 0 -and [int]$behind -gt 0) {
            throw '专用克隆的 main 与 origin/main 已分叉。请检查后重试。'
        }
        if ([int]$behind -gt 0) {
            Invoke-RepositoryGit @('merge', '--ff-only', $remoteRef) | Out-Null
            Write-Host '已将本地 main 快进到 origin/main。'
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
    & (Join-Path $PSScriptRoot 'update-cf-ip.ps1') @measure

    if ($Publish) {
        $changed = Invoke-RepositoryGit @('diff', '--name-only', 'HEAD', '--', $resultName)
        if ($changed) {
            $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
            Invoke-RepositoryGit @('commit', '--only', '--no-gpg-sign', '-m', "chore: 更新 Cloudflare 优选 IP $stamp", '--', $resultName) | Out-Null
        }
        else {
            Write-Host '优选 IP 无变化，本轮无需提交。'
        }
        if (-not $fetchSucceeded) {
            throw '本轮测速结果已保存在本地。Git fetch 失败，本轮发布未完成。'
        }
        if ($changed -or [int]$ahead -gt 0) {
            Push-Results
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
