# ABCheck.ps1 · NO AnyBody else + Check 原则（dn 2026-11-16）
#
# 原则两条，写成可判定代码，不靠记性：
#   ① NO AnyBody else —— 只有主人（owner）本次会话、本进程链、本机能动；任何"别人"出现即拦
#   ② Check 原则   —— 动作之前先过闸；闸不过就不做（fail-closed），且每次过闸都留痕成链
#
# 用法
#   .\ABCheck.ps1 -Action who              当前主体画像（用户/SID/会话/进程链/完整性/机器指纹）
#   .\ABCheck.ps1 -Action gate -Target x   八项闸：全过 exit 0；不过 exit 3（不做动作）
#   .\ABCheck.ps1 -Action audit            看审计链（条数 / 最后一条 / 链是否连续）
#   .\ABCheck.ps1 -Action full             体检 + 主体画像 + 审计链
#
# 退出码 0 全过 ｜ 3 闸不过（拒动）｜ 2 前置缺
param(
  [ValidateSet('who','gate','audit','full','rebase')]
  [string]$Action = 'who',
  [string]$Target = 'unspecified',
  [switch]$RequireHigh,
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
$AB    = Join-Path $Ws '_iso\abcheck'
$Audit = Join-Path $AB 'audit.jsonl'
$OwnerF= Join-Path $env:USERPROFILE '.dsh\circleplan.owner'
$JailP = Join-Path $Ws '_iso\jail\jail.pid'
$HoldP = Join-Path $Ws '_iso\adminhold\worker.pid'
if (-not (Test-Path $AB)) { New-Item -ItemType Directory -Path $AB -Force -EA SilentlyContinue | Out-Null }

function Sha16($t) {
  $h = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$t))
  return ((($h | ForEach-Object { $_.ToString('X2') }) -join '').Substring(0,16))
}
function MachineId {
  $raw = $null
  try { $raw = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -EA Stop).MachineGuid } catch {}
  if (-not $raw) { try { $raw = (Get-CimInstance Win32_ComputerSystemProduct -EA Stop).UUID } catch {} }
  if (-not $raw) { return $null }
  $sha = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$raw))
  return ((($sha | ForEach-Object { $_.ToString('X2') }) -join '').Substring(0,32))
}
function Integrity {
  try {
    $g = (whoami /groups) -join "`n"
    if ($g -match 'S-1-16-16384') { return 'System' }
    if ($g -match 'S-1-16-12288') { return 'High' }
    if ($g -match 'S-1-16-8192')  { return 'Medium' }
    if ($g -match 'S-1-16-4096')  { return 'Low' }
  } catch {}
  return '?'
}
# 端口探测 + 端口反查 pid 已抽成共享模块：本文件不再自带一份
# （A3 靠 Find-DshPid 返回的 pid 条数判双开，别改成只取一个）
. (Join-Path $PSScriptRoot '_iso\lib\FindWebPort.ps1')
function Chain {
  # 进程链（最多 6 层）：谁起的我
  $out = @(); $id = $PID
  foreach ($i in 1..6) {
    try {
      $p = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -EA Stop
      if (-not $p) { break }
      $out += ('{0}({1})' -f $p.Name, $id)
      $id = [int]$p.ParentProcessId
      if ($id -le 0) { break }
    } catch { break }
  }
  if ($out.Count -eq 0) { try { $out += ((Get-Process -Id $PID).ProcessName + "($PID)") } catch {} }
  return ($out -join ' ← ')
}

$idw = [Security.Principal.WindowsIdentity]::GetCurrent()
$me  = '{0}\{1}' -f $env:COMPUTERNAME, $env:USERNAME
$mid = MachineId
$intg= Integrity

$o = $null
if (Test-Path $OwnerF) { try { $o = Get-Content $OwnerF -Raw | ConvertFrom-Json } catch {} }

