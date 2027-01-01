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

    $portTest = @{ Checks=0; Waits=0 }
    $readPorts = {
        $portTest.Checks++
        @{ Free=if ($portTest.Checks -lt 3) { 24 } else { 25 }; Total=100 }
    }
    $wait = { param($seconds) if ($seconds -ne 15) { throw '端口重查间隔错误' }; $portTest.Waits++ }
    $status = Wait-XhttpPortHeadroom -ReadPorts $readPorts -Sleep $wait
    if (!$status.Checked -or $status.Degraded -or $status.Free -ne 25 -or $portTest.Waits -ne 2) { throw '端口重查错误' }
    $status = Wait-XhttpPortHeadroom -ReadPorts $readPorts -Sleep $wait
    if (!$status.Checked -or $portTest.Waits -ne 2) { throw '余量充足仍等待' }
    $status = Wait-XhttpPortHeadroom -ReadPorts { throw '读取失败' } -Sleep $wait
    if (!$status.Degraded -or $status.Checked) { throw '端口检查未降级' }
    $portTest.Checks = $portTest.Waits = 0
    $timedOut = $false
    try {
        Wait-XhttpPortHeadroom -ReadPorts { $portTest.Checks++; @{ Free=24; Total=100 } } -Sleep $wait
    } catch [TimeoutException] { $timedOut = $true }
    if (!$timedOut -or $portTest.Checks -ne 5 -or $portTest.Waits -ne 4) { throw '端口检查超时错误' }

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
        [pscustomobject]@{ IP = '172.64.2.1'; Region = 'NRT'; Latency = 240; Rounds = 3; OK = 3 }
    ) -NowUtc $now)
    if ($mergedMap.Count -ne 4 -or @($mergedMap | Where-Object { $_.IP -eq '104.16.1.1' }).Count -ne 0) {
        throw '地区映射合并未淘汰旧 census 或丢失有效 probe'
    }

    $dirty = $oldCensus + @(
        [pscustomobject]@{ IP='104.16.1.3'; Source='probe'; Latency=0; UpdatedUtc=$now.ToString('o') }
        [pscustomobject]@{ IP='104.16.1.4'; Source='probe'; Latency=120; UpdatedUtc=$now.AddHours(-169).ToString('o') }
        [pscustomobject]@{ IP='104.16.1.5'; Source='probe'; Latency='NaN'; UpdatedUtc=$now.ToString('o') }
        [pscustomobject]@{ IP='104.16.1.7'; Source='probe'; Latency=401; UpdatedUtc=$now.ToString('o') }
    )
    $clean = @(Merge-ColoMapRows -ExistingRows $dirty -FreshCensusRows @() -NowUtc $now -ProbeReportRows @(
        [pscustomobject]@{ IP='104.16.1.1'; Region='SIN'; Rounds=3; OK=3; Warm=80 }
        [pscustomobject]@{ IP='104.16.1.2'; Region='SIN'; Rounds=3; OK=3; Warm=85; Latency=90 }
        [pscustomobject]@{ IP='104.16.1.3'; Region='SIN'; Rounds=3; OK=2; Latency=90 }
        [pscustomobject]@{ IP='104.16.1.4'; Region='SIN'; Rounds=3; OK=3; Latency=0 }
        [pscustomobject]@{ IP='104.16.1.5'; Region='SIN'; Rounds=3; OK=3; Warm=0; Latency=90 }
        [pscustomobject]@{ IP='127.0.0.1'; Region='SIN'; Rounds=3; OK=3; Warm=90 }
        [pscustomobject]@{ IP='104.16.1.6'; Region='XX'; Rounds=3; OK=3; Warm=90 }
        [pscustomobject]@{ IP='104.16.1.8'; Region='SIN'; Rounds=3; OK=3; Warm=401; Latency=90 }
        [pscustomobject]@{ IP='104.16.1.9'; Region='SIN'; Rounds=3; OK=3; Warm=400 }
    ))
    if ($clean.Count -ne 3 -or $clean[2].IP -ne '104.16.1.9' -or $clean[0].UpdatedUtc -ne $oldCensus[0].UpdatedUtc -or $clean[0].Region -ne 'NRT' -or
        $clean[1].Latency -ne 85 -or $clean[1].Region -ne 'SIN' -or $clean[1].UpdatedUtc -ne $now.ToString('o')) {
        throw '旧 probe 清理、有效探测更新或普查时间保护失败'
    }

    $rareIps = @(Get-RareColoExpansionIps -MapRows $freshCensus -RarePrefixLimit 4 -HostsPerPrefix 3)
    if ($rareIps.Count -ne 6 -or @($rareIps | Where-Object { !(Test-CloudflareIpv4 -Ip $_) }).Count -gt 0) {
        throw '稀有地区扩展数量或网段合法性异常'
    }
    $winners = @('104.16.2.1','104.16.2.9','127.0.0.1','104.16.3.8','104.16.3.8','104.16.3.9') |
        ForEach-Object { [pscustomobject]@{ IP=$_ } }
    $extra = @(Get-RareColoExpansionIps -MapRows $freshCensus -RarePrefixLimit 0 -ArchiveRows $winners)
    if ($extra.Count -ne 4 -or ($extra[0..1] -join ',') -ne '104.16.3.8,104.16.3.9' -or
        @($extra | Sort-Object -Unique).Count -ne 4 -or @($extra -notlike '104.16.3.*').Count) { throw '漏段扩展错误' }

    # 5. 自适应候选池（按地区真实下载成功率+热延迟加权并保留探索）
    $orderedPool = @(New-XhttpPool -Map ($oldCensus + $freshCensus[0]) -Count 3)
    if (($orderedPool.'IP 地址' -join ',') -ne '104.16.2.1,104.16.1.1,104.16.1.2') {
        throw '候选池未优先选择普查地址或同来源延迟排序错误'
    }
    $mapForPool = @(
        (1..6 | ForEach-Object { [pscustomobject]@{ IP = "104.16.$_.1"; Subnet = "104.16.$_"; Region = 'SIN'; Latency = 80 + $_ } })
        (1..6 | ForEach-Object { [pscustomobject]@{ IP = "162.159.$_.1"; Subnet = "162.159.$_"; Region = 'DEN'; Latency = 190 + $_ } })
        (1..6 | ForEach-Object { [pscustomobject]@{ IP = "172.64.$_.1"; Subnet = "172.64.$_"; Region = 'NRT'; Latency = 130 + $_ } })
    )
    $lastRep = @(
        [pscustomobject]@{ IP = '104.16.1.1'; Region = 'SIN'; Rounds = 9; Sustained = 6; Worst = 3; Attempts = 9; Downloads = 0; Warm = 900 }
        [pscustomobject]@{ IP = '162.159.1.1'; Region = 'DEN'; Rounds = 9; Sustained = 6; Worst = 3; Attempts = 9; Downloads = 9; Warm = 250 }
        [pscustomobject]@{ IP = '172.64.1.1'; Region = 'NRT'; Rounds = 9; Sustained = 6; Worst = 3; Attempts = 9; Downloads = 9; Warm = 240 }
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
            [pscustomobject]@{ Region = $region; Attempts = 3; Downloads = 3; OK = 3; Rounds = 3; Sustained = 5; Worst = 2.5
                Warm = if ($region -eq 'DEN') { 245 } else { 185 }
                Jitter = if ($region -eq 'SIN') { 300 } else { 25 } }
        }
    })
    $favored = @(New-XhttpPool -Map $mapForPool -HistoryRows @() -LastReport $stableReport -Count 12)
    if (@($favored | Where-Object Region -eq 'NRT').Count -lt 6 -or @($favored.Region | Sort-Object -Unique).Count -ne 3) {
        throw '稳定低延迟地区分配不合理'
    }

    $speedReport = foreach ($region in 'SIN','DEN','NRT') {
        [pscustomobject]@{ Region=$region; Attempts=1; Downloads=1; DownloadRounds=1; OK=3; Rounds=3; Warm=100; Jitter=10
            Speed=9; Sustained=if ($region -eq 'SIN') { 4.99 } else { 5 }
            Worst=if ($region -eq 'DEN') { 2.49 } else { 2.5 } }
    }
    $weighted = @(New-XhttpPool -Map $mapForPool -LastReport $speedReport -Count 12 -MinSpeed 5)
    foreach ($item in $weighted) {
        $expected = if ($item.Region -eq 'NRT') { 1.5733 } else { 0.3933 }
        if ($item.Weight -ne $expected) { throw '地区权重未按达标节点计数或给低速节点奖励' }
    }
    $legacy = [pscustomobject]@{ Region='SIN'; Attempts=3; Downloads=2; Rounds=3; Speed=6; Sustained=''; Worst='' }
    $weighted = @(New-XhttpPool -Map $mapForPool -LastReport @($legacy) -Count 3 -MinSpeed 6)
    if (($weighted | Where-Object Region -eq SIN).Weight -ne 0.6667) { throw '旧版速度回退或下载次数边界错误' }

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

    $roundHistory = Join-Path $dir 'round-history.csv'
    $roundRows = @'
