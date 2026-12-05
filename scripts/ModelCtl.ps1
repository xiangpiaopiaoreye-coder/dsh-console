# ModelCtl · 本地模型控制台（管理面）
# 2026-11-14 06:5x  d5（dn）  the flag 第一步
#
# 四动作
#   scan     模型台账：扫全盘 *.gguf，分三类（LLM 可用 / SD 绘图 / 未识别）
#   start    起 llama-server：查 PID → 验 gguf magic → 算配额 → 起 → 轮询 /health
#   stop     停 llama-server（独立进程，不属 R9）
#   status   运行状态：PID / 端口 / 内存 / /health 三态
#
# 三条纪律（w3 06:46 定）
#   ① 台账按实测建，不许照记忆写
#   ② 配额守卫不许省 —— 硬起的结果是整机卡死，不是报错
#   ③ 对不上就报警，不自动修

param(
    [ValidateSet('scan','start','stop','status','ask')]
    [string]$Action = 'status',
    [string]$Model = '',
    [int]$Port = 0,
    [int]$Ctx = 4096,
[int]$Threads = 4,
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
$Ctrl    = Join-Path $Ws '_control'
$ModelDir= Join-Path $Ctrl 'models'
$Llama   = Join-Path $Ctrl 'llama\llama-server.exe'
$PidFile = Join-Path $Ctrl 'llama.pid'
$Ledger  = Join-Path $Ctrl 'models.json'
$LogOut  = Join-Path $Ctrl 'llama-server.log'
$LogErr  = Join-Path $Ctrl 'llama-server.log.err'
$DshHome = Join-Path $env:USERPROFILE '.dsh'

# ── 本地模型端口探测（2026-11-25 加）：不写死端口号，谁在答话就用谁 ──
# 先试常见档位（/health 真发一次请求），再扫 llama-server 进程的监听端口兜底。
# 返回 0 = 一个活的都没有。
function Get-HzLlamaPort {
    param([int[]]$Prefer = @(8081,8082,8083,8087,8088,8080))
    foreach ($p in $Prefer) {
        try { $null = Invoke-WebRequest "http://127.0.0.1:$p/health" -UseBasicParsing -TimeoutSec 2; return $p } catch { }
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
                        $pt = [int]$m.Groups[1].Value
                        try { $null = Invoke-WebRequest "http://127.0.0.1:$pt/health" -UseBasicParsing -TimeoutSec 2; return $pt } catch { }
                    }
                }
            }
        }
    } catch { }
    return 0
}

function Head($t) {
    Write-Host ''
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
    Write-Host "  $t" -ForegroundColor Cyan
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
}

# ─────────────── gguf 判定：读文件头（magic + 版本 + 张量数）───────────────
function Test-Gguf {
    param([string]$Path)
    try {
        $fs = [IO.File]::OpenRead($Path)
        $buf = New-Object byte[] 24
        [void]$fs.Read($buf, 0, 24)
        $fs.Close()
        $magic = [Text.Encoding]::ASCII.GetString($buf, 0, 4)
        $ver   = [BitConverter]::ToUInt32($buf, 4)
        $nTen  = [BitConverter]::ToUInt64($buf, 8)
        $nKv   = [BitConverter]::ToUInt64($buf, 16)
        return [pscustomobject]@{
            ok = ($magic -eq 'GGUF')
            magic = $magic
            version = $ver
            tensors = $nTen
            kvs = $nKv
            reason = if ($magic -ne 'GGUF') { "magic 不是 GGUF" } else { "OK" }
        }
    } catch {
        return [pscustomobject]@{ ok=$false; magic='?'; version=0; tensors=0; kvs=0; reason=$_.Exception.Message }
    }
}

