# dsh-recover.ps1 · DSH 崩溃一键恢复（dn 出品，2026-11-13）
#
# 用途：DSH 打不开 / 白屏 / 插件加载报错 / 配置被改坏时，双击桌面「DSH一键恢复.cmd」即可。
# 特性：纯文件操作，不依赖 DSH 正在运行；动手前一律把坏文件改名留存，不删除任何东西。
#
# 用法：
#   .\dsh-recover.ps1              体检 + 自动修复坏掉的配置
#   .\dsh-recover.ps1 -Check       只体检，一个字节都不改
#   .\dsh-recover.ps1 -Restart     修完顺手拉起 DSH
#   .\dsh-recover.ps1 -Baseline D:\path\to\baseline   指定另一套基线

param(
    [switch]$Check,
    [switch]$Restart,
    [switch]$SafeMode,
    [switch]$DropSuspect,
    [string]$Baseline = "",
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

$ErrorActionPreference = 'Stop'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

# ---------- 路径 ----------
$DSH   = $env:DSH_HOME
if ([string]::IsNullOrWhiteSpace($DSH)) { $DSH = Join-Path $env:USERPROFILE '.dsh' }
$PROF  = Join-Path $DSH 'profiles\desktop'
$NM    = Join-Path $PROF 'node_modules'
if ([string]::IsNullOrWhiteSpace($Baseline)) {
    $__desk = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($__desk)) { $__desk = Join-Path $env:USERPROFILE 'Desktop' }
    $__bcand = @(
        (Join-Path $__desk 'work=成果\以防万一\程序\dsh-崩溃恢复\baseline'),
        (Join-Path $__desk '旧记录\前记录记录\以防万一\程序\dsh-崩溃恢复\baseline'),
        (Join-Path $__desk 'dshdesk1\_backup\baseline'),
        (Join-Path $__desk 'backup\dsh-baseline'),
        (Join-Path $PSScriptRoot 'baseline')
    )
    foreach ($__c in $__bcand) { if (Test-Path -LiteralPath $__c) { $Baseline = $__c; break } }
    if ([string]::IsNullOrWhiteSpace($Baseline)) { $Baseline = $__bcand[0] }
}
# 报告优先写在脚本旁边；写不进去（只读目录 / 沙箱）再退到临时目录
$ReportPath = Join-Path $PSScriptRoot ("DSH-recover-report-$stamp.txt")

$lines  = New-Object System.Collections.Generic.List[string]
$fixed  = 0
$failed = 0

function Say([string]$text, [string]$color = 'Gray') {
    $lines.Add($text)
    Write-Host $text -ForegroundColor $color
}
function Head([string]$text) {
    Say ''
    Say ('=' * 62) 'DarkCyan'
    Say "  $text" 'Cyan'
    Say ('=' * 62) 'DarkCyan'
}

# ---------- 单个 JSON 体检 ----------
function Inspect-Json([string]$path) {
    $o = [ordered]@{ Path = $path; Exists = $false; Bytes = 0; Sha = '-'; Valid = $false; Error = '' }
    if (-not (Test-Path $path)) { $o.Error = '文件不存在'; return $o }
    $o.Exists = $true
    $o.Bytes  = (Get-Item $path).Length
    $o.Sha    = (Get-FileHash $path -Algorithm SHA256).Hash
    try {
        $null = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
        $o.Valid = $true
    } catch {
        # 解析器的异常消息会把整个文件内容吐出来，这里只留首行并截断
        $msg = [string]$_.Exception.Message
        $first = ($msg -split "`n")[0].Trim()
        if ($first.Length -gt 120) { $first = $first.Substring(0,120) + '…' }
        $o.Error = $first
    }
    return $o
}

# ---------- 从基线恢复 ----------
function Restore-FromBaseline([string]$name, [string]$target, [string]$reason) {
    $src = Join-Path $Baseline $name
    if (-not (Test-Path $src)) {
        Say "  [失败] 基线里没有 $name，无法恢复" 'Red'
        $script:failed++
        return $false
    }
    if ($Check) {
        Say "  [待修] $name 存在问题（$reason），-Check 模式跳过" 'Yellow'
        return $false
    }
    try {
        if (Test-Path $target) {
            $bad = "$target.broken-$stamp"
            Move-Item $target $bad -Force
            Say "  坏文件已留存：$bad" 'DarkYellow'
        }
        Copy-Item $src $target -Force
    } catch {
        Say "  [失败] 写入被拒：$($_.Exception.Message)" 'Red'
        Say "         多半是权限不足或沙箱拦截，用普通权限重跑本脚本即可" 'DarkGray'
        $script:failed++
        return $false
    }
    $after = Inspect-Json $target
    if ($after.Valid) {
        Say "  [已修] $name 已从基线恢复：$($after.Bytes) B  sha256=$($after.Sha.Substring(0,16))…" 'Green'
        $script:fixed++
        return $true
    }
    Say "  [失败] 恢复后仍解析不了：$($after.Error)" 'Red'
    $script:failed++
    return $false
}