IP,Region,Rounds,OK,DownloadRounds,Downloads,Warm,Cold,Jitter,Sustained,Worst
104.16.1.1,NRT,3,3,1,1,180,600,10,6,4
104.16.2.1,NRT,3,3,2,1,180,600,10,6,4
104.16.3.1,NRT,3,3,2,2,180,600,10,6,4
104.16.4.1,NRT,3,3,3,2,180,600,10,6,4
'@ | ConvertFrom-Csv
    $passed = @($roundRows | Where-Object { Test-XhttpDownloadQualified -Row $_ -MinSpeed 5 })
    if (($passed.IP -join ',') -ne '104.16.1.1,104.16.3.1,104.16.4.1') { throw '下载轮数达标判定错误' }
    $roundRows | Export-Csv $inputFile -NoTypeInformation
    & $rank -Report $inputFile -OutputPath $outputFile -History $roundHistory
    $scores = @(Import-Csv $roundHistory)
    if (($scores.IP -join ',') -ne ($passed.IP -join ',') -or [double]$scores[0].Success -ne 1 -or
        [double]$scores[1].Success -ne 1 -or $scores[0].Score -ne $scores[1].Score -or
        [double]$scores[2].Success -ne 0.8333) { throw '下载成功率或评分未按独立轮数计算' }
    $roundRows[3] | Select-Object * -ExcludeProperty DownloadRounds | Export-Csv $inputFile -NoTypeInformation
    $legacyHistory = Join-Path $dir 'legacy-history.csv'
    & $rank -Report $inputFile -OutputPath $outputFile -History $legacyHistory -MinCount 1
    if ((Import-Csv $legacyHistory).Score -ne $scores[2].Score) { throw '旧报告 2/3 下载评分不兼容' }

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

    $empty = Join-Path $dir 'shortlist.csv'
    $unused = Join-Path $dir 'unused.csv'
    & $rank -Report $inputFile -OutputPath $empty -MinCount 0 -MinSpeed 100 -History $unused -ArchivePath $unused
    if (@(Import-Csv $empty).Count -or (Test-Path $unused) -or
        @(New-XhttpRunoffPool -Challengers @() -Incumbents $oldList).Count -ne 30) { throw '零入围旧榜复核错误' }
    $failed = $false
    try { & $rank -Report $unused -OutputPath $empty -MinCount 0 } catch { $failed = $true }
    if (!$failed) { throw '零入围模式吞掉了报告读取异常' }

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
    if ($stable.Count -ne 4 -or $stable[0].'IP 地址' -ne $batch[1].IP) { throw '历史扣分或排序错误' }
    & $rank -Report $inputFile -OutputPath $outputFile -SampleDir $sampleDir -MinCount 1 -Light -History $inputFile
    if (@(Import-Csv $outputFile).Count -ne 4) { throw '轻量复核按历史强制淘汰' }

    $dualDir = Join-Path $dir 'dual'
    $dual = @($batch | Select-Object *, @{n='Attempts';e={3}}, @{n='TotalSpeed';e={5.5}})
    $dual[0].Sustained = 4
    $dual[1].Attempts = 0
    $dual[1].Downloads = 0
    $dual[1].Sustained = 0
    $dual[2].Jitter = 160
    Save-XhttpSample -Directory $dualDir -Rows $dual -At $now
    Save-XhttpSample -Directory $dualDir -Rows ($dual + $dual) -At $now
    $stats = Get-XhttpStability -Directory $dualDir
    if ($stats[$dual[3].IP].PassedRuns -ne 1 -or $stats[$dual[0].IP].Penalty -ne 4 -or
        $stats[$dual[1].IP].Penalty -ne 0 -or $stats[$dual[2].IP].Penalty -ne 4) { throw '异常合并或下载判定错误' }
    foreach ($hour in 1,2) { Save-XhttpSample -Directory $dualDir -Rows $dual -At $now.AddHours(-$hour) }
    if ((Get-XhttpStability -Directory $dualDir)[$dual[0].IP].Penalty -ne 8) { throw '重复异常未封顶' }

    $congestionDir = Join-Path $dir 'congestion'
    [void][IO.Directory]::CreateDirectory($congestionDir)
    $snapshot = @(1..21 | ForEach-Object {
        [pscustomobject]@{ IP="192.0.2.$_"; Warm=150; Failed=[int]($_ -ne 1) }
    })
    $snapshot[20].Failed = 0
    $snapshot[20].Warm = 'NaN'
    $stamps = @(0..2 | ForEach-Object { $now.AddHours(-$_).ToString('yyyyMMddHHmmssfffffff') })
    $snapshot | Export-Csv "$congestionDir/$($stamps[0]).csv" -NoTypeInformation
    $snapshot[1..10] | Export-Csv "$congestionDir/$($stamps[1]).csv" -NoTypeInformation
    [pscustomobject]@{ IP=" $($snapshot[1].IP) "; Warm=145; Failed=0 } |
        Export-Csv "$congestionDir/$($stamps[2]).csv" -NoTypeInformation
    $stats = Get-XhttpStability -Directory $congestionDir
    $kept = $stats[$snapshot[0].IP]
    $prior = $stats[$snapshot[1].IP]
    if ($stats.Count -ne 2 -or $kept.PassedRuns -ne 1 -or $kept.Median -ne 150 -or
        $prior.PassedRuns -ne 1 -or $prior.MissedRuns -ne 0 -or $prior.Penalty -ne 0 -or $prior.Median -ne 145) {
        throw '极端拥堵快照未保留通过记录，或为失败节点记入了历史'
    }

    $normalDir = Join-Path $dir 'normal'
    [void][IO.Directory]::CreateDirectory($normalDir)
    $blank = [pscustomobject]@{ IP=' '; Warm=0; Failed=1 }
    ($snapshot[0..19] + $blank) | Export-Csv "$normalDir/$($stamps[0]).csv" -NoTypeInformation
    foreach ($hour in 1,2) {
        $snapshot[1..9] | Export-Csv "$normalDir/$($stamps[$hour]).csv" -NoTypeInformation
    }
    $stats = Get-XhttpStability -Directory $normalDir
    if ($stats[$snapshot[10].IP].Penalty -ne 4 -or $stats[$snapshot[1].IP].MissedRuns -ne 3 -or
        $stats[$snapshot[1].IP].Penalty -ne 8) { throw '通过率恰好 5% 或不足 10 个样本时未正常计罚' }

    $mixedDir = Join-Path $dir 'mixed'
    $mixed = $dual[3].PSObject.Copy()
    $mixed.Warm = 350
    Save-XhttpSample -Directory $mixedDir -Rows @($mixed) -At $now -MaxWarmLatency 350
    Save-XhttpSample -Directory $mixedDir -Rows @($mixed) -At $now.AddHours(-1)
    $track = (Get-XhttpStability -Directory $mixedDir)[$mixed.IP]
    if ($track.PassedRuns -ne 1 -or $track.Median -ne 350 -or $track.Penalty -ne 4) { throw '跨模式重判历史' }
    $index = 0
    $invalid = foreach ($field in 'Warm','Cold','Jitter','Sustained','Worst','Rounds','Downloads') {
        $row = $dual[3].PSObject.Copy()
        $index++
        $row.IP = "104.16.7.$index"
        $row.$field = if ($field -in 'Rounds','Downloads') { 0 } else { [double]::NaN }
        $row
    }
    $invalidDir = Join-Path $dir 'invalid'
    Save-XhttpSample -Directory $invalidDir -Rows $invalid -At $now
    $invalidStats = Get-XhttpStability -Directory $invalidDir
    if ($invalidStats.Count -ne 7 -or @($invalidStats.Values | Where-Object Penalty -ne 4).Count) {
        throw '非有限数、零轮次或下载不足未记异常'
    }
    $merged = @(Merge-XhttpStabilitySamples -InitialRows $dual -RunoffRows @($mixed))
    if ($merged.Count -ne 4 -or ($merged | Where-Object IP -eq $mixed.IP).Warm -ne 350) { throw '复核未覆盖初筛' }
    $merged = @(Merge-XhttpStabilitySamples -InitialRows $dual -RunoffRows @($mixed) -RunoffAnomalous $true)
    if ($merged.Count -ne 3 -or $mixed.IP -in $merged.IP) { throw '异常复核回退到初筛样本' }
    if (@(Merge-XhttpStabilitySamples -InitialRows $dual -RunoffRows @() -InitialAnomalous $true).Count) { throw '异常初筛写入账本' }

    $failedRows = @([pscustomobject]@{ Rounds=3; OK=2 }) * 10
    $pass = [pscustomobject]@{ Rounds=3; OK=3; Warm=999 }
    if ((Test-XhttpBatchAnomaly -Rows $failedRows[0..8]) -or !(Test-XhttpBatchAnomaly -Rows $failedRows) -or
        (Test-XhttpBatchAnomaly -Rows ($failedRows[0..8] + $pass)) -or
        !(Test-XhttpBatchAnomaly -Rows ($failedRows + $pass))) { throw '整批异常样本量或全通比例边界错误' }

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

    $peakFile = Join-Path $dir 'peak.csv'
    $peakRows = @'