# ─────────────── scan：台账 ───────────────
function Do-Scan {
    Head '模型台账 · 扫全盘（不信记忆，只信文件）'
    $roots = @("$env:USERPROFILE")
    $files = @()
    foreach ($r in $roots) {
        $files += Get-ChildItem $r -Recurse -Filter '*.gguf' -File -Force -ErrorAction SilentlyContinue
    }
    if ($files.Count -eq 0) { Write-Host '  一个 gguf 都没找到' -ForegroundColor Yellow; return }

    $rows = @()
    foreach ($f in ($files | Sort-Object Length -Descending)) {
        $g = Test-Gguf $f.FullName
        # 判类：LLM 还是 SD 绘图（按路径与文件名特征 + magic）
        $path = $f.FullName
        $kind = '未识别'
        if ($path -match 'sdcpp|stable-diffusion') { $kind = 'SD 绘图' }
        elseif ($f.Name -match 'qwen|llama|gemma|phi|mistral|deepseek|chat|instruct') { $kind = 'LLM 可用' }

        $rows += [pscustomobject]@{
            name    = $f.Name
            mb      = [math]::Round($f.Length/1MB, 1)
            kind    = $kind
            magic   = $g.magic
            version = $g.version
            tensors = $g.tensors
            usable  = ($g.ok -and $kind -eq 'LLM 可用')
            path    = $path
            mtime   = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        }
    }

    foreach ($k in 'LLM 可用','SD 绘图','未识别') {
        $sub = $rows | Where-Object { $_.kind -eq $k }
        if ($sub.Count -eq 0) { continue }
        Write-Host ("  【{0}】{1} 个" -f $k, $sub.Count) -ForegroundColor $(if($k -eq 'LLM 可用'){'Green'}else{'DarkGray'})
        foreach ($r in $sub) {
            Write-Host ("    {0,-42} {1,8} MB  v{2} {3} 张量{4}" -f $r.name, $r.mb, $r.version, $r.magic, $r.tensors)
            if ($k -eq 'LLM 可用') { Write-Host ("      {0}" -f $r.path) -ForegroundColor DarkGray }
        }
    }

    $obj = [pscustomobject]@{
        generatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        totalGB     = [math]::Round(($rows | Measure-Object mb -Sum).Sum / 1024, 2)
        count       = $rows.Count
        models      = $rows
    }
    $obj | ConvertTo-Json -Depth 6 | Out-File -FilePath $Ledger -Encoding UTF8
    Write-Host ''
    Write-Host ("  合计 {0} 个 / {1} GB" -f $obj.count, $obj.totalGB)
    Write-Host ("  台账 → {0}" -f $Ledger) -ForegroundColor Green
}

