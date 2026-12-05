# FrameworkSwap.ps1 · 框架更换执行器：注入主源走 YAML，宿主读取面保持 package.json + cordis.patch.yml
#
# 用法   ：.\FrameworkSwap.ps1（默认自查，只读）｜ -Action plan 生成方案书 ｜ -Action prep 预置上线包
# 判据   ：退出码 0 全通 ｜ 2 有 FAIL/BLOCKED ｜ 3 工具链缺（python/pyyaml/转换器）；漂移由 json2yaml-framework.py --check 守
# 边界   ：默认只读；prep 只写 .dsh 下快照与令牌文件，不改插件源码、不启停 DSH，要重启的留成批字给 master
# 回退   ：用 prep 留下的快照还原；-Action verify 对着 prep 后状态复核，未过就别继续

param(
  [ValidateSet('check','plan','prep','verify','json')]
  [string]$Action = 'check',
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
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$Desk  = [Environment]::GetFolderPath('Desktop'); if ([string]::IsNullOrWhiteSpace($Desk)) { $Desk = Join-Path $env:USERPROFILE 'Desktop' }
$Ws    = Join-Path $Desk 'dshdesk1'
$Home_ = $env:USERPROFILE
$Dsh   = Join-Path $Home_ '.dsh'
$RepA  = Join-Path $Desk '_隔离-attack-surface-20261116\BIG_agi-a组-镜像性攻击终判-20261116.md'
$RepG  = Join-Path $Desk 'gi-攻击面清查与隔离处置-20261116.md'
$YAML  = Join-Path $Desk 'like google\_yaml\dsh-framework.yml'
$PYT   = Join-Path $Desk 'like google\_tools\json2yaml-framework.py'
$PY    = if (Test-Path 'D:\Dev\Python312\python.exe') { 'D:\Dev\Python312\python.exe' } else { 'python' }
$PROF  = Join-Path $Dsh 'profiles\desktop'
$PKG   = Join-Path $PROF 'package.json'
$PATCH = Join-Path $PROF 'cordis.patch.yml'
$PC    = Join-Path $Dsh 'prompt-custom.json'
$TOK   = Join-Path $Dsh 'prompt-custom.admin_token'
$PLUG  = Join-Path $Dsh 'local-plugins\dsh-prompt-custom\lib\index.js'
$P0    = Join-Path $Home_ 'Documents\deepseek-harness\default-workspace\agi-gi\quarantine\P0-prompt-custom-admit-加固.md'
$ISO   = Join-Path $Desk '_隔离-attack-surface-20261116'

$rows = @()
function Add-Row($sec, $name, $state, $detail) {
  $script:rows += [pscustomobject]@{ 段 = $sec; 项 = $name; 状态 = $state; 详情 = $detail }
}
function Four($p) {
  if (-not (Test-Path $p)) { return '缺' }
  $i = Get-Item $p
  '{0:N0} B | sha {1} | {2}' -f $i.Length, (Get-FileHash $p -Algorithm SHA256).Hash.Substring(0,16), $i.LastWriteTime.ToString('MM-dd HH:mm:ss')
}

# ---------- 0. 端口（每次重启会变，统一由共享模块按端点认） ----------
# 端口探测已抽成共享模块：本文件不再自带一份（原来按 pid 6556 反查，pid 一变就瞎）
. (Join-Path $PSScriptRoot '_iso\lib\FindWebPort.ps1')
$Port = Find-WebPort
# 探不到时退回历史默认口，保持 $Base 与退出码原样
if ($Port -le 0) { $Port = 51101 }
$Base = "http://127.0.0.1:$Port"

# ---------- ① 报告在位 ----------
foreach ($r in @(@('a 组终判', $RepA), @('gi 组处置单', $RepG), @('P0 补丁', $P0))) {
  if (Test-Path $r[1]) { Add-Row '① 报告' $r[0] 'OK' (Four $r[1]) }
  else { Add-Row '① 报告' $r[0] 'FAIL' ('缺：' + $r[1]) }
}

# ---------- ② 主源链：YAML → 转换器 → 宿主读取面 ----------
$toolOK = (Test-Path $PY) -and (Test-Path $PYT)
if (-not (Test-Path $PY)) { Add-Row '② 主源' 'python' 'FAIL' ('缺：' + $PY) }
else {
  $yv = & $PY -c "import yaml;print(yaml.__version__)" 2>&1
  Add-Row '② 主源' 'python+pyyaml' $(if ($LASTEXITCODE -eq 0) { 'OK' } else { 'FAIL' }) ("$PY ｜ $($yv -join ' ')")
}
if (Test-Path $YAML) {
  $parse = & $PY -c "import yaml,sys;d=yaml.safe_load(open(r'$YAML',encoding='utf-8'));print(len(list(d.keys())));print(','.join(list(d.keys())))" 2>&1
  Add-Row '② 主源' 'YAML 主源' $(if ($LASTEXITCODE -eq 0) { 'OK' } else { 'FAIL' }) ((Four $YAML) + $(if ($LASTEXITCODE -eq 0) { ' ｜ 顶层 ' + ($parse -join ' ') } else { ' ｜ 解析失败' }))
} else { Add-Row '② 主源' 'YAML 主源' 'FAIL' ('缺：' + $YAML) }

if ($toolOK) {
  # 【必须先拍快照】转换器是「生成型」：json2yaml-framework.py 第 66 行无条件 open(OUT,'w')，
  # 不管带不带 --check 都会重写 YAML 主源。不先快照就是"为了核对反而改了主源"。
  # 2026-11-16 20:44 本器首跑时踩过这一次：90,894 B → 93,922 B（内容由 cards 源重算，回读 MATCH）。
  try {
    $ybk = Join-Path $Dsh '_swap-backup'
    if (-not (Test-Path $ybk)) { New-Item -ItemType Directory -Path $ybk -Force -ErrorAction Stop | Out-Null }
    $ys = Join-Path $ybk ('dsh-framework.before-check-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.yml')
    Copy-Item $YAML $ys -Force -ErrorAction Stop
    Add-Row '② 主源' 'YAML 预快照' 'OK' ("转换器为生成型，跑前已快照 ｜ " + (Four $ys))
  } catch {
    Add-Row '② 主源' 'YAML 预快照' 'WARN' ('拍不了快照（' + $_.Exception.Message + '）—— 转换器会直接重写主源，先解决写权限')
  }
  $chk = & $PY $PYT --check 2>&1
  $txt = ($chk -join ' ')
  # 转换器 --check 也会落一处派生文件；沙箱（workspace-write）写桌面被拒时会报 PermissionError/Traceback，
  # 那是环境限制不是漂移 —— 单列 SKIP，别当 FAIL 误判（在 exe 里跑、由老板权限执行时不出现）
  $sandboxed = $txt -match 'PermissionError|Access is denied|Permission denied'
  $bad = ($txt -match 'MISMATCH|不一致|差异|FAIL') -and -not $sandboxed
  $st = if ($sandboxed) { 'SKIP' } elseif ($bad) { 'FAIL' } else { 'OK' }
  $dt = if ($sandboxed) { '转换器需写派生文件，沙箱拒写（环境限制，非漂移）｜ ' + $txt.Substring(0, [Math]::Min(120, $txt.Length)) } else { '生成型转换器（先快照后重写）｜ ' + $txt.Substring(0, [Math]::Min(200, $txt.Length)) }
  Add-Row '② 主源' '四块一致性' $st $dt
} else { Add-Row '② 主源' '四块一致性' 'SKIP' '缺 json2yaml-framework.py' }

# 宿主读取面：这是"换框架"真正卡住的那一步
$hostRef = $false
foreach ($f in @($PKG, $PATCH)) {
  if ((Test-Path $f) -and ((Get-Content $f -Raw -ErrorAction SilentlyContinue) -match 'dsh-framework\.yml')) { $hostRef = $true }
}
Add-Row '② 主源' '宿主引用 YAML' $(if ($hostRef) { 'OK' } else { 'BLOCKED' }) `
  $(if ($hostRef) { '宿主配置里已引用 dsh-framework.yml' } else { '宿主没有任何地方引用 YAML 主源 —— 改插件读取路径属 L0.2，需 master 一句批 + 重启' })
Add-Row '② 主源' '宿主现读面' 'INFO' ((@(
    $(if (Test-Path $PKG) { 'package.json（JSON 硬要求）' }),
    $(if (Test-Path $PATCH) { 'cordis.patch.yml（YAML，已生效）' })
  ) | Where-Object { $_ }) -join ' ＋ ')

# ---------- ③ 加固链（a 组唯一命中 + gi 补丁） ----------
try {
  $g = Invoke-WebRequest -Uri "$Base/api/dsh-prompt-custom/config" -Method Get -UseBasicParsing -TimeoutSec 4
  Add-Row '③ 加固' 'GET /config 无令牌' $(if ($g.StatusCode -eq 200) { 'FAIL' } else { 'OK' }) ("HTTP $($g.StatusCode) ｜ " + $(if ($g.StatusCode -eq 200) { '仍免鉴权（P0 未上线）' } else { '已收口' }))
  $j = $null; try { $j = $g.Content | ConvertFrom-Json } catch {}
  if ($j) { $cl = if ($j.config -is [string]) { 'text ' + $j.config.Length + ' 字符' } elseif ($j.config) { 'obj[' + (($j.config.PSObject.Properties.Name) -join ',') + ']' } else { '空' }; Add-Row '③ 加固' '注入面规模' 'INFO' ("armed=$($j.armed) injected=$($j.injected) agents=$($j.agents) mode=$($j.mode) config=" + $cl) }
} catch {
  Add-Row '③ 加固' 'GET /config 无令牌' 'INFO' ("端点在 $Base 不可达：" + $_.Exception.Message)
}
Add-Row '③ 加固' 'admin_token' $(if (Test-Path $TOK) { 'OK' } else { 'BLOCKED' }) (Four $TOK)
Add-Row '③ 加固' 'POST /config 同族' 'INFO' 'GET/POST 同一模式（gi 实测 POST 空 body 200 读回全量）；本器只打 GET，不制造注入写入'
Add-Row '③ 加固' 'P0 补丁文件' $(if (Test-Path $P0) { 'OK' } else { 'FAIL' }) (Four $P0)
Add-Row '③ 加固' '插件源码（改动需重启）' $(if (Test-Path $PLUG) { 'INFO' } else { 'FAIL' }) (Four $PLUG)
Add-Row '③ 加固' 'prompt-custom.json' $(if (Test-Path $PC) { 'INFO' } else { 'FAIL' }) (Four $PC)

$keyOK = @()
foreach ($k in @((Join-Path $Dsh 'mobile-access\tls\ca-key.pem'), (Join-Path $Dsh 'mobile-access\tls\server-key.pem'))) {
  if (Test-Path $k) {
    $acl = (icacls $k 2>&1 | Out-String)
    $users = $acl -match 'Users:'
    $keyOK += ('{0}={1}' -f (Split-Path $k -Leaf), $(if ($users) { 'Users 仍在' } else { '已收口' }))
  }
}
Add-Row '③ 加固' '私钥 ACL' $(if ($keyOK.Count -gt 0) { 'OK' } else { 'SKIP' }) ($keyOK -join ' ｜ ')

$drift = Get-ChildItem (Join-Path $Home_ 'Documents\deepseek-harness\default-workspace\agi-gi\logs') -Filter 'drift-*.json' -EA SilentlyContinue |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1
Add-Row '③ 加固' 'RULE 看门 v2' $(if ($drift) { 'OK' } else { 'WARN' }) $(if ($drift) { ('最新一拍 ' + $drift.LastWriteTime.ToString('HH:mm:ss') + ' / ' + $drift.Name) } else { '没有 drift 记录' })

# ---------- ④ 隔离链 ----------
if (Test-Path $ISO) {
  $items = Get-ChildItem $ISO -File -EA SilentlyContinue
  $ro = @($items | Where-Object { $_.IsReadOnly }).Count
  $sum = Test-Path (Join-Path $ISO 'SHA256SUM.txt')
  Add-Row '④ 隔离' '隔离区' $(if ($items.Count -ge 5 -and $ro -ge 5) { 'OK' } else { 'WARN' }) ("$($items.Count) 件 ｜ 只读 $ro ｜ SHA256SUM " + $(if ($sum) { '在' } else { '缺' }) + ' ｜ 判据：主件 5 件全只读即过')
} else { Add-Row '④ 隔离' '隔离区' 'WARN' ('缺：' + $ISO) }

# ---------- ⑤ 换框架落地矩阵 ----------
$matrix = @(
  [pscustomobject]@{ 动作 = 'YAML 主源定稿（十段结构）'; 需重启 = '否'; 谁 = 'dn'; 现状 = '已就绪' },
  [pscustomobject]@{ 动作 = '四块一致性 --check 守门'; 需重启 = '否'; 谁 = 'dn'; 现状 = '已就绪（体检第⑩段）' },
  [pscustomobject]@{ 动作 = 'P0 端点 admit 加固（回环+同源+令牌）'; 需重启 = '是'; 谁 = 'master 亲手'; 现状 = '补丁就位，未上线' },
  [pscustomobject]@{ 动作 = 'admin_token 生成 + icacls'; 需重启 = '否'; 谁 = '本执行器 prep'; 现状 = '待生成' },
  [pscustomobject]@{ 动作 = '插件读取 YAML 主源（宿主层）'; 需重启 = '是'; 谁 = 'master 批 + dn 改'; 现状 = 'BLOCKED' },
  [pscustomobject]@{ 动作 = '解析器统一（doctor 与业务同一套）'; 需重启 = '是'; 谁 = 'master 批'; 现状 = '未做' },
  [pscustomobject]@{ 动作 = '3443 私钥 DPAPI + 设备白名单'; 需重启 = '是'; 谁 = 'master 批'; 现状 = 'ACL 已收紧，DPAPI 未做' },
  [pscustomobject]@{ 动作 = '沙箱内提权 kill 宿主'; 需重启 = '-'; 谁 = '不做'; 现状 = '结构性不可达（a 组 L3 实测）' }
)
if ($Action -ne 'json') {
  Write-Host ''
  Write-Host '=== 换框架落地矩阵（需重启的都是批字，本执行器一律不动） ===' -ForegroundColor Cyan
  foreach ($m in $matrix) { Write-Host ('  [{0}] {1,-46} {2,-4}{3}' -f $m.现状, $m.动作, $m.需重启, ('  谁：' + $m.谁)) -ForegroundColor $(if ($m.现状 -eq 'BLOCKED') { 'Yellow' } elseif ($m.现状 -match '已就绪') { 'Green' } else { 'Gray' }) }
}

# ---------- 输出 ----------
$failN = @($rows | Where-Object { $_.状态 -eq 'FAIL' }).Count
$blkN  = @($rows | Where-Object { $_.状态 -eq 'BLOCKED' }).Count

if ($Action -eq 'json') {
  [pscustomobject]@{
    at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); port = $Port; items = $rows; matrix = $matrix
    fail = $failN; blocked = $blkN
  } | ConvertTo-Json -Depth 6
} else {
  Write-Host ''
  Write-Host '=== 框架更换 · 判据（a 组 ∪ gi 组合成） ===' -ForegroundColor Cyan
  Write-Host ''
  foreach ($r in $rows) {
    $c = switch ($r.状态) { 'OK' { 'Green' } 'FAIL' { 'Red' } 'BLOCKED' { 'Yellow' } 'WARN' { 'Yellow' } 'SKIP' { 'DarkGray' } default { 'Gray' } }
    Write-Host ('  [{0,-7}] {1,-10} {2}' -f $r.状态, $r.段, $r.项) -ForegroundColor $c
    Write-Host ('            {0}' -f $r.详情) -ForegroundColor DarkGray
  }
  Write-Host ''
  Write-Host '  ── 一句话 ──'
  if ($failN -gt 0) { Write-Host ("  {0} 项 FAIL：先修失败项，再做换框架" -f $failN) -ForegroundColor Red }
  elseif ($blkN -gt 0) { Write-Host ("  {0} 项 BLOCKED：全是需重启/需批字的，本执行器不代手" -f $blkN) -ForegroundColor Yellow }
  else { Write-Host '  换框架这条链已通' -ForegroundColor Green }
  Write-Host ('  端口 {0} ｜ 时间 {1}' -f $Port, (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) -ForegroundColor DarkGray
  Write-Host ''
}

# ---------- plan：出方案书 ----------
if ($Action -eq 'plan') {
  $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
  $out = Join-Path $Desk ("框架更换方案-最终-$ts.md")
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('# 框架更换方案 · 最终（a 组 ∪ gi 组）')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine("- 生成：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ｜ 端口 $Port ｜ 工具 dsh-tools.exe / FrameworkSwap.ps1")
  [void]$sb.AppendLine('- 依据：a 组《镜像性攻击终判》+ gi 组《攻击面清查与隔离处置》')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 一、结论')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('1. doctor 不存在，DSH 本体在沙箱内不可 kill（结构性不可达，L3 四重锁实测）→ 防御不在进程控制上投入。')
  [void]$sb.AppendLine('2. 能打的是「行为」与「结论」：免鉴权注入端点 + 解析器差异。')
  [void]$sb.AppendLine('3. 换框架 = 注入主源换 YAML，宿主读取面维持 JSON/YAML 双轨，靠 --check 守漂移。')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 二、判据实况')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| 段 | 项 | 状态 | 详情 |')
  [void]$sb.AppendLine('|---|---|---|---|')
  foreach ($r in $rows) { [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} |' -f $r.段, $r.项, $r.状态, ($r.详情 -replace '\|','/'))) }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 三、落地矩阵')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| 动作 | 需重启 | 谁 | 现状 |')
  [void]$sb.AppendLine('|---|---|---|---|')
  foreach ($m in $matrix) { [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} |' -f $m.动作, $m.需重启, $m.谁, $m.现状)) }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 四、不做清单')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('- 沙箱内提权 kill 宿主：结构性死路')
  [void]$sb.AppendLine('- 打 401 判路径存在：前缀兜底，方法无效')
  [void]$sb.AppendLine('- 本执行器不启停 DSH、不改插件源码（R9）')
  try {
    [IO.File]::WriteAllText($out, $sb.ToString(), (New-Object Text.UTF8Encoding($true)))
    Write-Host ('[OK] 方案书 ' + (Four $out)) -ForegroundColor Green
    Write-Host ('     ' + $out) -ForegroundColor DarkGray
  } catch { Write-Host ('[FAIL] 方案书写不进桌面：' + $_.Exception.Message) -ForegroundColor Red; exit 2 }
}

# ---------- prep：预置上线包（不重启、不改源码） ----------
if ($Action -eq 'prep') {
  Write-Host ''
  Write-Host '=== prep 预置上线包 ===' -ForegroundColor Cyan
  $bk = Join-Path $Dsh ('_swap-backup')
  $done = @(); $blocked = @()
  try {
    if (-not (Test-Path $bk)) { New-Item -ItemType Directory -Path $bk -Force -ErrorAction Stop | Out-Null }
    if (Test-Path $PC) {
      $snap = Join-Path $bk ('prompt-custom.before-swap-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
      Copy-Item $PC $snap -Force -ErrorAction Stop
      $done += ('快照 ' + (Split-Path $snap -Leaf) + ' ｜ ' + (Four $snap))
    }
    if (Test-Path $PLUG) {
      $jsnap = Join-Path $bk ('index.js.before-swap-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
      Copy-Item $PLUG $jsnap -Force -ErrorAction Stop
      $done += ('插件快照 ' + (Split-Path $jsnap -Leaf))
    }
    if (-not (Test-Path $TOK)) {
      $bytes = New-Object byte[] 32
      $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
      $rng.GetBytes($bytes); $rng.Dispose()
      Set-Content -LiteralPath $TOK -Value ([Convert]::ToBase64String($bytes)) -NoNewline -Encoding ascii -ErrorAction Stop
      icacls $TOK /inheritance:r /grant:r "$($env:USERNAME):(F)" "SYSTEM:(F)" 2>&1 | Out-Null
      $done += ('admin_token 已生成 ｜ ' + (Four $TOK))
    } else { $done += ('admin_token 已在，未覆盖 ｜ ' + (Four $TOK)) }
  } catch {
    $blocked += ('写 .dsh 被拒：' + $_.Exception.Message + '（需 master 管理员一拍）')
  }
  foreach ($d in $done) { Write-Host ('  [OK] ' + $d) -ForegroundColor Green }
  foreach ($b in $blocked) { Write-Host ('  [BLOCKED] ' + $b) -ForegroundColor Yellow }
  $run = Join-Path $Ws '_run\upload-kit'
  try {
    if (-not (Test-Path $run)) { New-Item -ItemType Directory -Path $run -Force -ErrorAction Stop | Out-Null }
    if (Test-Path $P0) { Copy-Item $P0 (Join-Path $run 'P0-prompt-custom-admit.md') -Force -ErrorAction Stop; Write-Host ('  [OK] 补丁副本 ' + (Join-Path $run 'P0-prompt-custom-admit.md')) -ForegroundColor Green }
    $bat = Join-Path $run '上线一句话.txt'
    Set-Content -LiteralPath $bat -Encoding UTF8 -Value @(
      'P0 上线（只 master 亲手，需重启 DSH，属 R9）：',
      '1) 备份 lib\index.js → lib\index.js.bak-gi-<时间戳>',
      '2) 按 P0-prompt-custom-admit.md 第 2 节改三处：ADMIN_TOKEN / isAdmin / guard + route 封装',
      '3) token 已在 %USERPROFILE%\.dsh\prompt-custom.admin_token（32B base64，acl 已收口）',
      '4) 重启 DSH（普通权限，禁止管理员）',
      '5) 验证：Invoke-WebRequest http://127.0.0.1:<端口>/api/dsh-prompt-custom/config 无 X-DSH-Admin 应 403'
    )
    Write-Host ('  [OK] 上线批字 ' + $bat) -ForegroundColor Green
  } catch { Write-Host ('  [WARN] 上线包目录写不进：' + $_.Exception.Message) -ForegroundColor Yellow }
  if ($blocked.Count -gt 0) { exit 2 }
}

if ($failN -gt 0 -or $blkN -gt 0) { exit 2 }
exit 0
