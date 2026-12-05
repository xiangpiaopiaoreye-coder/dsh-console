# Diagnose · 诊断面（the flag 第三步）
# 2026-11-14 07:1x  d5（dn）  w3 07:09 批
#
# 三动作
#   panel      六灯 + 模型状态合成一块面板，含「中文自检」一项
#   diag       诊断助手：把毛病喂给本地模型，输出硬上限 100 字
#   endpoint   端点守护：认「绑非回环」，命中即报警
#
# w3 07:09 的三条要求
#   ① 诊断助手输出必须限长 100 字（本地模型会啰嗦，诊断要一句方向不要论文）
#   ② 端点守护要能认出绑非回环（127.0.0.1/localhost/::1 之外 = 对外暴露 = 报警）
#   ③ 面板必须能看见「中文通不通」（今天靠人肉发现的坑，要让它自己会说）

param(
    [ValidateSet('panel','diag','endpoint')]
    [string]$Action = 'panel',
    [string]$Hint = '',
  [switch]$SelfTest
)
# ── -SelfTest：只判「我现在在这台机器上能不能用」，不执行任何动作 ──
if ($SelfTest) {
    $__me   = $MyInvocation.MyCommand.Name
    $__bad  = 0
    Write-Host ("[SelfTest] " + $__me) -ForegroundColor Cyan
    $__desk = [Environment]::GetFolderPath('Desktop')
    $__dsh  = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
    foreach ($__x in @(@('桌面', $__desk), @('DSH_HOME', $__dsh))) {
        $__ok = Test-Path -LiteralPath $__x[1]
        if (-not $__ok) { $__bad++ }
        Write-Host ("  " + $(if ($__ok) { '[有]' } else { '[缺]' }) + " " + $__x[0].PadRight(10) + " → " + $__x[1]) -ForegroundColor $(if ($__ok) { 'Green' } else { 'Red' })
    }
    $__miss = 0
    $__src  = Get-Content -LiteralPath $PSCommandPath -Raw -Encoding UTF8
    $__lits = @([regex]::Matches($__src, "'([A-Za-z]:\\[^'\r\n]{3,})'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    if ($__lits.Count -gt 0) {
        Write-Host ("  源码绝对路径字面量 " + $__lits.Count + " 个（缺的不一定致命，看是不是可选项）：") -ForegroundColor DarkGray
        foreach ($__l in $__lits) {
            $__ok = Test-Path -LiteralPath $__l
            if (-not $__ok) { $__miss++ }
            Write-Host ("    " + $(if ($__ok) { '[有]' } else { '[缺]' }) + " " + $__l) -ForegroundColor $(if ($__ok) { 'Green' } else { 'Yellow' })
        }
    }
    $__msg = if ($__bad -eq 0) { '依赖齐全' } else { ('' + $__bad + ' 项关键路径缺失') }
    if ($__miss -gt 0) { $__msg = $__msg + ('（另有 ' + $__miss + ' 项历史路径不在，属候选链备用位，不影响）') }
    Write-Host ("  结论：" + $__msg) -ForegroundColor $(if ($__bad -eq 0) { 'Green' } else { 'Yellow' })
    exit $(if ($__bad -eq 0) { 0 } else { 2 })
}

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$Ws    = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'; if (-not (Test-Path -LiteralPath $Ws)) { $Ws = $PSScriptRoot }
$Ctrl     = Join-Path $Ws '_control'
$CfgPath  = Join-Path $Ctrl 'ai.json'
$PidFile  = Join-Path $Ctrl 'llama.pid'
$DshHome  = Join-Path $env:USERPROFILE '.dsh'

function Head($t) {
    Write-Host ''
    Write-Host ('─' * 60) -ForegroundColor DarkCyan
    Write-Host "  $t" -ForegroundColor Cyan
    Write-Host ('─' * 60) -ForegroundColor DarkCyan
}
function Dot($ok, $txt) {
    $d = if ($ok -eq 'green') { '●' } elseif ($ok -eq 'yellow') { '◐' } else { '○' }
    $c = if ($ok -eq 'green') { 'Green' } elseif ($ok -eq 'yellow') { 'Yellow' } else { 'DarkGray' }
    Write-Host ("   {0} {1}" -f $d, $txt) -ForegroundColor $c
}

if (-not (Test-Path $CfgPath)) { Write-Host "找不到 $CfgPath" -ForegroundColor Red; return }
$cfg = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$ep  = $cfg.endpoint

# 2026-11-25 修：配置里的端点可能早就换了档位（8080 现在没在跑），不答话就自动认一个活着的本地模型
$__epOk = $false
try { $null = Invoke-WebRequest ($ep + $cfg.healthPath) -UseBasicParsing -TimeoutSec 2; $__epOk = $true } catch { if ($_.Exception.Response) { $__epOk = $true } }
if (-not $__epOk) {
    foreach ($__p in @(8081,8082,8083,8087,8088,8080)) {
        try { $null = Invoke-WebRequest "http://127.0.0.1:$__p/health" -UseBasicParsing -TimeoutSec 2; $ep = "http://127.0.0.1:$__p"; break } catch { }
    }
}
$sysP = if ($cfg.systemPrompt) { $cfg.systemPrompt } else { '' }

# ─────────────────── 公共探针 ───────────────────
function Get-DshPort {
    # 2026-11-14 07:1x 修：不能只抓第一条，会抓到 llama 的 8080
    # 判据：DSH 端口是「同时有 127.0.0.1:端口 且 PID 属于 DeepSeek Harness」
    try {
        $pids = @(Get-Process 'DeepSeek Harness' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
        $webPort = 0
        if ($pids.Count -eq 0) { return 0 }
        $rows = netstat -ano | Select-String 'LISTENING' | Select-String '127\.0\.0\.1:'
        foreach ($r in $rows) {
            # 2026-11-14 07:1x 修：Select-String 取到的行首带空格，split 后 index 1 是空串
            # 必须先 Trim 再 split，并滤掉空项
            $cols = @(($r.ToString().Trim()) -split '\s+' | Where-Object { $_ -ne '' })
            if ($cols.Count -lt 4) { continue }
            $local = $cols[1]
            $procId = 0
            if (-not [int]::TryParse($cols[-1], [ref]$procId)) { continue }
            if ($pids -contains $procId) {
                $m = [regex]::Match($local, '127\.0\.0\.1:(\d+)')
                if (-not $m.Success) { continue }
                $pt = [int]$m.Groups[1].Value
                # Web 端口判据：/api 有响应（401/200 都算活）。9230 是内部口，/api 会失败
                $isWeb = $false
                try {
                    $null = Invoke-WebRequest "http://127.0.0.1:$pt/api/dsh-prompt-custom/preview" -UseBasicParsing -TimeoutSec 2
                    $isWeb = $true
                } catch {
                    if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -in 401,403) { $isWeb = $true }
                }
                if ($isWeb) { $webPort = $pt }
            }
        }
    } catch { }
    if ($webPort -gt 0) { return $webPort }
    return 0
}
function Get-Llama {
    $p = $null
    if (Test-Path $PidFile) {
        $v = (Get-Content $PidFile -Raw).Trim(); $id = 0
        if ([int]::TryParse($v, [ref]$id)) { $p = Get-Process -Id $id -ErrorAction SilentlyContinue }
    }
    if (-not $p) { $p = Get-Process llama-server -ErrorAction SilentlyContinue | Select-Object -First 1 }
    return $p
}
function Get-Health {
    try { $h = Invoke-WebRequest ($ep + $cfg.healthPath) -UseBasicParsing -TimeoutSec 3; return [int]$h.StatusCode }
    catch { if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }; return 0 }
}
# 中文自检（w3 07:09 第③条：这一步以前靠人肉）
function Test-Chinese {
    try {
        $body = @{ model='qwen'; messages=@(@{role='user';content='一加一等于几？只回一个数字。'}); stream=$false; max_tokens=10; temperature=0.1 } | ConvertTo-Json -Depth 6
        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $r = Invoke-RestMethod ($ep + $cfg.chatPath) -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 60
        $ans = ($r.choices[0].message.content).Trim()
        $ok = ($ans -match '2|二')
        return [pscustomobject]@{ ok=$ok; ans=$ans; tokens=$r.usage.total_tokens }
    } catch {
        return [pscustomobject]@{ ok=$false; ans='(请求失败)'; tokens=0 }
    }
}

