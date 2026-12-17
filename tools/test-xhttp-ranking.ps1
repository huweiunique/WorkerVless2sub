$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'xhttp-common.ps1')

$dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
try {
    # 1. Cloudflare IPv4 白名单与 HTTPS URL 校验
    if (!(Test-CloudflareIpv4 -Ip '104.16.1.1') -or !(Test-CloudflareIpv4 -Ip '172.64.1.1') -or !(Test-CloudflareIpv4 -Ip '162.159.1.1')) {
        throw '官方 Cloudflare IPv4 校验误拒'
    }
    if ((Test-CloudflareIpv4 -Ip '127.0.0.1') -or (Test-CloudflareIpv4 -Ip '10.0.0.1') -or (Test-CloudflareIpv4 -Ip '192.0.2.1') -or (Test-CloudflareIpv4 -Ip '104.16.01.1')) {
        throw '非 Cloudflare 或非规范 IP 未被拦截'
    }
    if (!(Test-SafeHttpsUrl -Url 'https://cachefly.cachefly.net/100mb.test') -or !(Test-SafeHttpsUrl -Url 'https://speed.cloudflare.com/__down?bytes={bytes}')) {
        throw '合法 HTTPS URL 校验失败'
    }
    if ((Test-SafeHttpsUrl -Url 'http://example.com/a') -or (Test-SafeHttpsUrl -Url 'https://invalid@example.com/a') -or (Test-SafeHttpsUrl -Url 'https://example.com/a b')) {
        throw '不安全 URL 未被拦截'
    }

    # 2. 独占空闲端口分配与释放
    $l1 = New-ProbeListener
    $l2 = New-ProbeListener
    try {
        if ($l1.LocalEndpoint.Port -le 0 -or $l1.LocalEndpoint.Port -eq $l2.LocalEndpoint.Port) {
            throw '空闲端口分配重复或无效'
        }
    }
    finally {
        $l1.Stop()
        $l2.Stop()
    }

    # 3. 地区映射缓存 TTL 区分 census 与 probe，不被增量探针无限续期
    $now = [DateTime]::UtcNow
    $oldCensus = @(
        [pscustomobject]@{ IP = '104.16.1.1'; Subnet = '104.16.1'; Region = 'NRT'; Latency = 120; Source = 'census'; UpdatedUtc = $now.AddHours(-60).ToString('o') }
        [pscustomobject]@{ IP = '104.16.1.2'; Subnet = '104.16.1'; Region = 'NRT'; Latency = 110; Source = 'probe'; UpdatedUtc = $now.AddHours(-1).ToString('o') }
    )
    if (Test-ColoMapFresh -Rows $oldCensus -TtlHours 48 -NowUtc $now) {
        throw 'probe 行错误延长了过期 census 缓存有效期'
    }
    $freshCensus = @(
        [pscustomobject]@{ IP = '104.16.2.1'; Subnet = '104.16.2'; Region = 'NRT'; Latency = 115; Source = 'census'; UpdatedUtc = $now.AddHours(-2).ToString('o') }
        [pscustomobject]@{ IP = '162.159.2.1'; Subnet = '162.159.2'; Region = 'DEN'; Latency = 180; Source = 'census'; UpdatedUtc = $now.AddHours(-2).ToString('o') }
    )
    if (!(Test-ColoMapFresh -Rows $freshCensus -TtlHours 48 -NowUtc $now)) {
        throw '有效 census 缓存被误判过期'
    }
    $mergedMap = @(Merge-ColoMapRows -ExistingRows $oldCensus -FreshCensusRows $freshCensus -ProbeReportRows @(
        [pscustomobject]@{ IP = '172.64.2.1'; Region = 'NRT'; Latency = 240 }
    ) -NowUtc $now)
    if ($mergedMap.Count -ne 4 -or @($mergedMap | Where-Object { $_.IP -eq '104.16.1.1' }).Count -ne 0) {
        throw '地区映射合并未淘汰旧 census 或丢失有效 probe'
    }

    # 4. 稀有地区主机位扩展仅覆盖少量 /24 地区且均为 Cloudflare IP
    $rareIps = @(Get-RareColoExpansionIps -MapRows $freshCensus -RarePrefixLimit 4 -HostsPerPrefix 3)
    if ($rareIps.Count -ne 6 -or @($rareIps | Where-Object { !(Test-CloudflareIpv4 -Ip $_) }).Count -gt 0) {
        throw '稀有地区扩展数量或网段合法性异常'
    }

    # 5. 自适应候选池（按地区真实下载成功率+热延迟加权并保留探索）
    $mapForPool = @(
        (1..6 | ForEach-Object { [pscustomobject]@{ IP = "104.16.$_.1"; Subnet = "104.16.$_"; Region = 'SIN'; Latency = 80 + $_ } })
        (1..6 | ForEach-Object { [pscustomobject]@{ IP = "162.159.$_.1"; Subnet = "162.159.$_"; Region = 'DEN'; Latency = 190 + $_ } })
        (1..6 | ForEach-Object { [pscustomobject]@{ IP = "172.64.$_.1"; Subnet = "172.64.$_"; Region = 'NRT'; Latency = 130 + $_ } })
    )
    $lastRep = @(
        [pscustomobject]@{ IP = '104.16.1.1'; Region = 'SIN'; Attempts = 9; Downloads = 0; Warm = 900 }
        [pscustomobject]@{ IP = '162.159.1.1'; Region = 'DEN'; Attempts = 9; Downloads = 9; Warm = 250 }
        [pscustomobject]@{ IP = '172.64.1.1'; Region = 'NRT'; Attempts = 9; Downloads = 9; Warm = 240 }
    )
    $pool = @(New-XhttpPool -Map $mapForPool -HistoryRows @() -LastReport $lastRep -Count 12)
    $sinCount = @($pool | Where-Object { $_.Region -eq 'SIN' }).Count
    $goodCount = @($pool | Where-Object { $_.Region -in @('DEN', 'NRT') }).Count
    if ($pool.Count -ne 12 -or $sinCount -eq 0 -or $sinCount -ge 4 -or $goodCount -lt 9) {
        throw "自适应候选池配额分配异常: SIN=$sinCount Good=$goodCount"
    }

    # 同样零失败时，给稳定低延迟地区更多名额，但不能把其他地区全部挤走。
    $stableReport = @(foreach ($region in 'SIN','DEN','NRT') {
        foreach ($sample in 1..4) {
            [pscustomobject]@{ Region = $region; Attempts = 3; Downloads = 3; OK = 3; Rounds = 3
                Warm = if ($region -eq 'DEN') { 245 } else { 185 }
                Jitter = if ($region -eq 'SIN') { 300 } else { 25 } }
        }
    })
    $favored = @(New-XhttpPool -Map $mapForPool -HistoryRows @() -LastReport $stableReport -Count 12)
    if (@($favored | Where-Object Region -eq 'NRT').Count -lt 6 -or @($favored.Region | Sort-Object -Unique).Count -ne 3) {
        throw '稳定低延迟地区分配不合理'
    }

    $ordered = @(1..9 | ForEach-Object {
        [pscustomobject]@{ Region = if ($_ -le 6) { 'NRT' } else { "R$_" }; Order = $_ }
    })
    $picked = @(Select-XhttpFinalists -Candidates $ordered -Count 4)
    if ($picked.Count -ne 4 -or ($picked[0..2].Order -join ',') -ne '1,2,3') {
        throw '地区探索占用了低延迟节点的下载复测名额'
    }

    $fresh = @([pscustomobject]@{ 'IP 地址' = '104.16.1.1'; '地区码' = 'NRT' })
    $previous = @($fresh[0], [pscustomobject]@{ 'IP 地址' = '172.64.1.1'; '地区码' = 'DEN' }, [pscustomobject]@{ 'IP 地址' = '127.0.0.1' })
    $union = @(New-XhttpRunoffPool -Challengers $fresh -Incumbents $previous)
    if ($union.Count -ne 2 -or $union[1].'地区码' -ne 'DEN') { throw '复核候选去重或地址过滤失败' }
    if (@(New-XhttpRunoffPool -Challengers $fresh -Incumbents @()).Count -ne 1) { throw '首轮复核候选异常' }

    # 6. 预算计划：0 表示不限量，设上限时按单轮预算收缩或报错
    if ((Get-DownloadPlan -Budget 0 -Used 999999999 -Size 15000000 -Finalists 20 -Rounds 3) -ne 20) {
        throw '不限量预算模式未返回完整名额'
    }
    if ((Get-DownloadPlan -Budget 300000000 -Used 120000000 -Size 15000000 -Finalists 20 -Rounds 3) -ne 4) {
        throw '有上限预算名额计算错误'
    }
    $budgetBlocked = $false
    try { [void](Get-DownloadPlan -Budget 100000000 -Used 90000000 -Size 15000000 -Finalists 20 -Rounds 3) } catch { $budgetBlocked = $true }
    if (!$budgetBlocked) { throw '预算耗尽未拦截' }

    # 7. 双 204 解析与窗口下载解析（含 206 完整、窗口超时 exit 28、429 镜像限流）
    $dual = Parse-DualProbeOutput -Output "204 0.950 1`n204 0.245 0`n"
    if (!$dual.Success -or !$dual.Reused -or $dual.ColdMs -ne 950 -or $dual.WarmMs -ne 245) {
        throw '双 204 解析失败'
    }
    $dlFull = Parse-WindowDownloadOutput -Output '206 0.40 15000000 3.40' -ExitCode 0 -TargetBytes 15000000
    if (!$dlFull.Success -or $dlFull.IsMirrorError -or [math]::Abs($dlFull.SustainedSpeed - 5.0) -gt 0.01) {
        throw '完整 206 下载解析错误'
    }
    $dlWin = Parse-WindowDownloadOutput -Output '206 0.50 10000000 8.00' -ExitCode 28 -TargetBytes 15000000
    if (!$dlWin.Success -or $dlWin.IsMirrorError -or [math]::Abs($dlWin.SustainedSpeed - 1.333) -gt 0.01) {
        throw '窗口超时有效下载被误拒'
    }
    $dl429 = Parse-WindowDownloadOutput -Output '429 0.20 120 0.21' -ExitCode 0 -TargetBytes 15000000
    if ($dl429.Success -or !$dl429.IsMirrorError) {
        throw '429 镜像限流未识别为镜像错误'
    }

    # 8. 评分权衡：低延时+稳定必须高于高延时慢冷启纯高速节点
    $lowLatStable = Get-XhttpScore -WarmLatency 240 -ColdLatency 800 -Jitter 30 -SuccessRate 1.0 -HistoryStability 1.0 -SustainedSpeed 4.5 -WorstSpeed 4.0
    $highLatFast = Get-XhttpScore -WarmLatency 520 -ColdLatency 1600 -Jitter 220 -SuccessRate 0.83 -HistoryStability 0.8 -SustainedSpeed 7.5 -WorstSpeed 2.0
    if ($lowLatStable -le $highLatFast) {
        throw "低延时稳定评分($lowLatStable)未高于高延时抖动节点($highLatFast)"
    }

    $same = @{ColdLatency=800; SuccessRate=1; HistoryStability=1; SustainedSpeed=7; WorstSpeed=6}
    $fast = Get-XhttpScore @same -WarmLatency 185 -Jitter 35
    $steady = Get-XhttpScore @same -WarmLatency 215 -Jitter 15
    $unstable = Get-XhttpScore @same -WarmLatency 185 -Jitter 300
    if ($fast -le $steady -or $unstable -ge $steady) { throw '低延迟奖励不足或压过了抖动惩罚' }

    $veryFast = Get-XhttpScore @same -WarmLatency 100 -Jitter 15
    $fastStable = Get-XhttpScore @same -WarmLatency 170 -Jitter 15
    $fastNoisy = Get-XhttpScore @same -WarmLatency 100 -Jitter 200
    if ($veryFast - $fastStable -lt 4 -or $fastNoisy -ge $fastStable -or $veryFast -gt 100) {
        throw '稳定的百毫秒线路未获优先，或高波动样本奖励过大'
    }

    # 9. rank-xhttp.ps1 端到端回归：兼容旧 9 列输入、质量门槛、网段/地区多样性、历史先写与失败保护、Light 模式
    $inputFile = Join-Path $dir 'report.csv'
    $outputFile = Join-Path $dir 'out.csv'
    $history = Join-Path $dir 'history.csv'
    $rank = Join-Path $PSScriptRoot 'rank-xhttp.ps1'
    @'
IP,Region,Order,Rounds,OK,Downloads,Latency,Jitter,Speed
192.0.2.1,NRT,1,3,3,3,3000,1000,2
192.0.2.2,NRT,2,3,3,3,200,5,1.8
192.0.2.3,NRT,3,3,3,3,210,10,1.7
198.51.100.1,SIN,4,3,1,1,20,0,10
203.0.113.1,SIN,5,3,3,3,300,20,1
'@ | Set-Content -LiteralPath $inputFile -Encoding UTF8
    & $rank -Report $inputFile -OutputPath $outputFile -History $history
    $out = @(Import-Csv -LiteralPath $outputFile -Encoding UTF8)
    if ($out.Count -ne 3 -or $out[0].'IP 地址' -ne '192.0.2.2' -or $out[2].'IP 地址' -ne '203.0.113.1') {
        throw '旧版 9 列排序或去重失败'
    }
    if (!(Test-Path -LiteralPath $history)) { throw '未写出历史文件' }

    $before = (Get-FileHash -LiteralPath $outputFile).Hash
    try {
        & $rank -Report $inputFile -OutputPath $outputFile -MinCount 5
        throw '缺少最低数量校验'
    }
    catch {
        if ($_.Exception.Message -notlike '通过真实链路*') { throw }
    }
    if ((Get-FileHash -LiteralPath $outputFile).Hash -ne $before) { throw '失败覆盖旧结果' }

    & $rank -Report $inputFile -OutputPath $outputFile -History $history -Light
    if (@(Import-Csv -LiteralPath $outputFile -Encoding UTF8).Count -ne 3) { throw '轻量刷新失败' }

    # 新 18 列输入与劣质地区隔离测试（质量门槛阻止劣质地区借地区配额挤进榜单）
    $richReport = Join-Path $dir 'rich.csv'
    @'
IP,Region,Order,Rounds,OK,Downloads,Attempts,Latency,Cold,Warm,Jitter,Speed,TotalSpeed,Sustained,Worst,DownloadTTFB,Reused,Payload
104.16.1.1,NRT,1,3,3,3,3,240,800,240,25,5.2,4.4,5.2,4.8,410,3,45000000
104.16.2.1,NRT,2,3,3,3,3,250,820,250,30,4.9,4.1,4.9,4.5,420,3,45000000
162.159.1.1,DEN,3,3,3,3,3,260,900,260,35,6.0,5.0,6.0,5.4,430,3,45000000
162.159.2.1,FRA,4,3,3,3,3,380,1050,380,45,4.2,3.5,4.2,3.8,510,3,45000000
172.64.1.1,SIN,5,3,3,3,3,1700,2600,1700,800,0.45,0.3,0.45,0.22,1900,0,2000000
'@ | Set-Content -LiteralPath $richReport -Encoding UTF8
    $richOut = Join-Path $dir 'rich-out.csv'
    $richHist = Join-Path $dir 'rich-hist.csv'
    & $rank -Report $richReport -OutputPath $richOut -History $richHist -Top 4 -MinCount 3
    $richRows = @(Import-Csv -LiteralPath $richOut -Encoding UTF8)
    if ($richRows.Count -ne 4 -or @($richRows | Where-Object { $_.'地区码' -eq 'SIN' }).Count -gt 0) {
        throw '劣质地区未被质量门槛拦截'
    }

    & $rank -Report $richReport -OutputPath $richOut -MinSpeed 5 -MinCount 2
    if (@(Import-Csv -LiteralPath $richOut).Count -ne 2) { throw '最低实测速度未生效' }

    # 单轮失败、抖动过高和冷启动过慢的样本不能靠高下载速度进入榜单。
    $badRows = @(Import-Csv -LiteralPath $richReport)
    $badRows[0].OK = 2
    $badRows[1].Jitter = 351
    $badRows[2].Cold = 1501
    $badRows | Export-Csv -LiteralPath $richReport -NoTypeInformation -Encoding UTF8
    & $rank -Report $richReport -OutputPath $richOut -MinCount 1
    $only = @(Import-Csv -LiteralPath $richOut)
    if ($only.Count -ne 1 -or $only[0].'地区码' -ne 'FRA') { throw '不稳定样本进入榜单' }

    # 超过上限只取前 30 条。未满时也不能下调分数线。
    $quality = @(1..35 | ForEach-Object {
        [pscustomobject]@{
            IP = "104.16.$_.1"; Region = if ($_ % 2) { 'NRT' } else { 'LAX' }
            Rounds = 3; OK = 3; Downloads = 3; Cold = 600; Warm = 150 + $_
            Jitter = 10; Sustained = 8; Worst = 7
        }
    })
    $weak = [pscustomobject]@{
        IP = '104.17.1.1'; Region = 'DEN'; Rounds = 3; OK = 3; Downloads = 2
        Cold = 1400; Warm = 430; Jitter = 300; Sustained = 5; Worst = 2.5
    }
    # 满足单项门槛、约为榜首 68% 的节点，旧版会用它补位。
    $borderline = [pscustomobject]@{
        IP = '104.17.2.1'; Region = 'DEN'; Rounds = 3; OK = 3; Downloads = 3
        Cold = 1200; Warm = 350; Jitter = 180; Sustained = 5; Worst = 3
    }
    foreach ($count in 35, 25, 6) {
        ($quality[0..($count-1)] + $borderline + $weak) | Export-Csv -LiteralPath $inputFile -NoTypeInformation
        & $rank -Report $inputFile -OutputPath $outputFile -MinSpeed 5
        $list = @(Import-Csv -LiteralPath $outputFile)
        if ($list.Count -ne [math]::Min(30, $count) -or $weak.IP -in $list.'IP 地址' -or $borderline.IP -in $list.'IP 地址') { throw "优选数量或评分门槛错误 $count" }
    }
    $before = (Get-FileHash $outputFile).Hash
    ($quality[0..1] + $weak) | Export-Csv -LiteralPath $inputFile -NoTypeInformation
    $rejected = $false
    try { & $rank -Report $inputFile -OutputPath $outputFile -MinSpeed 5 }
    catch { if ($_.Exception.Message -notlike '通过真实链路*') { throw }; $rejected = $true }
    if (!$rejected -or (Get-FileHash $outputFile).Hash -ne $before) { throw '低分节点补足最低数量或覆盖旧榜' }

    $newList = @(1..30 | ForEach-Object { [pscustomobject]@{ 'IP 地址' = "104.16.$_.1"; '地区码' = 'NRT' } })
    $oldList = @(1..30 | ForEach-Object { [pscustomobject]@{ 'IP 地址' = "104.17.$_.1"; '地区码' = 'LAX' } })
    $all = @(New-XhttpRunoffPool -Challengers $newList -Incumbents $oldList)
    if ($all.Count -ne 60 -or $oldList[-1].'IP 地址' -notin $all.'IP 地址') { throw '新旧各 30 个节点未完整进入复核' }
    $oldList[0] = $newList[-1]
    if (@(New-XhttpRunoffPool -Challengers $newList -Incumbents $oldList).Count -ne 59) { throw '合并去重失败' }

    # 最快的线路若多次失稳，不能靠本轮好成绩入榜。失败样本也必须留在窗口里。
    . "$PSScriptRoot/xhttp-stability.ps1"
    $sampleDir = Join-Path $dir 'samples'
    $batch = $quality[0..3]
    $batch | Export-Csv $inputFile -NoTypeInformation
    $now = [datetime]::UtcNow
    foreach ($minutes in 1500, 15, 10, 5, 0) {
        $copy = @(Import-Csv $inputFile)
        if ($minutes -eq 1500) { $copy[1].OK = 0 }
        if ($minutes -eq 15) { $copy[0].OK = 0; $copy[2].Jitter = 900 }
        if ($minutes -eq 10) { $copy[0].Warm = 700 }
        $copy[3].Warm = 320
        Save-XhttpSample -Directory $sampleDir -Rows $copy -At $now.AddMinutes(-$minutes)
    }
    if (@(Get-ChildItem $sampleDir -Filter '*.csv').Count -ne 4) { throw '24 小时窗口清理失败' }
    & $rank -Report $inputFile -OutputPath $outputFile -SampleDir $sampleDir -MinCount 1
    $stable = @(Import-Csv $outputFile)
    if ($stable.Count -ne 3 -or $stable[0].'IP 地址' -ne $batch[1].IP -or $batch[0].IP -in $stable.'IP 地址') {
        throw '跨时段稳定性排序或淘汰失败'
    }
    & $rank -Report $inputFile -OutputPath $outputFile -SampleDir $sampleDir -MinCount 1 -Light -History $inputFile
    if ($batch[0].IP -in (Import-Csv $outputFile).'IP 地址') { throw '轻量复核遗漏稳定性检查' }

    # 同一任务的两份失败只算一次，下一次独立失败才淘汰。未参与下载不记失败。
    $dualDir = Join-Path $dir 'dual'
    $dual = @($batch | Select-Object *, @{n='Attempts';e={3}}, @{n='TotalSpeed';e={5.5}})
    $dual[0].Sustained = 4
    $dual[1].Attempts = 0
    $dual[1].Downloads = 0
    $dual[1].Sustained = 0
    $dual[2].Jitter = 160
    Save-XhttpSample -Directory $dualDir -Rows $dual -At $now
    Save-XhttpSample -Directory $dualDir -Rows ($dual + $dual) -At $now
    $stats = Get-XhttpStability -Directory $dualDir -MaxWarmLatency 300
    if ($stats[$dual[3].IP].PassedRuns -ne 1) { throw '同一任务产生多个独立通过记录' }
    if ($stats[$dual[0].IP].Reject -or $stats[$dual[0].IP].Penalty -ne 8 -or
        $stats[$dual[1].IP].Penalty -ne 0 -or $stats[$dual[2].IP].Penalty -ne 8) { throw '异常合并或下载判定错误' }
    Save-XhttpSample -Directory $dualDir -Rows $dual -At $now.AddHours(-1)
    if (!(Get-XhttpStability -Directory $dualDir -MaxWarmLatency 450)[$dual[0].IP].Reject) { throw '重复下载不达标未拦截' }

    # 持续速度相同时优先选择计入首字节后更快的节点，保留 CSV 单位。
    $dual[0].Sustained = 8
    $dual[0].TotalSpeed = 2.5
    $dual | Export-Csv $inputFile -NoTypeInformation
    & $rank -Report $inputFile -OutputPath $outputFile -MinCount 2 -MinSpeed 5
    $list = @(Import-Csv $outputFile)
    if ($list.Count -ne 2 -or $list[0].'IP 地址' -ne $dual[3].IP -or [double]$list[0].'下载速度(MB/s)' -ne 8) {
        throw '全程速度排序或抖动拦截错误'
    }
    $dual[0].Warm = 301
    $dual | Export-Csv $inputFile -NoTypeInformation
    & $rank -Report $inputFile -OutputPath $outputFile -MinCount 1 -MinSpeed 5 -MaxWarmLatency 300
    if (@(Import-Csv $outputFile).Count -ne 1) { throw '低延迟门槛未生效' }
    # 先保留网段覆盖，再给同段第 3、4 个合格节点机会。不引入第 5 个。
    $cluster = @(1..6 | ForEach-Object {
        [pscustomobject]@{ IP="104.16.1.$_"; Region='NRT'; Rounds=3; OK=3; Downloads=3
            Cold=500; Warm=150+$_; Jitter=10; Sustained=7; Worst=6 }
    })
    ($cluster + $quality[1..2] + $weak) | Export-Csv $inputFile -NoTypeInformation
    & $rank -Report $inputFile -OutputPath $outputFile -MinSpeed 5
    $chosen = @(Import-Csv $outputFile)
    if ($chosen.Count -ne 6 -or @($chosen | Where-Object { $_.'IP 地址' -like '104.16.1.*' }).Count -ne 4) {
        throw '同段合格节点未按 4 个封顶'
    }
    & $rank -Report $inputFile -OutputPath $outputFile -MinSpeed 5 -Top 4
    if (@(Import-Csv $outputFile | Where-Object { $_.'IP 地址' -like '104.16.1.*' }).Count -ne 2) { throw '未先分散网段' }

    $archive = Join-Path $dir 'weekly.csv'
    Save-XhttpArchive -Path $archive -Winners $chosen -Now $now.AddDays(-8)
    Save-XhttpArchive -Path $archive -Winners $chosen[0..1] -Now $now.AddDays(-6)
    Save-XhttpArchive -Path $archive -Winners $chosen[0..0] -Now $now
    $saved = @(Get-XhttpArchive -Path $archive -Now $now)
    if ($saved.Count -ne 2 -or @(Get-XhttpArchive -Path $archive -Now $now.AddDays(2)).Count -ne 1) { throw '历史过期或去重异常' }
    $many = @(1..160 | ForEach-Object { [pscustomobject]@{IP="104.17.$_.1"; Subnet="104.17.$_"; Region='LAX'; Latency=100} })
    $pool = @(New-XhttpPool -Map $many -Count 120 -ArchiveRows $saved)
    if ($pool.Count -ne 120 -or ($pool.'IP 地址' | Sort-Object -Unique).Count -ne 120 -or
        $saved[0].IP -notin $pool.'IP 地址') { throw '候选数量、历史回选或去重错误' }
    # 有效旧名单必须重新过筛。轻量刷新不能延长下载成绩有效期。
    $record = Join-Path $dir 'winners.csv'
    & $rank -Report $inputFile -OutputPath $outputFile -History $history -MinSpeed 5 -ArchivePath $record
    $winners = @(Get-XhttpArchive -Path $record -Now ([datetime]::UtcNow))
    if ($winners.Count -ne 6 -or $weak.IP -in $winners.IP) { throw '未入榜节点写入历史库' }
    $recordHash = (Get-FileHash $record).Hash
    & $rank -Report $inputFile -OutputPath $outputFile -History $history -Light -MinSpeed 5 -ArchivePath $record
    if ((Get-FileHash $record).Hash -ne $recordHash) { throw '轻量刷新重置了历史有效期' }
    $pool = @(New-XhttpPool -Map $many -HistoryRows $saved -Count 120 -ArchiveRows $saved)
    if (@($pool | Where-Object { $_.'IP 地址' -in $saved.IP }).Count -ne 0) { throw '历史回选挤占已复测节点名额' }
    'PASS'
}
finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