# ─────────────── start：配额守卫 + 验 magic + 起 ───────────────
function Do-Start {
    Head '起 llama-server · 三步守卫'

    # 0 已在跑？
    if (Test-Path $PidFile) {
        $old = Get-Content $PidFile -Raw
        $oldPid = 0
        if ([int]::TryParse($old.Trim(), [ref]$oldPid)) {
            if (Get-Process -Id $oldPid -ErrorAction SilentlyContinue) {
                Write-Host ("  已在跑：PID {0}（PID 文件 {1}）" -f $oldPid, $PidFile) -ForegroundColor Yellow
                Write-Host '  要重启先 stop。'
                return
            }
        }
        Write-Host '  PID 文件存在但进程已死（上次被带走），继续起。' -ForegroundColor DarkGray
    }

    # 1 选模型
    $m = $Model
    if ([string]::IsNullOrWhiteSpace($m)) {
        $cand = Get-ChildItem $ModelDir -Filter '*.gguf' -File -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1
        if (-not $cand) { Write-Host "  模型目录里没有 gguf：$ModelDir" -ForegroundColor Red; return }
        $m = $cand.FullName
    }
    if (-not (Test-Path $m)) { Write-Host "  模型不存在：$m" -ForegroundColor Red; return }

    # 2 验 gguf
    $g = Test-Gguf $m
    Write-Host ("  模型  : {0}" -f (Split-Path $m -Leaf))
    Write-Host ("  magic : {0}  version={1}  张量={2}  → {3}" -f $g.magic, $g.version, $g.tensors, $g.reason) `
        -ForegroundColor $(if($g.ok){'Green'}else{'Red'})
    if (-not $g.ok) {
        Write-Host '  [停] 模型文件不完整或不是 gguf。若是下载断了，用 curl -C - 续传后再试。' -ForegroundColor Red
        return
    }

    # 3 配额守卫（不许省）
    $os = Get-CimInstance Win32_OperatingSystem
    $freeGB = [math]::Round($os.FreePhysicalMemory/1MB, 2)
    $sizeGB = [math]::Round((Get-Item $m).Length/1GB, 2)
    $needGB = [math]::Round($sizeGB * 1.6, 2)   # 模型 + KV cache + 运行时开销
    Write-Host ("  内存  : 可用 {0} GB / 总 {1} GB" -f $freeGB, [math]::Round($os.TotalVisibleMemorySize/1MB,1))
    Write-Host ("  预估  : 模型 {0} GB，需 ~{1} GB（含 KV cache 与开销）" -f $sizeGB, $needGB)
    if ($freeGB -lt $needGB) {
        Write-Host ("  [停] 配额不足：需 {0} GB，现只有 {1} GB。硬起会整机卡死，不是报错。" -f $needGB, $freeGB) -ForegroundColor Red
        Write-Host '       先关掉一些进程（或换更小的量化）再来。' -ForegroundColor DarkGray
        return
    }
    Write-Host '  配额  : 通过' -ForegroundColor Green

    # 4 端口占用
    $busy = netstat -ano | Select-String ":$Port " | Select-String 'LISTENING'
    if ($busy) {
        Write-Host ("  [停] 端口 {0} 已被占用：{1}" -f $Port, ($busy[0].ToString().Trim())) -ForegroundColor Red
        return
    }

    # 5 起
    if (-not (Test-Path $Llama)) { Write-Host "  找不到 llama-server.exe：$Llama" -ForegroundColor Red; return }
    $args = @('-m', $m, '-c', "$Ctx", '--host', '127.0.0.1', '--port', "$Port", '--threads', "$Threads", '--no-webui')
    Write-Host ("  起    : {0} {1}" -f (Split-Path $Llama -Leaf), ($args -join ' ')) -ForegroundColor DarkGray

    # 脱离父进程拉起（2026-11-14 06:5x 改，w3 批）
    # 为什么：Start-Process 默认挂在当前进程树/作业对象上，父进程一结束它就跟着死。
    # 今晚实测过一次：health 已 200，杀掉父 job，llama 跟着没了。
    # 做法：WMI Win32_Process.Create 让 Windows 自己 fork —— 父进程退出不影响它。
    $p = $null
    $t0 = Get-Date
    try {
        $cmdline = '"{0}" {1}' -f $Llama, ($args -join ' ')
        $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine      = $cmdline
            CurrentDirectory = $Ctrl
        }
        if ($r.ReturnValue -ne 0) {
            Write-Host ("  [警告] WMI 启动返回 {0}，改走 Start-Process" -f $r.ReturnValue) -ForegroundColor Yellow
            throw "wmi-failed"
        }
        Write-Host ("  WMI  : 已 fork，PID {0}（父进程退出不影响它）" -f $r.ProcessId) -ForegroundColor DarkGray
        Start-Sleep -Milliseconds 900
        $p = Get-Process -Id $r.ProcessId -ErrorAction SilentlyContinue
        if (-not $p) { $p = Get-Process llama-server -ErrorAction SilentlyContinue | Where-Object { $_.StartTime -ge $t0.AddSeconds(-5) } | Select-Object -First 1 }
    } catch {
        Write-Host '  [提示] 退回 Start-Process（可能被父进程带走）' -ForegroundColor Yellow
        $p = Start-Process -FilePath $Llama -ArgumentList $args -RedirectStandardOutput $LogOut -RedirectStandardError $LogErr -WindowStyle Hidden -PassThru
    }
    if (-not $p) { Write-Host '  [失败] 进程没起来' -ForegroundColor Red; return }
    $p.Id | Set-Content $PidFile -Encoding ASCII
    Write-Host ("  PID   : {0} → 写入 {1}" -f $p.Id, $PidFile)

    # 6 轮询 /health
    Write-Host '  等 /health ...' -NoNewline
    for ($i = 1; $i -le 20; $i++) {
        Start-Sleep -Milliseconds 1500
        Write-Host '.' -NoNewline
        try {
            $h = Invoke-WebRequest "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 3
            if ($h.StatusCode -eq 200) {
                Write-Host ''
                Write-Host ("  [OK] 第 {0} 轮 200 {1}" -f $i, $h.Content) -ForegroundColor Green
                return
            }
        } catch { }
        if (-not (Get-Process -Id $p.Id -ErrorAction SilentlyContinue)) {
            Write-Host ''
            Write-Host '  [失败] 进程已退出。日志尾：' -ForegroundColor Red
            if (Test-Path $LogErr) { Get-Content $LogErr -Tail 8 | ForEach-Object { Write-Host ('    ' + $_) -ForegroundColor DarkGray } }
            Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
            return
        }
    }
    Write-Host ''
    Write-Host '  [警告] 30 秒内没拿到 200。进程还在，可能仍在加载。敲 status 看。' -ForegroundColor Yellow
}

# ─────────────── stop ───────────────
function Do-Stop {
    Head '停 llama-server（独立进程，不属 R9）'
    $stopped = $false
    if (Test-Path $PidFile) {
        $v = (Get-Content $PidFile -Raw).Trim()
        $id = 0
        if ([int]::TryParse($v, [ref]$id)) {
            $p = Get-Process -Id $id -ErrorAction SilentlyContinue
            if ($p) { Stop-Process -Id $id -Force; Write-Host ("  已停 PID {0}" -f $id) -ForegroundColor Green; $stopped = $true }
        }
        Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
    }
    if (-not $stopped) {
        $ps = Get-Process llama-server -ErrorAction SilentlyContinue
        if ($ps) { $ps | Stop-Process -Force; Write-Host ("  按名字停了 {0} 个" -f $ps.Count) -ForegroundColor Green }
        else { Write-Host '  本来就没在跑。' -ForegroundColor DarkGray }
    }
}

# ─────────────── status ───────────────
function Do-Status {
    Head 'llama-server 运行状态'
    $p = $null
    if (Test-Path $PidFile) {
        $v = (Get-Content $PidFile -Raw).Trim()
        $id = 0
        if ([int]::TryParse($v, [ref]$id)) { $p = Get-Process -Id $id -ErrorAction SilentlyContinue }
    }
    if (-not $p) { $p = Get-Process llama-server -ErrorAction SilentlyContinue | Select-Object -First 1 }

    if ($p) {
        Write-Host ("  进程   PID {0}  启动 {1:HH:mm:ss}  占用 {2} MB" -f $p.Id, $p.StartTime, [math]::Round($p.WorkingSet/1MB,0)) -ForegroundColor Green
    } else {
        Write-Host '  进程   未运行' -ForegroundColor Yellow
    }
    $c = netstat -ano | Select-String ":$Port " | Select-String 'LISTENING'
    Write-Host ("  端口   {0} {1}" -f $Port, $(if($c){'在听'}else{'未听'}))

    $state = 'gray'; $txt = '未起'; $code = 0
    try {
        $h = Invoke-WebRequest "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 3
        $code = [int]$h.StatusCode
        if ($code -eq 200) { $state = 'green'; $txt = '可用' }
        elseif ($code -eq 503) { $state = 'yellow'; $txt = '加载中' }
    } catch {
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode; if ($code -eq 503) { $state='yellow'; $txt='加载中' } }
    }
    $dot = switch ($state) { 'green' {'● 绿'} 'yellow' {'● 黄'} default {'○ 灰'} }
    $col = switch ($state) { 'green' {'Green'} 'yellow' {'Yellow'} default {'DarkGray'} }
    Write-Host ("  health {0}  {1}  (http={2})" -f $dot, $txt, $code) -ForegroundColor $col

    $os = Get-CimInstance Win32_OperatingSystem
    Write-Host ("  内存   可用 {0} GB / 总 {1} GB" -f [math]::Round($os.FreePhysicalMemory/1MB,2), [math]::Round($os.TotalVisibleMemorySize/1MB,1))
    if (Test-Path $Ledger) {
        $lg = Get-Content $Ledger -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Host ("  台账   {0} 个模型 / {1} GB（{2} 生成）" -f $lg.count, $lg.totalGB, $lg.generatedAt) -ForegroundColor DarkGray
    }
}


# ─────────── ask：问一句（UTF8 字节，中文不会被打成问号）───────────
function Do-Ask {
    param([string]$q)
    Head '问一句（本地模型）'
    if ([string]::IsNullOrWhiteSpace($q)) { Write-Host '  用法: ModelCtl.ps1 -Action ask -Prompt "你的问题"'; return }
    $st = Do-StatusQuiet
    if ($st -ne 'green') { Write-Host ("  [停] 服务没就绪（health={0}）。先 start。" -f $st) -ForegroundColor Yellow; return }
    $sysP = '你是一个本地部署的中文助手，运行在本机，完全离线，不联网。别人问你是谁、在哪运行时，只答：我是本地部署的助手，运行在这台电脑上。不要提任何公司名。'
    $body = @{ model='qwen'; messages=@(@{role='system';content=$sysP},@{role='user';content=$q}); stream=$false; max_tokens=200; temperature=0.7 } | ConvertTo-Json -Depth 6
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    try {
        $sw=[Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-RestMethod "http://127.0.0.1:$Port/v1/chat/completions" -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 120
        $sw.Stop()
        Write-Host ('  ── 回答（{0:N1}s / {1} tokens）──' -f $sw.Elapsed.TotalSeconds, $r.usage.total_tokens) -ForegroundColor DarkGray
        Write-Host ('  ' + $r.choices[0].message.content.Trim().Replace("`n","`n  "))
    } catch { Write-Host ('  问不动：{0}' -f $_.Exception.Message) -ForegroundColor Red }
}

function Do-StatusQuiet {
    try {
        $h = Invoke-WebRequest "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 3
        if ([int]$h.StatusCode -eq 200) { return 'green' }
        return 'yellow'
    } catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 503) { return 'yellow' }
        return 'gray'
    }
}
# 端口没指定（0）→ 自动认一个活着的本地模型；一个都没有就按 8080 起新的
if ($Port -le 0) { $Port = Get-HzLlamaPort; if ($Port -le 0) { $Port = 8080 } }

switch ($Action) {
    'scan'   { Do-Scan }
    'start'  { Do-Start }
    'stop'   { Do-Stop }
    'status' { Do-Status }
    'ask'    { Do-Ask -q $Prompt }
}