# ─────────────────── panel ───────────────────
function Do-Panel {
    Head '诊断面板 · 六灯 + 模型状态'

    # 1 进程
    $procs = @()
    try { $procs = Get-Process 'DeepSeek Harness' -ErrorAction SilentlyContinue } catch { }
    Dot $(if ($procs.Count -ge 1) { 'green' } else { 'gray' }) ("DSH 进程    {0} 个" -f $procs.Count)

    # 2 端口
    $dp = Get-DshPort
    Dot $(if ($dp -gt 0) { 'green' } else { 'gray' }) ("DSH 端口    {0}" -f $(if($dp -gt 0){"127.0.0.1:$dp"}else{'未探测到'}))

    # 3 注入 + R1
    $inj = 0; $hit = $null
    if ($dp -gt 0) {
        try {
            $pv = Invoke-RestMethod "http://127.0.0.1:$dp/api/dsh-prompt-custom/preview" -TimeoutSec 6
            $inj = $pv.injected
            $hit = [bool]($pv.effective -match 'must begin with')
        } catch { }
    }
    Dot $(if ($inj -ge 5) { 'green' } elseif ($inj -gt 0) { 'yellow' } else { 'gray' }) ("注入段数    {0}" -f $(if($inj -gt 0){$inj}else{'未取到'}))
    Dot $(if ($hit -eq $false) { 'green' } elseif ($hit -eq $true) { 'yellow' } else { 'gray' }) ("R1 前缀句   {0}" -f $(if($hit -eq $true){'命中（要处理）'}elseif($hit -eq $false){'干净'}else{'未验'}))

    # 4 配置指纹
    $pf = Join-Path $DshHome 'prompt-custom.json'
    if (Test-Path $pf) {
        $h = (Get-FileHash $pf -Algorithm SHA256).Hash
        Dot 'green' ("配置指纹    {0}…  {1} B" -f $h.Substring(0,12), (Get-Item $pf).Length)
    } else { Dot 'gray' '配置指纹    活动配置不存在' }

    # 5 llama 服务
    $lp = Get-Llama
    $hc = Get-Health
    $ltxt = if ($lp) { "PID {0} / {1} MB" -f $lp.Id, [math]::Round($lp.WorkingSet/1MB,0) } else { '未运行' }
    Dot $(if ($hc -eq 200) { 'green' } elseif ($hc -eq 503) { 'yellow' } else { 'gray' }) ("本地模型    {0}  health={1}" -f $ltxt, $hc)

    # 6 中文自检（w3 第③条）
    if ($hc -eq 200) {
        $zh = Test-Chinese
        Dot $(if ($zh.ok) { 'green' } else { 'yellow' }) ("中文自检    {0}  「{1}」{2} tokens" -f $(if($zh.ok){'通'}else{'异常'}), $zh.ans, $zh.tokens)
    } else {
        Dot 'gray' '中文自检    跳过（模型没起）'
    }

    # 尾：一句结论
    Write-Host ''
    $bad = @()
    if ($procs.Count -lt 1) { $bad += 'DSH 没跑' }
    if ($dp -le 0) { $bad += '端口没探到' }
    if ($hit -eq $true) { $bad += 'R1 命中' }
    if ($hc -ne 200) { $bad += '本地模型没就绪' }
    if ($bad.Count -eq 0) { Write-Host '  结论：全绿。' -ForegroundColor Green }
    else { Write-Host ("  结论：{0} 项要处理 —— {1}" -f $bad.Count, ($bad -join ' / ')) -ForegroundColor Yellow }
}