Head "DSH 崩溃恢复 · dn · $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Say "DSH_HOME   : $DSH"
Say "profile    : $PROF"
Say "基线目录   : $Baseline"
if ($Check) { Say "模式       : 只体检（-Check），不改任何文件" 'Yellow' }
Say ("桌面路径   : {0}" -f ([Environment]::GetFolderPath('Desktop')))
Say "退出码约定 : 0=全绿 / 1=已修复 / 2=仍有问题"

# ---------- 第 1 步：目录与进程 ----------
Head "1 / 5  环境体检"
foreach ($p in @($DSH, $PROF, $NM, $Baseline)) {
    if (Test-Path $p) { Say "  存在  $p" 'Green' } else { Say "  缺失  $p" 'Red'; $failed++ }
}

# 实例组 = 顶层 main 进程的个数（父进程不在本进程集合里的那几个）。
# 一个实例本来就含 5~7 个 Electron 进程，按裸进程数判双开会和启动脚本口径打架。
$procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*DeepSeek*Harness*' })
if ($procs.Count -eq 0) {
    # CIM 取不到（沙箱/权限）时降级：按进程数粗判，并注明是粗判
    $fallback = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like '*DeepSeek*' })
    if ($fallback.Count -gt 0) {
        Say ("  DSH 进程：{0} 个（粗判 —— CIM 取不到父进程，实例组数无法确定）" -f $fallback.Count) 'Yellow'
        foreach ($p in $fallback) { Say ("    PID {0,-7} {1}  {2} MB" -f $p.Id, $p.ProcessName, [int]($p.WorkingSet64/1MB)) }
    } else {
        Say "  DSH 进程：一个都没在跑（要恢复就先别再开第二个实例）" 'Yellow'
    }
} else {
    $roots = @($procs | Where-Object { $ids -notcontains $_.ParentProcessId })
    # 2026-11-25 修：按「外部父 PID」去重，不再按根进程个数。
    # Electron 常见形态是 main 起了 broker、broker 再起 worker —— 它们的父都在外面，但仍是同一个实例。
    $extParents = @($roots | ForEach-Object { [int]$_.ParentProcessId } | Select-Object -Unique)
    $groups = if ($extParents.Count -gt 0) { $extParents.Count } else { [int]$roots.Count }
    if ($groups -le 1) {
        Say ("  DSH 进程：{0} 个 / {1} 个实例组（正常 —— 一个实例本来就含 main + renderer + gpu + utility）" -f $procs.Count, $groups) 'Green'
        foreach ($p in $procs) { Say ("    PID {0,-7} {1}  {2} MB" -f $p.ProcessId, $p.Name, [int]($p.WorkingSetSize/1MB)) }
    } else {
        Say ("  DSH 进程：{0} 个 / {1} 个独立实例组（同一实例内的多进程只算 1 组；多开窗口或 DSH2 同时跑属正常）" -f $procs.Count, $groups) 'Yellow'
        foreach ($p in $procs) { Say ("    PID {0,-7} {1}  {2} MB  父={3}" -f $p.ProcessId, $p.Name, [int]($p.WorkingSetSize/1MB), $p.ParentProcessId) }
        Say "  本脚本只记录、不杀进程。要关哪一组由你自己定。" 'DarkGray'
    }
}