# ── 八项闸 ──
function Gate {
  $script:R = New-Object System.Collections.ArrayList
  $add = { param($id,$name,$ok,$detail,$hard) [void]$script:R.Add([pscustomobject]@{ id=$id; 项=$name; ok=[bool]$ok; 硬=[bool]$hard; 详情=$detail }) }

  # A1 主人身份（硬）
  $a1 = ($o -and $o.identity -eq $me)
  & $add 'A1' '主人身份' $a1 ($(if (-not $o) { 'owner 文件不存在（先 deploy 一次）' } elseif ($o.identity -ne $me) { '当前 ' + $me + ' ≠ owner ' + $o.identity } else { $me })) $true

  # A2 机器指纹（硬，取不到则降级为软）
  $a2 = (-not $mid) -or (-not $o) -or (-not $o.machine_id) -or ($o.machine_id -eq $mid)
  & $add 'A2' '机器指纹' $a2 ('当前 ' + $(if ($mid) { $mid } else { '(取不到)' }) + ' ｜ owner ' + $(if ($o) { $o.machine_id } else { '-' })) ([bool]$mid)

  # A3 唯一实例：找到真正回 config 的 Web 口，只允许一个 pid 监听（硬）
  $wp = Find-WebPort
  $web = @(Find-DshPid -Port $wp)
  $uniq = @($web | Select-Object -Unique)
  $a3 = ($wp -gt 0 -and $uniq.Count -eq 1)
  & $add 'A3' '唯一 DSH 实例' $a3 ('Web(' + $wp + ') 监听 pid: ' + $(if ($uniq.Count) { $uniq -join ',' } else { '无' })) $true

  # A4 完整性够不够本动作（要求 High 才算硬）
  $a4 = (-not $RequireHigh) -or ($intg -in 'High','System')
  & $add 'A4' ('完整性' + $(if ($RequireHigh) { '（本动作要求 High）' } else { '' })) $a4 $intg ([bool]$RequireHigh)

  # A5 3443 对端白名单（软：别人连进来只告警）
  $peers = @()
  try { foreach ($m in [regex]::Matches((netstat -ano | Out-String), '^\s*TCP\s+(\d+\.\d+\.\d+\.\d+):\d+\s+\S+\s+ESTABLISHED\s+\d+', 'Multiline')) { $peers += $m.Groups[1].Value } } catch {}
  $self = @('127.0.0.1'); try { $self += (Get-NetIPAddress -AddressFamily IPv4 -EA SilentlyContinue | Where-Object { $_.IPAddress -notlike '169.*' } | ForEach-Object { $_.IPAddress }) } catch {}
  $unknown = @($peers | Select-Object -Unique | Where-Object { $_ -notin $self -and $_ -ne '192.168.1.3' })
  & $add 'A5' '对端白名单' ($unknown.Count -eq 0) ($(if ($unknown.Count) { '陌生对端: ' + ($unknown -join ',') } else { '仅本机/白名单' })) $false

  # A6 通道唯一（软）：adminhold / jail 各只能一个 worker
  $dup = @()
  foreach ($pf in @($HoldP, $JailP)) {
    $pid2 = 0; try { $pid2 = [int](Get-Content $pf -Raw -EA SilentlyContinue) } catch {}
    if ($pid2 -gt 0) { $dup += ('{0}=pid{1}' -f (Split-Path (Split-Path $pf -Parent) -Leaf), $pid2) }
  }
  & $add 'A6' '通道占用' $true ($(if ($dup.Count) { $dup -join ' ｜ ' } else { '无通道在跑' })) $false

  # A7 审计链连续（硬）：最后一条的 sha 必须等于本函数算出的 prev
  $prev = ''
  if (Test-Path $Audit) {
    $lines = @(Get-Content $Audit -EA SilentlyContinue)
    if ($lines.Count -gt 0) { try { $prev = ($lines[-1] | ConvertFrom-Json).sha } catch {} }
  }
  $verified = $true
  if ($prev) {
    # 重新算最后一条的 sha，必须与记录一致（防手改）
    $last = Get-Content $Audit -Tail 1 | ConvertFrom-Json
    $recalc = Sha16 ($last.at + '|' + $last.user + '|' + $last.machine + '|' + $last.target + '|' + $last.prev + '|' + ($last.rows | ConvertTo-Json -Compress))
    $verified = ($recalc -eq $last.sha)
  }
  & $add 'A7' '审计链连续' $verified ($(if (-not $prev) { '首条（无 prev）' } elseif ($verified) { 'prev ' + $prev + ' 校验通过' } else { '校验失败：链被改过' })) $true

  # A8 依据在位（硬）：owner + allowlist + exe
  $exe = Join-Path $Desk 'dsh-tools.exe'
  $ok8 = (Test-Path $OwnerF) -and (Test-Path $exe)
  & $add 'A8' '依据在位' $ok8 ('owner=' + $(if (Test-Path $OwnerF) { 'Y' } else { 'N' }) + ' exe=' + $(if (Test-Path $exe) { 'Y' } else { 'N' }) + ' allowlist=' + $(if (Test-Path (Join-Path $Ws '_iso\allowlist.json')) { 'Y' } else { 'N' })) $true

  # ── 以下 A9-A16：圈地边界拓宽（2026-11-16 22:1x）──
  # A9 计划任务面（硬）：只认我方登记过的 DSH-* 任务
  $allowTasks = @('DSH-Heal-Medium','DSH-Heal-Medium2','DSH-P0-Apply')   # 内置回退
  try {
    $alj2 = $null
    $alF2 = Join-Path $Ws '_iso\allowlist.json'
    if (Test-Path $alF2) { $alj2 = Get-Content $alF2 -Raw | ConvertFrom-Json }
    if ($alj2 -and $alj2.tasks_allow) { $allowTasks = @($alj2.tasks_allow) }
  } catch {}
  $tasks = @()
  try {
    foreach ($ln in (schtasks /query /fo csv /nh 2>&1)) {
      if ($ln -match '^"([^"]+)"') { $n = $Matches[1].TrimStart('\'); if ($n -match 'dsh|DSH') { $tasks += $n } }
    }
  } catch {}
  $rogueTask = @($tasks | Where-Object { $allowTasks -notcontains $_ })
  & $add 'A9' '计划任务面' ($rogueTask.Count -eq 0) ($(if ($rogueTask.Count) { '未登记任务: ' + ($rogueTask -join ',') } else { 'DSH 相关任务 ' + $tasks.Count + ' 个，全在台账内' })) $true

  # A10 进程面（软）：谁的命令行在摸 .dsh / dsh-tools
  $susp = @()
  try {
    $wl = @('DeepSeek Harness.exe','powershell.exe','pwsh.exe','cmd.exe','conhost.exe','dsh-tools.exe','node.exe','WmiPrvSE.exe')
    foreach ($pr in (Get-CimInstance Win32_Process -EA SilentlyContinue)) {
      $cl = [string]$pr.CommandLine
      if ($cl -and ($cl -match '\.dsh|dsh-tools') -and ($wl -notcontains $pr.Name)) { $susp += ('{0}({1})' -f $pr.Name, $pr.ProcessId) }
    }
  } catch {}
  & $add 'A10' '进程面' ($susp.Count -eq 0) ($(if ($susp.Count) { '陌生进程摸 .dsh: ' + ($susp -join ',') } else { '只有我方进程链在摸' })) $false

  # A11 .dsh 树 ACL（硬）：Users 组不得有写权
  $aclBad = @()
  foreach ($d in @((Join-Path $env:USERPROFILE '.dsh'), (Join-Path $env:USERPROFILE '.dsh\local-plugins'))) {
    if (-not (Test-Path $d)) { continue }
    $a = (icacls $d 2>&1 | Out-String)
    if ($a -match 'Users:\(|用户:\(' -and $a -notmatch 'Users:\(RX\)|用户:\(RX\)') { $aclBad += (Split-Path $d -Leaf) }
  }
  & $add 'A11' '.dsh ACL' ($aclBad.Count -eq 0) ($(if ($aclBad.Count) { '可写: ' + ($aclBad -join ',') } else { '.dsh 与 local-plugins 未见 Users 写权' })) $true

  # A12 环境变量面（软）：_CRY / DSH_HOME 是否被动过
  $envNote = @()
  foreach ($n in '_CRY','DSH_HOME','DSH_WEB_PORT') {
    foreach ($sc in 'Process','User','Machine') {
      try { $vv = [Environment]::GetEnvironmentVariable($n, $sc); if ($vv) { $envNote += ('{0}/{1}={2}' -f $n, $sc, $vv) } } catch {}
    }
  }
  & $add 'A12' '环境变量面' ($true) ($(if ($envNote.Count) { $envNote -join ' ｜ ' } else { '_CRY / DSH_HOME 均未设（默认态）' })) $false

  # A13 监听面（软）：非回环监听必须在 allowlist 内
  $nonLoop = @()
  try {
    $al = @()
    $alF = Join-Path $Ws '_iso\allowlist.json'
    if (Test-Path $alF) { $alj = Get-Content $alF -Raw | ConvertFrom-Json; $al = @($alj.tcp_allow | ForEach-Object { [int]$_.port }) }
    # 只审 DSH 进程树的监听；Windows 系统服务（135/445/RPC 动态口）不属圈地面
    $dshPids = @()
    try { $dshPids = @(Get-CimInstance Win32_Process -Filter "Name='DeepSeek Harness.exe'" -EA SilentlyContinue | ForEach-Object { [int]$_.ProcessId }) } catch {}
    foreach ($m in [regex]::Matches((netstat -ano | Out-String), '^\s*TCP\s+(\S+):(\d+)\s+\S+\s+LISTENING\s+(\d+)', 'Multiline')) {
      $h = $m.Groups[1].Value; $pp = [int]$m.Groups[2].Value; $lp = [int]$m.Groups[3].Value
      if ($dshPids -notcontains $lp) { continue }
      if ($h -notin @('127.0.0.1','[::1]') -and $h -notmatch '^\[') { if ($al -notcontains $pp) { $nonLoop += ($h + ':' + $pp) } }
    }
  } catch {}
  & $add 'A13' '监听面' ($nonLoop.Count -eq 0) ($(if ($nonLoop.Count) { '白名单外: ' + ($nonLoop -join ',') } else { '非回环监听全在 allowlist 内' })) $false

  # A14 凭据面（硬）：token / 私钥 / devices.json 只能 Administrators+SYSTEM
  $credBad = @()
  foreach ($f in @((Join-Path $env:USERPROFILE '.dsh\prompt-custom.admin_token'),
                   (Join-Path $env:USERPROFILE '.dsh\mobile-access\tls\ca-key.pem'),
                   (Join-Path $env:USERPROFILE '.dsh\mobile-access\tls\server-key.pem'),
                   (Join-Path $env:USERPROFILE '.dsh\mobile-access\devices.json'))) {
    if (-not (Test-Path $f)) { continue }
    $a = (icacls $f 2>&1 | Out-String)
    if ($a -match 'Users:\(|用户:\(') { $credBad += (Split-Path $f -Leaf) }
  }
  & $add 'A14' '凭据面' ($credBad.Count -eq 0) ($(if ($credBad.Count) { 'Users 可读: ' + ($credBad -join ',') } else { 'token/私钥/devices 全收口' })) $true

  # A15 exe 台账（硬）：桌面 exe 的 sha 与登记一致
  $ledger = Join-Path $Ws '_iso\exe-ledger.json'
  $exeP = Join-Path $Desk 'dsh-tools.exe'
  $curSha = ''
  if (Test-Path $exeP) { $curSha = (Get-FileHash $exeP -Algorithm SHA256).Hash.Substring(0,16) }
  $ledSha = ''
  if (Test-Path $ledger) { try { $ledSha = (Get-Content $ledger -Raw | ConvertFrom-Json).sha16 } catch {} }
  if (-not $ledSha -and $curSha) {
    [pscustomobject]@{ sha16 = $curSha; at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); by = $me } | ConvertTo-Json | Set-Content $ledger -Encoding UTF8
    $ledSha = $curSha
  }
  & $add 'A15' 'exe 台账' ($curSha -eq $ledSha) ('当前 ' + $curSha + ' ｜ 台账 ' + $(if ($ledSha) { $ledSha } else { '无' })) $true

  # A16 审计链跨度（软）：条数 / 断裂 / 最近一次
  $cnt = 0; $last = ''
  if (Test-Path $Audit) { $cnt = @(Get-Content $Audit).Count; try { $last = (Get-Content $Audit -Tail 1 | ConvertFrom-Json).at } catch {} }
  & $add 'A16' '审计链跨度' ($cnt -ge 1) ($cnt.ToString() + ' 条 ｜ 最近 ' + $(if ($last) { $last } else { '无' })) $false
  # A17 内核自证（硬）：判定代码自身的 sha 必须等于基线 —— 方中之方
  $kb = Join-Path $Ws '_iso\kernel-baseline.json'
  $kernels = [ordered]@{
    'ABCheck.ps1'      = (Join-Path $Ws 'ABCheck.ps1')
    'RestartGuard.ps1' = (Join-Path $Ws 'RestartGuard.ps1')
    'dsh-tools.exe'    = (Join-Path $Desk 'dsh-tools.exe')
  }
  $kbData = $null
  if (Test-Path $kb) { try { $kbData = Get-Content $kb -Raw | ConvertFrom-Json } catch {} }
  $fresh = $false
  if (-not $kbData) { $kbData = [pscustomobject]@{}; $fresh = $true }
  $kbad = @(); $knote = @()
  foreach ($k in $kernels.Keys) {
    $fp = $kernels[$k]
    if (-not (Test-Path $fp)) { continue }
    $h = (Get-FileHash $fp -Algorithm SHA256).Hash.Substring(0,16)
    $prop = $kbData.PSObject.Properties[$k]
    $bh = if ($prop) { [string]$prop.Value } else { '' }
    if (-not $bh) { $kbData | Add-Member -NotePropertyName $k -NotePropertyValue $h -Force; $fresh = $true; $knote += ($k + '=新签') }
    elseif ($bh -ne $h) { $kbad += ($k + ' ' + $bh + '→' + $h) }
    else { $knote += ($k + '=同') }
  }
  if ($fresh) { $kbData | ConvertTo-Json | Set-Content -LiteralPath $kb -Encoding UTF8 }
  & $add 'A17' '内核自证' ($kbad.Count -eq 0) ($(if ($kbad.Count) { '内核被改: ' + ($kbad -join ' ; ') + '（要换就显式 rebase）' } elseif ($fresh) { '基线首签 ' + ($knote -join ',') } else { '三件内核与基线一致' })) $true
  # A18 文件内容面（硬）：.dsh 关键文件的 sha 必须等于基线 —— 和 A15 同族，管"内容"而不是"存在"
  $fb = Join-Path $Ws '_iso\files-baseline.json'
  $watch = [ordered]@{
    'prompt-custom.json' = (Join-Path $env:USERPROFILE '.dsh\prompt-custom.json')
    'admin_token'        = (Join-Path $env:USERPROFILE '.dsh\prompt-custom.admin_token')
    'plugin-index.js'    = (Join-Path $env:USERPROFILE '.dsh\local-plugins\dsh-prompt-custom\lib\index.js')
    'allowlist.json'     = (Join-Path $Ws '_iso\allowlist.json')
    'circleplan.owner'   = (Join-Path $env:USERPROFILE '.dsh\circleplan.owner')
    'cordis.patch.yml'   = (Join-Path $env:USERPROFILE '.dsh\profiles\desktop\cordis.patch.yml')
    'package.json'       = (Join-Path $env:USERPROFILE '.dsh\profiles\desktop\package.json')
  }
  $fbData = $null
  if (Test-Path $fb) { try { $fbData = Get-Content $fb -Raw | ConvertFrom-Json } catch {} }
  $fbFresh = $false
  if (-not $fbData) { $fbData = [pscustomobject]@{}; $fbFresh = $true }
  $fBad = @(); $fNew = @()
  foreach ($k in $watch.Keys) {
    $fp2 = $watch[$k]
    if (-not (Test-Path $fp2)) { continue }
    $h2 = (Get-FileHash $fp2 -Algorithm SHA256).Hash
    $pr2 = $fbData.PSObject.Properties[$k]
    $bh2 = if ($pr2) { [string]$pr2.Value.sha } else { '' }
    if (-not $bh2) {
      $fbData | Add-Member -NotePropertyName $k -NotePropertyValue ([pscustomobject]@{ sha = $h2; len = (Get-Item $fp2).Length; at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }) -Force
      $fbFresh = $true; $fNew += $k
    } elseif ($bh2 -ne $h2) { $fBad += ($k + ' ' + $bh2.Substring(0,8) + '→' + $h2.Substring(0,8)) }
  }
  if ($fbFresh) { $fbData | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $fb -Encoding UTF8 }
  & $add 'A18' '文件内容面' ($fBad.Count -eq 0) ($(if ($fBad.Count) { '内容被改: ' + ($fBad -join ' ; ') + '（显式 rebase 才认）' } elseif ($fbFresh) { '基线首签 ' + $fNew.Count + ' 件' } else { $watch.Count + ' 件关键文件与基线一致' })) $true

  # A19 出站面（软）：有没有往外发数据的连接
  $eg = @()
  try {
    $egAllow = @()
    try {
      $alF3 = Join-Path $Ws '_iso\allowlist.json'
      if (Test-Path $alF3) { $alj3 = Get-Content $alF3 -Raw | ConvertFrom-Json; if ($alj3.egress_allow) { $egAllow = @($alj3.egress_allow) } }
    } catch {}
    $okProc = @('DeepSeek Harness.exe','svchost.exe','node.exe','powershell.exe','pwsh.exe','cmd.exe','conhost.exe','explorer.exe','msedge.exe','chrome.exe','GitHubDesktop.exe','dsh-tools.exe')
    $procOf = @{}
    foreach ($mm in [regex]::Matches((netstat -ano | Out-String), '^\s*TCP\s+(\S+):(\d+)\s+(\S+):(\d+)\s+ESTABLISHED\s+(\d+)', 'Multiline')) {
      $rh = $mm.Groups[3].Value; $rp = [int]$mm.Groups[4].Value; $lp2 = [int]$mm.Groups[5].Value
      if ($rh -in @('127.0.0.1','[::1]')) { continue }
      if ($egAllow -contains $rh) { continue }
      if ($rp -in 80,443) { continue }          # 80/443 出站 = 模型与更新业务，正常
      if (-not $procOf.ContainsKey($lp2)) { $procOf[$lp2] = ''; try { $procOf[$lp2] = (Get-Process -Id $lp2 -EA Stop).ProcessName } catch {} }
      $pn = [string]$procOf[$lp2]
      if ($okProc -contains ($pn + '.exe') -or $okProc -contains $pn) { continue }
      $eg += ($rh + ':' + $rp + ' via ' + $pn + '(pid ' + $lp2 + ')')
    }
  } catch {}
  & $add 'A19' '出站面' ($eg.Count -eq 0) ($(if ($eg.Count) { '非标出站: ' + (($eg | Select-Object -Unique) -join ',') } else { '出站只有 443/80 与白名单进程（模型调用正常）' })) $false
  return $script:R.ToArray()
}
$rows = @(); $rows = @(Gate)

# ── 留痕（带 prev 链）──
function Record($rows, $verdict) {
  $prev = ''
  if (Test-Path $Audit) { try { $prev = (@(Get-Content $Audit | Select-Object -Last 1) | ConvertFrom-Json).sha } catch {} }
  $at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  $body = $rows | ConvertTo-Json -Compress
  $sha  = Sha16 ($at + '|' + $me + '|' + $mid + '|' + $Target + '|' + $prev + '|' + $body)
  [pscustomobject]@{ at=$at; user=$me; machine=$mid; target=$Target; verdict=$verdict; prev=$prev; sha=$sha; rows=$rows } |
    ConvertTo-Json -Depth 6 -Compress | Add-Content -LiteralPath $Audit -Encoding UTF8
  return $sha
}

$hardFail = @($rows | Where-Object { $_.硬 -and -not $_.ok })
$softFail = @($rows | Where-Object { -not $_.硬 -and -not $_.ok })
$allPass  = ($hardFail.Count -eq 0)

if ($Action -eq 'rebase') {
  # 显式重签内核基线：只有主动执行才会变，且留痕
  $kb = Join-Path $Ws '_iso\kernel-baseline.json'
  $obj = [ordered]@{ at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); by = $me; note = 'manual rebase' }
  foreach ($pair in @(@('ABCheck.ps1',(Join-Path $Ws 'ABCheck.ps1')), @('RestartGuard.ps1',(Join-Path $Ws 'RestartGuard.ps1')), @('dsh-tools.exe',(Join-Path $Desk 'dsh-tools.exe')))) {
    if (Test-Path $pair[1]) { $obj[$pair[0]] = (Get-FileHash $pair[1] -Algorithm SHA256).Hash.Substring(0,16) }
  }
  $obj | ConvertTo-Json | Set-Content -LiteralPath $kb -Encoding UTF8
  # 顺带重签文件内容基线
  $fbx = Join-Path $Ws '_iso\files-baseline.json'
  $fo = [ordered]@{ at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); by = $me }
  foreach ($pair2 in @(@('prompt-custom.json',(Join-Path $env:USERPROFILE '.dsh\prompt-custom.json')), @('admin_token',(Join-Path $env:USERPROFILE '.dsh\prompt-custom.admin_token')), @('plugin-index.js',(Join-Path $env:USERPROFILE '.dsh\local-plugins\dsh-prompt-custom\lib\index.js')), @('allowlist.json',(Join-Path $Ws '_iso\allowlist.json')), @('circleplan.owner',(Join-Path $env:USERPROFILE '.dsh\circleplan.owner')), @('cordis.patch.yml',(Join-Path $env:USERPROFILE '.dsh\profiles\desktop\cordis.patch.yml')), @('package.json',(Join-Path $env:USERPROFILE '.dsh\profiles\desktop\package.json')))) { if (Test-Path $pair2[1]) { $fo[$pair2[0]] = [pscustomobject]@{ sha=(Get-FileHash $pair2[1] -Algorithm SHA256).Hash; len=(Get-Item $pair2[1]).Length; at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } } }
  $fo | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $fbx -Encoding UTF8
  Record @([pscustomobject]@{ id='A17'; 项='内核 rebase'; ok=$true; 硬=$true; 详情=($obj['ABCheck.ps1'] + ' / ' + $obj['dsh-tools.exe']) }) 'rebase'
  Write-Host ('  内核基线已重签：' + (Get-Content $kb -Raw)) -ForegroundColor Green
  exit 0
}