# ─────────────────── diag（输出限 100 字）───────────────────
function Do-Diag {
    Head '诊断助手 · 本地模型出主意（输出限 100 字）'
    $hc = Get-Health
    if ($hc -ne 200) { Write-Host ("  [停] 本地模型没就绪（health={0}）。先 M → 1 起它。" -f $hc) -ForegroundColor Yellow; return }

    # 收集现状
    $dp = Get-DshPort
    $procs = @(); try { $procs = Get-Process 'DeepSeek Harness' -ErrorAction SilentlyContinue } catch { }
    $inj = 0; $hit = $null
    if ($dp -gt 0) {
        try { $pv = Invoke-RestMethod "http://127.0.0.1:$dp/api/dsh-prompt-custom/preview" -TimeoutSec 6; $inj = $pv.injected; $hit = [bool]($pv.effective -match 'must begin with') } catch { }
    }
    $pf = Join-Path $DshHome 'prompt-custom.json'
    $cfgSize = if (Test-Path $pf) { (Get-Item $pf).Length } else { 0 }

    $facts = @"
DSH 进程：$($procs.Count) 个
DSH 端口：$(if($dp -gt 0){"127.0.0.1:$dp"}else{'未探到'})
注入段数：$inj
R1 前缀句：$(if($hit -eq $true){'命中'}elseif($hit -eq $false){'干净'}else{'未验'})
配置字节：$cfgSize
本地模型 health：$hc
"@
    $q = if ([string]::IsNullOrWhiteSpace($Hint)) { "下面是这台机器的现状。请用不超过 100 个字，说出最该先处理的一件事，以及点哪一步。" } else { "现状如下。已知问题：$Hint。请用不超过 100 个字说最该先做什么。" }
    $q = $q + "`n`n" + $facts

    $body = @{
        model    = 'qwen'
        messages = @(
            @{ role='system'; content = $sysP + ' 你只回答中文，不超过 100 字，只给一句方向，不解释原理。' },
            @{ role='user';   content = $q }
        )
        stream = $false; max_tokens = 180; temperature = 0.3
    } | ConvertTo-Json -Depth 6
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-RestMethod ($ep + $cfg.chatPath) -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 90
        $sw.Stop()
        $ans = ($r.choices[0].message.content).Trim()
        # 硬上限 100 字（w3 第①条）
        if ($ans.Length -gt 100) { $ans = $ans.Substring(0,100) + '…' }
        Write-Host ''
        Write-Host '  ── 现状 ──' -ForegroundColor DarkGray
        $facts -split "`n" | Where-Object {$_} | ForEach-Object { Write-Host ('    ' + $_) -ForegroundColor DarkGray }
        Write-Host ''
        Write-Host ('  ── 建议（{0:N1}s / {1} 字）──' -f $sw.Elapsed.TotalSeconds, $ans.Length) -ForegroundColor DarkCyan
        Write-Host ('    ' + $ans)
    } catch { Write-Host ('  诊断失败：{0}' -f $_.Exception.Message) -ForegroundColor Red }
}