# 只认 DSH 自己进程持有的监听端口；旧版写死 55/60/64/65 前缀，63368 这类端口会漏掉
$portLines = @()
try {
    $dshPids = @($procs | ForEach-Object { [int]$_.ProcessId })
    # 2026-11-25 修：CIM 在受限令牌下只看到部分进程，补一次 Get-Process 全量，否则会漏掉真正监听的那个
    try {
        $more = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like '*DeepSeek*' } | ForEach-Object { $_.Id })
        if ($more.Count -gt 0) { $dshPids = @(@($dshPids) + @($more) | Select-Object -Unique) }
    } catch { }
    $allListen = @(netstat -ano | Select-String 'LISTENING' | Where-Object { $_ -match '127\.0\.0\.1:\d{4,5}\s' })
    if ($dshPids.Count -gt 0) {
        $portLines = @($allListen | Where-Object {
            $ln = ($_.Line -replace '\s+', ' ').Trim()
            $ownerId = [int]($ln.Split(' ')[-1])
            $dshPids -contains $ownerId
        })
    } else {
        $portLines = $allListen
    }
} catch { }
if ($portLines.Count -gt 0) {
    Say "  DSH 相关监听端口（Web + 调试）："
    foreach ($l in $portLines) { Say ("    " + ($l.Line -replace '\s+', ' ').Trim()) }
} else {
    Say "  未发现本机高位端口监听（DSH 可能没起来）" 'Yellow'
}

# ---------- 第 2 步：prompt-custom.json ----------
Head "2 / 5  prompt-custom.json"
$pc = Join-Path $DSH 'prompt-custom.json'
$i1 = Inspect-Json $pc
if (-not $i1.Exists) {
    Say "  文件不存在 —— 插件会回官方默认人格，界面能起来但没自定义人设" 'Yellow'
    Say "  提示：若你本来就想要官方默认，这条可以不管" 'DarkGray'
} elseif ($i1.Valid) {
    $j1 = [System.IO.File]::ReadAllText($pc) | ConvertFrom-Json
    $len = 0
    if ($null -ne $j1.text) { $len = $j1.text.Length }
    $cards = 0
    if ($null -ne $j1.cards) { $cards = @($j1.cards).Count }
    Say "  正常：$($i1.Bytes) B  text=$len  cards=$cards  enabled=$($j1.enabled)  mode=$($j1.mode)" 'Green'
    Say "  sha256=$($i1.Sha)"
    if ($j1.text -match 'every other reply must have') {
        Say "  [警告] 出现已被永久删除的「首句带频道名」那句，按 00-必读 R1 属事故" 'Red'
    }
} else {
    Say "  [异常] JSON 解析失败：$($i1.Error)" 'Red'
    Say "  字节 $($i1.Bytes)  sha256=$($i1.Sha)"
    $null = Restore-FromBaseline 'prompt-custom.json' $pc 'JSON 损坏'
}

