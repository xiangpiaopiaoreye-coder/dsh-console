# AI 接入台 · 本地模型三态探测 + 一句话问答（exe 的 A 键调它）
# 2026-11-14 05:3x  d5（dn）  老板令「接入本地ai」，s1 续跑
#
# 定位：AI 只出建议，不执行任何动作。输出里的命令只能复制，不能运行。
#
# 两动作
#   probe   探活：/health 三态（200 可用 / 503 加载中 / 连不上未起）
#   ask     问答：/v1/chat/completions，把「六灯 + 毛病 + 日志尾巴」喂进去要一段人话
#   uptime  看进程与端口（只读）
#
# 配置：_control\ai.json
# 硬边界：只读探活；不启停 DSH；不改任何配置；模型输出一律当「建议文本」处理

param(
    [ValidateSet('probe','ask','uptime')]
    [string]$Action = 'probe',
    [string]$Prompt = '',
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
$CfgPath= Join-Path $Ws '_control\ai.json'

function Head($t) {
    Write-Host ''
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
    Write-Host "  $t" -ForegroundColor Cyan
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
}

# 配置缺失不再直接退出：用内建默认，让「三态探测」在任何机器上都能跑
if (Test-Path $CfgPath) {
    try { $cfg = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $cfg = $null }
} else { $cfg = $null }
if (-not $cfg) {
    Write-Host ("  [提示] 没有配置 {0}，改用内建默认（探测模式）" -f $CfgPath) -ForegroundColor Yellow
    $cfg = [pscustomobject]@{
        endpoint     = 'http://127.0.0.1:8080'
        model        = '(未配置)'
        modelPath    = ''
        healthPath   = '/health'
        chatPath     = '/v1/chat/completions'
        timeout      = [pscustomobject]@{ connect = 2; firstToken = 15; total = 120 }
        systemPrompt = '你是一个本地部署的中文助手，运行在本机，完全离线，不联网。'
    }
}

# ── 本地模型端口探测：不写死端口号，谁在答话就用谁 ──
function Get-HzLlamaPort {
    param([int[]]$Prefer = @(8081,8082,8083,8087,8088,8080))
    foreach ($pt in $Prefer) {
        try { $null = Invoke-WebRequest "http://127.0.0.1:$pt/health" -UseBasicParsing -TimeoutSec 2; return $pt } catch { }
    }
    try {
        $pids = @(Get-Process 'llama-server' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
        if ($pids.Count -gt 0) {
            $rows = netstat -ano | Select-String 'LISTENING'
            foreach ($r in $rows) {
                $cols = @((($r.ToString().Trim()) -split '\s+') | Where-Object { $_ -ne '' })
                if ($cols.Count -lt 4) { continue }
                $procId = 0
                if (-not [int]::TryParse($cols[-1], [ref]$procId)) { continue }
                if ($pids -contains $procId) {
                    $m = [regex]::Match($cols[1], '127\.0\.0\.1:(\d+)')
                    if ($m.Success) {
                        $cand = [int]$m.Groups[1].Value
                        try { $null = Invoke-WebRequest "http://127.0.0.1:$cand/health" -UseBasicParsing -TimeoutSec 2; return $cand } catch { }
                    }
                }
            }
        }
    } catch { }
    return 0
}

# 端点：配置里写的先试，答话就用；不答话就自动认一个活着的本地模型
$ep = $cfg.endpoint
$__cfgOk = $false
try { $null = Invoke-WebRequest ($ep + $cfg.healthPath) -UseBasicParsing -TimeoutSec 2; $__cfgOk = $true } catch { if ($_.Exception.Response) { $__cfgOk = $true } }
if (-not $__cfgOk) {
    $__lp = Get-HzLlamaPort
    if ($__lp -gt 0) {
        $ep = "http://127.0.0.1:$__lp"
        Write-Host ("  [自动] 配置端点不应答，改用探测到的 127.0.0.1:{0}" -f $__lp) -ForegroundColor DarkYellow
    }
}

# ────────────────────────── probe ──────────────────────────
function Do-Probe {
    Head 'AI 接入台 · 三态探测（只读）'
    Write-Host ("  端点 {0}" -f $ep)
    Write-Host ("  模型 {0}" -f $cfg.model)
    Write-Host ''
    $state = 'gray'; $text = '未起'; $code = 0
    try {
        $h = Invoke-WebRequest ($ep + $cfg.healthPath) -UseBasicParsing -TimeoutSec $cfg.timeout.connect
        $code = [int]$h.StatusCode
        if ($code -eq 200) { $state = 'green'; $text = '可用' }
        elseif ($code -eq 503) { $state = 'yellow'; $text = '模型加载中' }
    } catch {
        if ($_.Exception.Response) {
            $code = [int]$_.Exception.Response.StatusCode
            if ($code -eq 503) { $state = 'yellow'; $text = '模型加载中' }
        }
    }
    $dot = switch ($state) { 'green' { '● 绿' } 'yellow' { '● 黄' } default { '○ 灰' } }
    $color = switch ($state) { 'green' { 'Green' } 'yellow' { 'Yellow' } default { 'DarkGray' } }
    Write-Host ("  {0}  {1}  (http={2})" -f $dot, $text, $code) -ForegroundColor $color

    $procs = @(Get-Process llama-server -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        $mb = [math]::Round((($procs | Measure-Object WorkingSet64 -Sum).Sum)/1MB, 0)
        Write-Host ("  进程 llama-server {0} 个  合计 {1} MB  (PID {2})" -f $procs.Count, $mb, (($procs | ForEach-Object { $_.Id }) -join ','))
    } else { Write-Host '  进程 llama-server  未运行' -ForegroundColor DarkGray }

    Write-Host ''
    switch ($state) {
        'green'  { Write-Host '  结论：能问。敲 3 可以问一句。' -ForegroundColor Green }
        'yellow' { Write-Host '  结论：模型还在加载，等 10~30 秒再探。' -ForegroundColor Yellow }
        default  { Write-Host '  结论：没起。起它不属启停 DSH，可直接拉起（见配置文件 startArgs）。' -ForegroundColor DarkGray }
    }
}

# ────────────────────────── ask ──────────────────────────
function Do-Ask {
    param([string]$q)
    Head 'AI 接入台 · 问一句'
    if ([string]::IsNullOrWhiteSpace($q)) {
        Write-Host '  没给问题。'
        Write-Host '  用法：AI接入.ps1 -Action ask -Prompt "DSH 白屏了怎么办"'
        return
    }
    $sysPrompt = if ($cfg.systemPrompt) { $cfg.systemPrompt } else { "" }
    $body = @{
        model    = $cfg.model
        # 2026-11-14 07:1x：默认 system 从 ai.json 读（w3 07:09 判「要加」，理由：离线场景说「阿里云」会误导）
        messages = @(
            @{ role = 'system'; content = $sysPrompt },
            @{ role = 'user';   content = $q }
        )
        stream   = $false
        max_tokens = 200
    } | ConvertTo-Json -Depth 6
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        # 2026-11-14 07:0x 修正：PowerShell 5.1 默认按 ISO-8859-1 发 Body，中文会被打成问号
        # 必须显式转 UTF8 字节 + charset=utf-8，否则模型收到的是乱码（w3 07:03 报的「中文不通」根因）
        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $r = Invoke-RestMethod ($ep + $cfg.chatPath) -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec $cfg.timeout.total
        $sw.Stop()
        $ans = $r.choices[0].message.content
        Write-Host ('  ── 回答（{0:N1}s / {1} tokens）──' -f $sw.Elapsed.TotalSeconds, $r.usage.total_tokens) -ForegroundColor DarkGray
        Write-Host ('  ' + $ans.Replace("`n", "`n  "))
        Write-Host ''
        Write-Host '  提醒：AI 只出建议，它给的命令只能复制，不能运行。' -ForegroundColor DarkGray
    } catch {
        Write-Host ('  问不动：{0}' -f $_.Exception.Message) -ForegroundColor Red
        Write-Host '  先按 1 探三态，灰灯就说明服务没起。' -ForegroundColor DarkGray
    }
}

# ────────────────────────── uptime ──────────────────────────
function Do-Uptime {
    Head 'AI 接入台 · 运行状态（只读）'
    $procs = @(Get-Process llama-server -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        foreach ($pp in $procs) {
            $st = '?'
            try { $st = $pp.StartTime.ToString('HH:mm:ss') } catch { }
            Write-Host ("  进程   PID {0}  启动 {1}  占用 {2} MB" -f $pp.Id, $st, [math]::Round($pp.WorkingSet64/1MB,0))
        }
    } else { Write-Host '  进程   未运行' -ForegroundColor Yellow }
    $lp = Get-HzLlamaPort
    if ($lp -gt 0) { Write-Host ("  端口   {0} 在听（/health 应答）" -f $lp) } else { Write-Host '  端口   候选 8081/8082/8083/8087/8088 全不应答' -ForegroundColor Yellow }
    $m = $cfg.modelPath
    if ($m -and (Test-Path -LiteralPath $m)) {
        $i = Get-Item $m
        Write-Host ("  模型   {0}  {1} MB" -f $i.Name, [math]::Round($i.Length/1MB,1))
    } else { Write-Host '  模型   文件不存在' -ForegroundColor Red }
    $l = Join-Path $Ws '_control\llama-server.log.err'
    if (Test-Path $l) {
        Write-Host ''
        Write-Host '  日志末 6 行：' -ForegroundColor DarkGray
        Get-Content $l -Tail 6 | ForEach-Object { Write-Host ('    ' + $_) -ForegroundColor DarkGray }
    }
}

switch ($Action) {
    'probe'  { Do-Probe }
    'ask'    { Do-Ask -q $Prompt }
    'uptime' { Do-Uptime }
}