# ─────────────────── endpoint（绑非回环报警）───────────────────
function Do-Endpoint {
    Head '端点守护 · 查出所有「绑非回环」的监听'
    $all = @()
    try { $all = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue } catch { }
    if ($all.Count -eq 0) {
        # 退化方案：netstat
        $all = netstat -ano | Select-String 'LISTENING' | ForEach-Object {
            $f = ($_.ToString().Trim() -split '\s+')
            [pscustomobject]@{ LocalAddress = ($f[1] -split ':')[0]; LocalPort = [int](($f[1] -split ':')[-1]); OwningProcess = [int]$f[-1] }
        }
    }
    # 只管自己人：DSH / llama / 以及 pid 能查到进程名的非系统进程
    $sysPid = @()
    try { $sysPid = (Get-Process | Where-Object { $_.ProcessName -match '^(System|Idle|svchost|services|spoolsv|wininit|lsass|smss|winlogon|csrss|dwm|explorer)$' } | ForEach-Object { $_.Id }) } catch { }
    # 2026-11-14 07:2x 修：$wild 必须在过滤之后才算，否则系统服务刷满屏
    $wild = @($all | Where-Object { ($_.LocalAddress -eq '0.0.0.0' -or $_.LocalAddress -eq '::') -and ($sysPid -notcontains $_.OwningProcess) })
    $bad = $all | Where-Object {
        $_.LocalAddress -and
        ($_.LocalAddress -notmatch '^(127\.0\.0\.1|localhost|::1|0\.0\.0\.0|::)$') -and
        ($sysPid -notcontains $_.OwningProcess)
    }

    Write-Host ("  监听总数：{0}" -f $all.Count)
    Write-Host ''
    if ($wild.Count -gt 0) {
        Write-Host ("  ⚠ 绑 0.0.0.0（对本机所有网卡开放）：{0} 条" -f $wild.Count) -ForegroundColor Yellow
        foreach ($w in ($wild | Select-Object -First 12)) {
            $pn = try { (Get-Process -Id $w.OwningProcess -ErrorAction SilentlyContinue).ProcessName } catch { '?' }
            Write-Host ("      {0}:{1}   PID {2}  {3}" -f $w.LocalAddress, $w.LocalPort, $w.OwningProcess, $pn) -ForegroundColor DarkYellow
        }
    }
    if ($bad.Count -gt 0) {
        Write-Host ("  ⚠ 绑具体外网/内网地址（对外可见）：{0} 条" -f $bad.Count) -ForegroundColor Yellow
        foreach ($b in ($bad | Select-Object -First 12)) {
            $pn = try { (Get-Process -Id $b.OwningProcess -ErrorAction SilentlyContinue).ProcessName } catch { '?' }
            Write-Host ("      {0}:{1}   PID {2}  {3}" -f $b.LocalAddress, $b.LocalPort, $b.OwningProcess, $pn) -ForegroundColor DarkYellow
        }
    }
    # 本机 LLM 端点单独点出来
    $llamaBad = $all | Where-Object { $_.LocalPort -eq $cfg.LlamaPort -or $_.LocalPort -eq 8080 }
    Write-Host ''
    if ($llamaBad) {
        $loopOnly = -not ($llamaBad | Where-Object { $_.LocalAddress -notmatch '^(127\.0\.0\.1|::1)$' })
        Dot $(if ($loopOnly) { 'green' } else { 'yellow' }) ("本地模型端点    8080  {0}" -f $(if($loopOnly){'只绑回环，安全'}else{'绑了非回环，要改'}))
    } else {
        Dot 'gray' '本地模型端点    8080 未监听'
    }
    Write-Host ''
    if ($wild.Count -eq 0 -and $bad.Count -eq 0) { Write-Host '  结论：没有对外暴露的监听。' -ForegroundColor Green }
    else { Write-Host '  结论：上面标 ⚠ 的要么加防火墙，要么改成绑回环。' -ForegroundColor Yellow }
}

switch ($Action) {
    'panel'    { Do-Panel }
    'diag'     { Do-Diag }
    'endpoint' { Do-Endpoint }
}