Region,Rounds,OK,Warm,Cold,Jitter,Downloads,Sustained,Worst
 aaa ,3,3,300,600,10,3,4,3
AAA,3,3,301,600,10,3,6,4
AAA,3,3,250,600,10,1,6,4
BBB,3,3,300,600,10,2,5,2.5
BBB,3,3,351,600,10,3,6,4
BBB,3,3,351,600,10,3,6,4
CCC,3,3,351,600,10,3,6,4
CCC,3,3,351,600,10,3,6,4
'@ | ConvertFrom-Csv
    $penalized = Get-XhttpPeakPenalizedRegions -Rows $peakRows
    if ($penalized.Count -ne 1 -or !$penalized['AAA']) { throw '高峰地区样本数或延迟、下载达标判定错误' }
    $tested = @(foreach ($region in 'DDD','EEE','FFF') {
        $attempted = @{ DDD=0; EEE=2; FFF=3 }[$region]
        foreach ($i in 1..5) {
            [pscustomobject]@{ Region=$region; Rounds=3; OK=3; Warm=200; Cold=600; Jitter=10
                Attempts=[int]($i -le $attempted); DownloadRounds=1; Downloads=0; Sustained=0; Worst=0 }
        }
    })
    $penalized = Get-XhttpPeakPenalizedRegions -Rows ($tested + $peakRows[3])
    if ($penalized.Count -ne 1 -or !$penalized['FFF']) { throw '高峰扣分错误计入未下载的节点' }
    $peakRows | Export-Csv $peakFile -NoTypeInformation
    $regions = 'AAA','BBB','CCC'
    $candidates = @(for ($i = 0; $i -lt $regions.Count; $i++) {
        $node = $quality[0].PSObject.Copy()
        $node.Region = $regions[$i]
        $node.IP = $snapshot[$i + 2].IP
        $node
    })
    $candidates | Export-Csv $inputFile -NoTypeInformation
    $rankArgs = @{ Report=$inputFile; OutputPath=$outputFile; MinSpeed=5; MaxWarmLatency=300 }
    & $rank @rankArgs
    $baseScore = [decimal](Import-Csv $outputFile)[0].'综合评分'
    & $rank @rankArgs -SampleDir $congestionDir
    if (@(Import-Csv $outputFile | Where-Object { [decimal]$_.'综合评分' -ne $baseScore }).Count) {
        throw '仅在极端拥堵时失败的节点被限制历史稳定分'
    }
    $summary = & $rank @rankArgs -PeakReport $peakFile 6>&1
    $scored = @(Import-Csv $outputFile)
    if (($summary -join ' ') -notmatch '高峰扣分=1个/15分' -or $scored.Count -ne 3 -or
        $scored[-1].'地区码' -ne 'AAA' -or $baseScore - [decimal]$scored[-1].'综合评分' -ne 15 -or
        [decimal]$scored[0].'综合评分' -ne $baseScore -or [decimal]$scored[1].'综合评分' -ne $baseScore) {
        throw '高峰扣分未仅对样本充足且无合格节点的地区扣 15 分，或汇总错误'
    }
    $peakHistory = Join-Path $dir 'peak-history.csv'
    & $rank @rankArgs -History $peakHistory
    & $rank @rankArgs -Light -History $peakHistory
    $lightHash = (Get-FileHash $outputFile).Hash
    & $rank @rankArgs -Light -History $peakHistory -PeakReport $peakFile
    if ((Get-FileHash $outputFile).Hash -ne $lightHash) { throw 'Light 错误应用高峰扣分' }
    $noneQualified = @($peakRows | Where-Object Region -ne 'BBB')
    $noneQualified | Export-Csv $peakFile -NoTypeInformation
    & $rank @rankArgs -PeakReport $peakFile
    if ((Get-XhttpPeakPenalizedRegions -Rows $noneQualified).Count -or
        @(Import-Csv $outputFile | Where-Object { [decimal]$_.'综合评分' -ne $baseScore }).Count) {
        throw '所有地区均无合格节点时仍然扣分'
    }

    $sandbox = Join-Path $dir 'pipeline'
    [void][IO.Directory]::CreateDirectory($sandbox)
    foreach ($scriptName in 'run-xhttp','rank-xhttp','xhttp-common','xhttp-stability') {
        Copy-Item -LiteralPath "$PSScriptRoot/$scriptName.ps1" -Destination $sandbox
    }
    @'