if ($Action -eq 'who') {
  Write-Host ''
  Write-Host '=== NO AnyBody else · 主体画像 ===' -ForegroundColor Cyan
  Write-Host ('  用户     : ' + $idw.Name + '（SID ' + $idw.User.Value + '）')
  Write-Host ('  主人     : ' + $(if ($o) { $o.identity } else { '(未绑定)' }) + $(if ($o -and $o.identity -eq $me) { '  ← 就是当前主体' } else { '' }))
  Write-Host ('  机器指纹 : ' + $(if ($mid) { $mid } else { '(取不到)' }))
  Write-Host ('  会话     : ' + $idw.Name + ' ｜ 进程 ' + $PID + ' ｜ 会话ID ' + (Get-Process -Id $PID).SessionId)
  Write-Host ('  完整性   : ' + $intg)
  Write-Host ('  进程链   : ' + (Chain))
  Write-Host ('  审计文件 : ' + $Audit)
  Write-Host ''
  exit 0
}

if ($Action -in 'gate','full') {
  Write-Host ''
  Write-Host ('=== Check 原则 · 八项闸（target=' + $Target + '）===') -ForegroundColor Cyan
  Write-Host ''
  foreach ($r in $rows) {
    $tag = if ($r.ok) { 'PASS' } elseif ($r.硬) { 'FAIL' } else { 'WARN' }
    $c = if ($r.ok) { 'Green' } elseif ($r.硬) { 'Red' } else { 'Yellow' }
    Write-Host ('  [{0,-4}] {1} {2,-14} {3}' -f $tag, $r.id, $r.项, $r.详情) -ForegroundColor $c
  }
  $sha = Record $rows $(if ($allPass) { 'pass' } else { 'block' })
  Write-Host ''
  Write-Host ('  硬闸不过 ' + $hardFail.Count + ' 项 ｜ 软告警 ' + $softFail.Count + ' 项 ｜ 留痕 ' + $sha) -ForegroundColor $(if ($allPass) { 'Green' } else { 'Red' })
  Write-Host ('  结论: ' + $(if ($allPass) { '放行（NO AnyBody else 成立）' } else { '拒动 —— Check 原则：闸不过不做' })) -ForegroundColor $(if ($allPass) { 'Green' } else { 'Red' })
  Write-Host ''
  if ($Action -eq 'gate') { if ($allPass) { exit 0 } else { exit 3 } }
}

if ($Action -eq 'audit' -or $Action -eq 'full') {
  Write-Host '=== 审计链 ===' -ForegroundColor Cyan
  if (-not (Test-Path $Audit)) { Write-Host '  无记录' -ForegroundColor DarkGray }
  else {
    $lines = @(Get-Content $Audit)
    Write-Host ('  条数 ' + $lines.Count + ' ｜ 文件 ' + (Get-Item $Audit).Length + ' B')
    $bad = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
      $r = $null; try { $r = $lines[$i] | ConvertFrom-Json } catch { $bad++; continue }
      if ($i -gt 0) {
        $pr = $lines[$i-1] | ConvertFrom-Json
        if ($r.prev -ne $pr.sha) { $bad++ }
      }
    }
    Write-Host ('  链断裂 ' + $bad + ' 处 ｜ 最后一条 ' + (($lines[-1] | ConvertFrom-Json).at) + ' ' + (($lines[-1] | ConvertFrom-Json).verdict)) -ForegroundColor $(if ($bad -eq 0) { 'Green' } else { 'Red' })
  }
  Write-Host ''
}

if ($Action -eq 'full') { if ($allPass) { exit 0 } else { exit 3 } }
exit 0