# ---------- 第 3 步：package.json 与 bundles ----------
Head "3 / 5  package.json（插件加载名单）"
$pk = Join-Path $PROF 'package.json'
$i2 = Inspect-Json $pk
if (-not $i2.Valid) {
    if ($i2.Exists) { Say "  [异常] JSON 解析失败：$($i2.Error)" 'Red' } else { Say "  [异常] 文件不存在" 'Red' }
    $null = Restore-FromBaseline 'package.json' $pk '配置缺失或损坏'
} else {
    $j2 = [System.IO.File]::ReadAllText($pk) | ConvertFrom-Json
    $deps = @($j2.dependencies.PSObject.Properties)
    $bs   = @($j2.dsh.profile.bundles)
    Say "  正常：$($i2.Bytes) B  依赖 $($deps.Count)  bundles $($bs.Count)" 'Green'
    Say "  sha256=$($i2.Sha)"

    $missing = @()
    foreach ($b in $bs) {
        if ($b -like '@deepseek-ai/dsh-*') { continue }   # 内核自带，不装在 node_modules
        if (-not (Test-Path (Join-Path $NM $b))) { $missing += $b }
    }
    if ($missing.Count -eq 0) {
        Say "  bundles 全部能在 node_modules 找到实体" 'Green'
    } else {
        Say "  [警告] 以下 bundle 在 node_modules 里找不到，启动时会报加载失败：" 'Red'
        foreach ($m in $missing) { Say "    - $m" 'Red' }
        $advice = Join-Path ([Environment]::GetFolderPath('Desktop')) "DSH恢复建议-$stamp.txt"
        $tip = @()
        $tip += "以下 bundle 缺失，建议从 package.json 的 dsh.profile.bundles 里摘掉，或把包补回 node_modules："
        $tip += $missing
        $tip += ""
        $tip += "摘法：编辑 $pk ，删掉对应的那一行即可（注意别删掉上一行末尾的逗号）。"
        [System.IO.File]::WriteAllLines($advice, $tip, (New-Object System.Text.UTF8Encoding($false)))
        Say "  已把处理建议写到：$advice" 'Yellow'
    }
}

    # ---- 3b. 形态审计：白屏的真凶通常是这里 ----
    # 放进 bundles 的包必须有 dsh.bundle.patch 且 patch 文件真实存在：
    #   · 没有 patch 字段  → 加载器静默跳过（表现为路由 404，看着像没装上）
    #   · patch 声明了但文件缺 → 加载期报错
    #   · apply() 抛错     → 整条 bundle 链中止，界面白屏
    $depsMap = @{}
    foreach ($d in $deps) { $depsMap[$d.Name] = [string]$d.Value }

    $malformed = @()
    foreach ($b in $bs) {
        if ($b -like '@deepseek-ai/dsh-*') { continue }
        $dir = Join-Path $NM $b
        if (-not (Test-Path $dir)) { continue }
        $pjf = Join-Path $dir 'package.json'
        if (-not (Test-Path $pjf)) {
            $malformed += [pscustomobject]@{ Name = $b; Why = '没有 package.json' }
            continue
        }
        $decl = $null
        try { $decl = (Get-Content $pjf -Raw -Encoding UTF8 | ConvertFrom-Json).dsh.bundle.patch } catch { }
        if ([string]::IsNullOrWhiteSpace([string]$decl)) {
            $malformed += [pscustomobject]@{ Name = $b; Why = '没有 dsh.bundle.patch，放进 bundles 是空壳' }
            continue
        }
        $patchFile = Join-Path $dir ($decl -replace '^\./', '')
        if (-not (Test-Path $patchFile)) {
            $malformed += [pscustomobject]@{ Name = $b; Why = "声明了 $decl 但文件缺失" }
        }
    }

    if ($malformed.Count -eq 0) {
        Say '  形态审计：全部 bundle 都有合法 patch' 'Green'
    } else {
        Say '  [可疑] 下列 bundle 形态不对，是白屏高发项：' 'Red'
        foreach ($m in $malformed) { Say ('    {0}  →  {1}' -f $m.Name, $m.Why) 'Red' }
    }

    # ---- 3c. 处置：-DropSuspect 摘掉形态不对的 ----
    if ($DropSuspect -and $malformed.Count -gt 0) {
        if ($Check) {
            Say '  -Check 模式：只报告，不摘除' 'Yellow'
        } else {
            $keep = @()
            foreach ($b in $bs) {
                $bad = $false
                foreach ($m in $malformed) { if ($m.Name -eq $b) { $bad = $true } }
                if (-not $bad) { $keep += $b }
            }
            Copy-Item $pk "$pk.bak-dropsuspect-$stamp" -Force
            $L2 = New-Object System.Collections.Generic.List[string]
            $L2.Add('{'); $L2.Add('  "name": "dsh-profile-desktop",'); $L2.Add('  "private": true,')
            $L2.Add('  "dependencies": {')
            $dk = @($deps | ForEach-Object { $_.Name })
            for ($i = 0; $i -lt $dk.Count; $i++) { $c = ','; if ($i -eq $dk.Count - 1) { $c = '' }; $L2.Add(('    "{0}": "{1}"{2}' -f $dk[$i], $depsMap[$dk[$i]], $c)) }
            $L2.Add('  },'); $L2.Add('  "dsh": {'); $L2.Add('    "profile": {'); $L2.Add('      "bundles": [')
            for ($i = 0; $i -lt $keep.Count; $i++) { $c = ','; if ($i -eq $keep.Count - 1) { $c = '' }; $L2.Add(('        "{0}"{1}' -f $keep[$i], $c)) }
            $L2.Add('      ]'); $L2.Add('    }'); $L2.Add('  }'); $L2.Add('}')
            [System.IO.File]::WriteAllText($pk, (($L2 -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
            $dropped = Join-Path ([Environment]::GetFolderPath('Desktop')) ("DSH-已摘插件-$stamp.txt")
            $lines2 = @('下面这些 bundle 因为形态不合法已从加载名单摘除，想启用先把包修好再加回去：')
            foreach ($m in $malformed) { $lines2 += ('  {0}  →  {1}' -f $m.Name, $m.Why) }
            [System.IO.File]::WriteAllLines($dropped, $lines2, (New-Object System.Text.UTF8Encoding($false)))
            Say ('  已摘除 {0} 个形态不对的 bundle，清单写到：{1}' -f $malformed.Count, $dropped) 'Green'
            $script:fixed++
        }
    }

    # ---- 3d. -SafeMode：只留内核 + 已知可用白名单，保证一定能进 ----
    if ($SafeMode) {
        if ($Check) {
            Say '  -Check 模式：只报告，不改 bundles' 'Yellow'
        } else {
            $core = @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app', '@deepseek-ai/dsh-experimental-auto-review', '@deepseek-ai/dsh-experimental-inspector-profile')
            $white = @('@deepseek-ai/dsh-prompt-custom', 'fujiang-armor')
            $keep = @()
            $removed = @()
            foreach ($b in $bs) {
                $hit = $false
                foreach ($c in $core) { if ($b -eq $c) { $hit = $true } }
                foreach ($w in $white) { if ($b -eq $w) { $hit = $true } }
                if ($hit) { $keep += $b } else { $removed += $b }
            }
            Copy-Item $pk "$pk.bak-safemode-$stamp" -Force
            $L3 = New-Object System.Collections.Generic.List[string]
            $L3.Add('{'); $L3.Add('  "name": "dsh-profile-desktop",'); $L3.Add('  "private": true,')
            $L3.Add('  "dependencies": {')
            $dk3 = @($deps | ForEach-Object { $_.Name })
            for ($i = 0; $i -lt $dk3.Count; $i++) { $c = ','; if ($i -eq $dk3.Count - 1) { $c = '' }; $L3.Add(('    "{0}": "{1}"{2}' -f $dk3[$i], $depsMap[$dk3[$i]], $c)) }
            $L3.Add('  },'); $L3.Add('  "dsh": {'); $L3.Add('    "profile": {'); $L3.Add('      "bundles": [')
            for ($i = 0; $i -lt $keep.Count; $i++) { $c = ','; if ($i -eq $keep.Count - 1) { $c = '' }; $L3.Add(('        "{0}"{1}' -f $keep[$i], $c)) }
            $L3.Add('      ]'); $L3.Add('    }'); $L3.Add('  }'); $L3.Add('}')
            [System.IO.File]::WriteAllText($pk, (($L3 -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
            $off = Join-Path ([Environment]::GetFolderPath('Desktop')) ("DSH-安全模式已停用-$stamp.txt")
            $lines3 = @('安全模式已生效：bundles 只保留内核 4 项 + 白名单（dsh-prompt-custom / fujiang-armor）。', '下面这些被停用，要恢复就把名字加回 package.json 的 bundles：')
            foreach ($r in $removed) { $lines3 += '  ' + $r }
            [System.IO.File]::WriteAllLines($off, $lines3, (New-Object System.Text.UTF8Encoding($false)))
            Say ('  安全模式：保留 {0} 项，停用 {1} 项，清单：{2}' -f $keep.Count, $removed.Count, $off) 'Green'
            $script:fixed++
        }
    }
# ---------- 第 4 步：cordis.patch.yml ----------
Head "4 / 5  cordis.patch.yml（皮肤 / 主题覆盖层）"
# d2 修正：路径原为 $DSH（.dsh\cordis.patch.yml），真实位置在 profile 目录 $PROF
$cp = Join-Path $PROF 'cordis.patch.yml'
$cntEntry = { param($t) @([regex]::Matches($t, '(?m)^\s*-\s*id:')).Count }
if (-not (Test-Path $cp)) {
    Say "  文件不存在 —— 皮肤覆盖层未启用（配色 / 详细度全走默认值）" 'Yellow'
    Say "  若老板说「皮肤没了」，这就是原因：整份覆盖基线版本，见第 6.3 节" 'DarkGray'
} else {
    $raw = [System.IO.File]::ReadAllText($cp)
    $size = (Get-Item $cp).Length
    if ($size -eq 0) {
        Say "  [异常] 文件存在但 0 字节，会让加载器困惑" 'Red'
        if (-not $Check) { Move-Item $cp "$cp.broken-$stamp" -Force; Say "  已改名为 $cp.broken-$stamp" 'Green'; $fixed++ }
    } else {
        Say "  存在：$size B  sha256=$((Get-FileHash $cp -Algorithm SHA256).Hash.Substring(0,16))…" 'Green'
        if ($raw -match '^\s*$') { Say "  [提示] 内容为空行，通常无害" 'Yellow' }
        $n = & $cntEntry $raw
        Say "  条目数：$n"
        $hasTheme = ($raw -match 'id:\s*dsh-theme') -or ($raw -match 'id:\s*ui-theme') -or ($raw -match 'dsh-client-ui-theme')
        if (-not $hasTheme) {
            Say "  [异常] 主题条目一个都没找到（dsh-theme / ui-theme 都不在）—— 皮肤会回默认色" 'Red'
            $failed++
        } else {
            Say "  含主题条目（dsh-theme 或 ui-theme）" 'Green'
        }
        $bl = Join-Path $Baseline 'cordis.patch.yml'
        if (Test-Path $bl) {
            $bn = & $cntEntry ([System.IO.File]::ReadAllText($bl))
            if ($n -lt $bn) {
                Say "  [警告] 条目 $n 少于基线 $bn —— GUI 重写过（禁插件时会砍条目），建议整份恢复而不是逐条补" 'Red'
                $failed++
            } else {
                Say "  条目数不低于基线（$bn），正常" 'Green'
            }
        }
    }
}

# ---------- 第 5 步：会话存储（只体检，绝不改动）----------
Head "5 / 5  会话存储（只读体检）"
$sessRoot = Join-Path $DSH 'sessions'
if (Test-Path $sessRoot) {
    $dirs = @(Get-ChildItem $sessRoot -Directory -ErrorAction SilentlyContinue)
    $zst  = @(Get-ChildItem $sessRoot -Recurse -File -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue)
    Say "  工作区目录 $($dirs.Count) 个，会话文件 $($zst.Count) 个"
    $zero = @($zst | Where-Object { $_.Length -eq 0 })
    if ($zero.Count -gt 0) {
        Say "  [警告] 有 $($zero.Count) 个 0 字节会话文件（多半是被中断的写入）" 'Yellow'
        foreach ($z in $zero | Select-Object -First 5) { Say "    $($z.FullName)" 'Yellow' }
        Say "  处理办法：把该会话整个目录移走留底，再开新会话（不要原地改文件）" 'DarkGray'
    } else {
        Say "  未发现 0 字节会话文件" 'Green'
    }
    Say "  注意：本步骤只读，任何情况下都不动 sessions 目录（00-必读 R2）" 'DarkGray'
} else {
    Say "  sessions 目录不存在，DSH 大概是首次启动" 'Yellow'
}

# ---------- 收尾 ----------
Head "结论"
if ($failed -gt 0) {
    Say "  有 $failed 项需要人工处理，已修复 $fixed 项" 'Red'
    $code = 2
} elseif ($fixed -gt 0) {
    Say "  已自动修复 $fixed 项，建议重开 DSH 验证" 'Yellow'
    $code = 1
} else {
    Say "  全绿：配置、插件名单、覆盖层、会话存储都没问题" 'Green'
    $code = 0
}

if ($Restart) {
    Say ''
    Say "  正在拉起 DSH…" 'Cyan'
    $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'DeepSeek Harness.lnk'
    $exe = $null
    foreach ($__e in @(
        (Join-Path $env:USERPROFILE 'project\.ddsh\DeepSeek Harness.exe'),
        (Join-Path $env:USERPROFILE 'Project\.ddsh\DeepSeek Harness.exe'),
        'D:\project\.ddsh\DeepSeek Harness.exe'
      )) { if (Test-Path -LiteralPath $__e) { $exe = $__e; break } }
    if (-not $exe) {
        $__p = Get-Process 'DeepSeek Harness' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($__p -and $__p.Path -and (Test-Path -LiteralPath $__p.Path)) { $exe = $__p.Path }
    }
    try {
        if (Test-Path $lnk) { Start-Process $lnk }
        elseif (Test-Path $exe) { Start-Process $exe }
        else { throw '找不到启动入口' }
        Say "  已发出启动指令，等 10 秒左右看窗口" 'Green'
    } catch {
        Say "  拉起失败：$($_.Exception.Message)" 'Red'
        $code = 2
    }
} elseif ($code -eq 1) {
    Say "  修复已落盘，手动重开 DSH 即生效：双击桌面「DeepSeek Harness」" 'Cyan'
}

$enc = New-Object System.Text.UTF8Encoding($false)
try {
    [System.IO.File]::WriteAllLines($ReportPath, $lines, $enc)
} catch {
    $ReportPath = Join-Path $env:TEMP ("DSH-recover-report-$stamp.txt")
    [System.IO.File]::WriteAllLines($ReportPath, $lines, $enc)
}
Write-Host ''
Write-Host "报告已存：$ReportPath" -ForegroundColor Cyan
exit $code