param([switch]$MeasureOnly,[switch]$Census,$CensusThreads,$IpListFile)
if (!$MeasureOnly -or !$Census -or $CensusThreads -ne 64) { throw '普查参数错误' }
$fixture.Census++
if ($IpListFile) {
    if ($fixture.Cleanup) {
        $failure = [InvalidOperationException]::new('模拟清理失败')
        $failure.Data['CfstCleanupFailed'] = $true
        throw $failure
    }
    return
}
1..12 | ForEach-Object {
    [pscustomobject]@{ 'IP 地址'="104.16.$_.1"; '地区码'=if ($_ -eq 1) { 'NRT' } else { 'SIN' }; '平均延迟'=100 }
}
'@ | Set-Content "$sandbox/update-cf-ip.ps1"
    @'
param($Pool,$Report,$MaxWarmLatency,$Bytes,$DownloadRounds,$DownloadWindowSeconds,$Finalists)
if ($MaxWarmLatency -ne 300 -or $DownloadWindowSeconds -ne 6) { throw '探测门槛或下载窗口错误' }
$initial = (Split-Path -Leaf $Pool) -eq 'pool.csv'
if ($initial) {
    if ($Bytes -ne 8000000 -or $DownloadRounds -ne 1 -or $Finalists -ne $fixture.Finalists) { throw '初筛参数错误' }
}
elseif ((Split-Path -Leaf $Pool) -eq 'runoff.csv') {
    if ($Bytes -ne 8000000 -or $DownloadRounds -ne 2 -or $Finalists -ne @(Import-Csv $Pool).Count) { throw '复核参数错误' }
}
elseif ($Bytes -ne 0 -or $DownloadRounds -ne 0) { throw 'Light 不应下载' }
if ($fixture.CheckBudget) {
    $reserved = if ($initial) { 24000000 } else { 72000000 }
    if ([long](Get-Content "$state/daily-bytes-*.txt") -ne $reserved) { throw '预算预留错误' }
}
$broken = if ($initial) { $fixture.InitialBad } else { $fixture.RunoffBad }
$attempts = if ($broken -or !$Bytes -or ($initial -and $fixture.NoDownloads)) { 0 } else { $DownloadRounds }
Import-Csv $Pool | ForEach-Object {
    [pscustomobject]@{
        IP=$_.'IP 地址'; Region=$_.'地区码'; Rounds=3; OK=if ($broken) { 0 } else { 3 }
        Warm=if ($initial) { $MaxWarmLatency } else { 200 }
        Cold=600; Jitter=20; Reused=if ($broken) { 0 } else { 3 }; Payload=$Bytes * $attempts
        Attempts=$attempts; Downloads=$attempts; DownloadRounds=$DownloadRounds
        Sustained=if ($fixture.Slow) { 3 } else { 6 }; Worst=3; TotalSpeed=3
    }
} | Export-Csv $Report -NoTypeInformation
'@ | Set-Content "$sandbox/measure-xhttp.ps1"
    function Start-Sleep { param($Seconds) if ($Seconds -ne 30) { throw '普查冷却时间错误' }; $fixture.Cooled++ }
    function Get-NetTCPSetting { @{ DynamicPortRangeStartPort=49152; DynamicPortRangeNumberOfPorts=16384 } }
    function Get-NetTCPConnection { @() }
    $fixture = @{ Census=0; Cooled=0; Finalists=20 }
    $state = Join-Path $sandbox 'state'
    $board = Join-Path $sandbox 'board.csv'
    $run = Join-Path $sandbox 'run-xhttp.ps1'
    $argsRun = @{ CsvPath=$board; StateDir=$state; MaxNodes=12; DailyBytes=0 }
    & $run @argsRun -Mode Refresh
    $mapFile = "$state/colo-map.csv"
    $refreshFile = "$state/last-download-Refresh.csv"
    $ledger = "$state/stability"
    $firstSample = @(Get-ChildItem $ledger)
    if ($fixture.Census -ne 2 -or $fixture.Cooled -ne 1 -or $firstSample.Count -ne 1 -or
        @(Import-Csv $firstSample[0].FullName | Where-Object Warm -ne 200).Count -or
        @(Import-Csv $refreshFile).Count -ne 12 -or @(Import-Csv $board).Count -ne 12) {
        throw 'Refresh 初始化、复核覆盖或记账错误'
    }
    & $run @argsRun -Mode Light -ForceCensus
    if ($fixture.Census -ne 2 -or @(Get-ChildItem $ledger).Count -ne 1) { throw 'Light 触发普查或写入账本' }
    $fixture.Finalists = 24
    & $run @argsRun -Mode Full
    if ($fixture.Census -ne 2 -or !(Test-Path "$state/last-download-Full.csv")) { throw '新鲜缓存或分模式下载记录错误' }

    if (@(Import-Csv "$state/pool.csv" | Where-Object { [double]$_.Weight -ne 0.5 }).Count) {
        throw 'Full 误读 Refresh 权重'
    }
    (Get-Item $refreshFile).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-37)
    $expired = Import-Csv $mapFile
    foreach ($item in $expired) { $item.UpdatedUtc = $now.AddHours(-47).ToString('o') }
    $expired | Export-Csv $mapFile -NoTypeInformation
    $priorIps = (Import-Csv $board).'IP 地址'
    $refreshHash = (Get-FileHash $refreshFile).Hash
    $fixture.Finalists = 20
    $fixture.NoDownloads = $true
    Copy-Item $board "$state/shortlist.csv" -Force
    & $run @argsRun -Mode Refresh
    if (@(Import-Csv "$state/pool.csv" | Where-Object { [double]$_.Weight -ne 0.5 }).Count) {
        throw '同模式下载记录超过 36 小时仍参与选池'
    }
    if ($fixture.Census -ne 2 -or (Get-FileHash $refreshFile).Hash -ne $refreshHash -or
        @(Import-Csv "$state/shortlist.csv").Count -or (Compare-Object $priorIps (Import-Csv $board).'IP 地址')) {
        throw 'Refresh 错误普查、零下载覆盖权重或零入围未复核旧榜'
    }
    $fixture.Finalists = 24
    $fixture.InitialBad = $true
    $beforeHashes = (Get-FileHash @($board,$mapFile,"$state/last-download-Full.csv")).Hash
    $beforeCount = @(Get-ChildItem $ledger).Count
    try { & $run @argsRun -Mode Full; throw '初筛异常未退出' }
    catch { if ($_.Exception.Message -notlike '初筛整批异常*') { throw } }
    $afterHashes = (Get-FileHash @($board,$mapFile,"$state/last-download-Full.csv")).Hash
    if ($fixture.Census -ne 4 -or $fixture.Cooled -ne 2 -or (Compare-Object $beforeHashes $afterHashes) -or
        @(Get-ChildItem $ledger).Count -ne $beforeCount) { throw 'Full 到期未普查或异常初筛污染缓存' }

    $fixture.InitialBad = $false
    $fixture.RunoffBad = $true
    $fixture.Finalists = 20
    $argsRun.MaxNodes = 24
    try { & $run @argsRun -Mode Refresh; throw '复核异常未退出' }
    catch { if ($_.Exception.Message -notlike '复核整批异常*') { throw } }
    $runoffIps = (Import-Csv "$state/runoff.csv").'IP 地址'
    $unverified = @(Import-Csv "$state/pool.csv" | Where-Object { $_.'IP 地址' -notin $runoffIps })
    $snapshots = @(Get-ChildItem $ledger | Sort-Object Name)
    if ((Get-FileHash $board).Hash -ne $beforeHashes[0] -or $snapshots.Count -ne ($beforeCount + 1) -or
        !$unverified.Count -or (Compare-Object $unverified.'IP 地址' (Import-Csv $snapshots[-1].FullName).IP)) {
        throw '异常复核覆盖旧榜或错误记账'
    }
    $fixture.Cleanup = $true
    try { & $run @argsRun -Mode Refresh -ForceCensus; throw '扩展进程清理失败未退出' }
    catch { if (!$_.Exception.Data['CfstCleanupFailed']) { throw } }

    $peakMap = @(foreach ($node in $quality[0..5]) {
        [pscustomobject]@{
            IP=$node.IP; Subnet=($node.IP -replace '\.\d+$',''); Latency=100
            Region=if ($node.Region -eq $quality[0].Region) { 'AAA' } else { 'BBB' }
            Source='census'; UpdatedUtc=$now.ToString('o')
        }
    })
    foreach ($case in @(
        @{ Mode='Full'; Hours=35; Penalty=15; KeepRefreshReport=$false }
        @{ Mode='Full'; Hours=37; Penalty=0; KeepRefreshReport=$false }
        @{ Mode='Refresh'; Hours=1; Penalty=0; KeepRefreshReport=$true }
    )) {
        $state = Join-Path $sandbox "$($case.Mode)-$($case.Hours)"
        [void][IO.Directory]::CreateDirectory($state)
        $board = "$state/board.csv"
        $refreshFile = "$state/last-download-Refresh.csv"
        $peakMap | Export-Csv "$state/colo-map.csv" -NoTypeInformation
        $peakRows | Export-Csv $refreshFile -NoTypeInformation
        (Get-Item $refreshFile).LastWriteTimeUtc = $now.AddHours(-$case.Hours)
        $fixture = @{ Finalists=if ($case.Mode -eq 'Refresh') { 20 } else { 24 }; NoDownloads=$case.KeepRefreshReport }
        $boards = @("$state/shortlist.csv", $board)
        if ($case.KeepRefreshReport) {
            $peakMap | Select-Object @{n='IP 地址';e={$_.IP}}, @{n='地区码';e={$_.Region}} |
                Export-Csv $board -NoTypeInformation
            $boards = @($board)
        }
        & $run -Mode $case.Mode -StateDir $state -CsvPath $board -MaxNodes 6 -DailyBytes 0
        foreach ($path in $boards) {
            $scored = @(Import-Csv $path)
            $sameMetricsBaseline = [decimal]($scored | Where-Object 地区码 -eq 'BBB' | Select-Object -First 1).'综合评分'
            $affected = @($scored | Where-Object 地区码 -eq 'AAA')
            if ($scored.Count -ne 6 -or $affected.Count -ne 3 -or
                @($affected | Where-Object { $sameMetricsBaseline - [decimal]$_.'综合评分' -ne $case.Penalty }).Count) {
                throw "$($case.Mode) 使用 $($case.Hours) 小时前的刷新报告时，$(Split-Path -Leaf $path) 高峰扣分错误"
            }
        }
    }
    function Get-Date {
        param([string]$Format)
        if ($Format) { return Microsoft.PowerShell.Utility\Get-Date -Format $Format }
        return [datetime]::Today.AddHours($fixture.Hour)
    }
    foreach ($case in @(
        @{ Hour=20; Params=@{}; Pass=$true }
        @{ Hour=20; Params=@{ MinSpeed=5 }; Pass=$false }
        @{ Hour=23; Params=@{}; Pass=$false }
    )) {
        $fixture = @{ Hour=$case.Hour; Slow=$true; Finalists=3; CheckBudget=$true }
        $state = Join-Path $sandbox "evening-$($case.Hour)-$($case.Pass)"
        [void][IO.Directory]::CreateDirectory($state)
        $peakMap[0..2] | Export-Csv "$state/colo-map.csv" -NoTypeInformation
        $overrides = $case.Params
        try {
            & $run -Mode Refresh -StateDir $state -CsvPath "$state/board.csv" -MaxNodes 3 -DailyBytes 72000000 @overrides
            if (!$case.Pass -or @(Import-Csv "$state/board.csv").Count -ne 3 -or
                @(Import-Csv -Path "$state/stability/*.csv" | Where-Object Failed -ne '0').Count) {
                throw '晚高峰刷新速度门槛或记账错误'
            }
        }
        catch { if ($case.Pass -or $_.Exception.Message -notlike '复核候选不足*') { throw } }
    }
    'PASS'
}
finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
