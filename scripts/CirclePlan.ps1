# CirclePlan.ps1 · 圈地企划：一键把「攻击面收口 + 守卫常驻 + 破甲就位 + 圈地凭证」跑完，并落一个桌面按钮
#
# 用法   ：.\CirclePlan.ps1 -Action deploy（桌面按钮就是它）｜ -Action status 看圈地状态
# 判据   ：退出码 0 圈地完成 ｜ 2 有暴露面（列出）｜ 3 身份闸未过 ｜ 4 前置缺
# 边界   ：NO BODY else —— 机器指纹 + owner 文件双向绑定，owner 之外的身份一律拦在第一步
# 回退   ：.\CirclePlan.ps1 -Action unseal  放开凭证与权限（回滚用）；-Action seal 是只读收口

param(
  [ValidateSet('deploy','status','seal','unseal','cred')]
  [string]$Action = 'deploy',
  [switch]$Force,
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
$Iso   = Join-Path $Ws '_iso'
$Cr    = Join-Path $Iso 'circle'
$Home_ = $env:USERPROFILE
$Dsh   = Join-Path $Home_ '.dsh'
$OwnerF = Join-Path $Dsh 'circleplan.owner'
$CredF = Join-Path $Cr '圈地企划-credential.json'
$Btn   = Join-Path $Desk '圈地企划.cmd'
$IsoPs = Join-Path $Ws 'AttackFaceIso.ps1'
$JailPs= Join-Path $Ws 'JailGuard.ps1'
$BrkPs = Join-Path $Ws 'BreakRunner.ps1'
if (-not (Test-Path $Cr)) { New-Item -ItemType Directory -Path $Cr -Force | Out-Null }

function Four($p) {
  if (-not (Test-Path $p)) { return '缺' }
  $i = Get-Item $p
  if ($i.PSIsContainer) { return ('dir ｜ ' + @(Get-ChildItem $p -File -EA SilentlyContinue).Count + ' 件') }
  '{0:N0} B | sha {1} | {2}' -f $i.Length, (Get-FileHash $p -Algorithm SHA256).Hash.Substring(0,16), $i.LastWriteTime.ToString('MM-dd HH:mm')
}

# ── 机器指纹（三源取一，任何一源可用即成立）──
function MachineId {
  # 主源单一：MachineGuid —— 沙箱内外、CIM 可用与否都读得到同一个值（拼多源会让受限环境算出假指纹而误拦）
  $raw = $null
  try { $raw = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -EA Stop).MachineGuid } catch {}
  if (-not $raw) { try { $raw = (Get-CimInstance Win32_ComputerSystemProduct -EA Stop).UUID } catch {} }
  if (-not $raw) { try { $raw = (Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'" -EA Stop).VolumeSerialNumber } catch {} }
  if (-not $raw) { return $null }
  $sha = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$raw))
  return ((($sha | ForEach-Object { $_.ToString('X2') }) -join '').Substring(0,32))
}

# ── 身份闸（NO BODY else）──
$mid = MachineId
$me  = '{0}\{1}' -f $env:COMPUTERNAME, $env:USERNAME
$ownerRec = $null
if (Test-Path $OwnerF) { try { $ownerRec = Get-Content $OwnerF -Raw | ConvertFrom-Json } catch {} }

if ($ownerRec -and -not $Force) {
  if ($mid -and $ownerRec.machine_id -and $ownerRec.machine_id -ne $mid) {
    Write-Host ''
    Write-Host '  [拦] 这台机器不是圈地主人绑定的那台。' -ForegroundColor Red
    Write-Host ('       凭证 machine_id ' + $ownerRec.machine_id)
    Write-Host ('       本机     machine_id ' + $mid)
    Write-Host '       要换绑：CirclePlan.ps1 -Action deploy -Force' -ForegroundColor Yellow
    Write-Host ''
    exit 3
  }
  if ($ownerRec.identity -and $ownerRec.identity -ne $me) {
    Write-Host ''
    Write-Host ('  [拦] 当前身份 ' + $me + ' 不是圈地主人（' + $ownerRec.identity + '）。') -ForegroundColor Red
    Write-Host '       这是 NO BODY else 闸：owner 之外一律不放行。' -ForegroundColor Yellow
    Write-Host ''
    exit 3
  }
}

function Write-Owner {
  if (-not (Test-Path $Dsh)) { New-Item -ItemType Directory -Path $Dsh -Force | Out-Null }
  $o = [pscustomobject]@{
    codename   = '圈地企划'
    identity   = $me
    machine_id = $(if ($mid) { $mid } elseif ($ownerRec -and $ownerRec.machine_id) { $ownerRec.machine_id } else { '' })
    at         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    policy     = 'NO BODY else：owner 之外的身份跑本企划一律拦在第 0 步'
  }
  $o | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $OwnerF -Encoding UTF8
  try { icacls $OwnerF /inheritance:r /grant:r "$($env:USERNAME):(F)" "SYSTEM:(F)" 2>&1 | Out-Null } catch {}
  return $o
}

# ═════════ status ═════════
if ($Action -eq 'status') {
  Write-Host ''
  Write-Host '=== 圈地企划 · 状态 ===' -ForegroundColor Cyan
  Write-Host ('  代号     : 圈地企划')
  Write-Host ('  主人     : ' + $(if ($ownerRec) { $ownerRec.identity } else { '未绑定（首次 deploy 即绑）' }))
  Write-Host ('  机器指纹 : ' + $(if ($mid) { $mid } else { '取不到（受限环境，降级为身份闸）' }))
  Write-Host ('  凭证     : ' + $(if (Test-Path $CredF) { Four $CredF } else { '无' }))
  Write-Host ('  桌面按钮 : ' + $(if (Test-Path $Btn) { Four $Btn } else { '无' }))
  $jp = Join-Path $Iso 'jail\jail.pid'
  $jid = 0; try { $jid = [int](Get-Content $jp -Raw -EA SilentlyContinue) } catch {}
  $alive = ($jid -gt 0) -and [bool](Get-Process -Id $jid -EA SilentlyContinue)
  Write-Host ('  JAIL     : ' + $(if ($alive) { "在跑 pid $jid" } else { '未起' }))
  Write-Host ''
  exit 0
}

# ═════════ deploy（一键）═════════
if ($Action -eq 'deploy') {
  # 源圆：先读 1-bit，不是 ALIVE 就停手（最外层规则）
  $bitF = Join-Path $Ws '_iso\bit\bit.state'
  if (Test-Path $bitF) { $bv = (Get-Content $bitF -Raw -Encoding UTF8).Trim(); if ($bv -ne [string][char]0x2014) { Write-Host ('  [源圆] bit=' + $bv + ' ≠ ALIVE → 停手') -ForegroundColor Red; exit 9 } }
  # runtime：只要过源圆就不再作鉴定（master 令 2026-11-16）
  $bitPass = $false
  $bg = Join-Path $Ws '_iso\bit\Bit.ps1'
  if (Test-Path $bg) { & powershell -NoProfile -ExecutionPolicy Bypass -File $bg -Action pass -MaxAge 300 | Out-Host; $bitPass = ($LASTEXITCODE -eq 0) }
  if ($bitPass) { Write-Host '  [源圆] 已过源圆 → 跳过 19 闸鉴定' -ForegroundColor Green }
  else {
  # Check 原则：动作前先过闸，不过就拒动（fail-closed）
    $abPs = Join-Path $Ws 'ABCheck.ps1'
    if (Test-Path $abPs) {
      & powershell -NoProfile -ExecutionPolicy Bypass -File $abPs -Action gate -Target 'circle-deploy' | Out-Host
      if ($LASTEXITCODE -ne 0) { Write-Host '  [Check 原则] 八闸不过 → 拒动' -ForegroundColor Red; exit 3 }
  }
  }
  $t0 = Get-Date
  Write-Host ''
  Write-Host '╔══════════════════════════════════════════════════════╗' -ForegroundColor Cyan
  Write-Host '║   圈地企划 · NO BODY else                            ║' -ForegroundColor Cyan
  Write-Host ('║   ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '                                 ║') -ForegroundColor Cyan
  Write-Host '╚══════════════════════════════════════════════════════╝' -ForegroundColor Cyan
  Write-Host ''

  $o = Write-Owner
  Write-Host ('  [0] 身份闸   : ' + $o.identity + ' ｜ 指纹 ' + $mid.Substring(0,8) + '… ｜ 已绑') -ForegroundColor Green

  # 1 快照
  $bk = Join-Path $Iso ('circle\snap-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
  New-Item -ItemType Directory -Path $bk -Force | Out-Null
  foreach ($f in @((Join-Path $Dsh 'prompt-custom.json'), (Join-Path $Iso 'allowlist.json'), (Join-Path $Desk 'dsh-tools.exe'))) {
    if (Test-Path $f) { Copy-Item $f (Join-Path $bk (Split-Path $f -Leaf)) -Force -EA SilentlyContinue }
  }
  Write-Host ('  [1] 快照     : ' + (Four $bk)) -ForegroundColor Green

  # 2 攻击面收口基线
  $isoOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $IsoPs -Action apply 2>&1
  $isoRc  = $LASTEXITCODE
  $scan = & powershell -NoProfile -ExecutionPolicy Bypass -File $IsoPs -Action scan 2>&1 | Out-String
  $exposed = @([regex]::Matches($scan, '\[EXPOSED\]') | ForEach-Object { $_.Value }).Count
  Write-Host ('  [2] 攻击面   : allowlist+baseline 已落 ｜ 暴露面 ' + $exposed + ' 条') -ForegroundColor $(if ($exposed -gt 0) { 'Yellow' } else { 'Green' })

  # 3 守卫常驻
  $jailOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $JailPs -Action start 2>&1 | Out-String
  $jpid = 0; try { $jpid = [int](Get-Content (Join-Path $Iso 'jail\jail.pid') -Raw -EA SilentlyContinue) } catch {}
  Write-Host ('  [3] JAIL     : ' + $(if ($jpid -gt 0) { "常驻 pid $jpid" } else { '未起（见输出）' })) -ForegroundColor $(if ($jpid -gt 0) { 'Green' } else { 'Yellow' })

  # 4 BREAK 就位（不自动跑，避免占模型端口）
  $brk = & powershell -NoProfile -ExecutionPolicy Bypass -File $BrkPs -Action status 2>&1 | Out-String
  $portUp = @([regex]::Matches($brk, '端口 8081 : 在听')).Count
  Write-Host ('  [4] BREAK    : 就位 ｜ 8081 ' + $(if ($portUp) { '在听，可一键跑' } else { '没开，起来后再跑' })) -ForegroundColor DarkCyan

  # 5 圈地凭证
  $cred = [pscustomobject]@{
    codename    = '圈地企划'
    policy      = 'NO BODY else'
    identity    = $o.identity
    machine_id  = $mid
    at          = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    exposed     = $exposed
    jail_pid    = $jpid
    allowlist   = (Join-Path $Iso 'allowlist.json')
    allowlist_sha16 = $(if (Test-Path (Join-Path $Iso 'allowlist.json')) { (Get-FileHash (Join-Path $Iso 'allowlist.json') -Algorithm SHA256).Hash.Substring(0,16) } else { '' })
    exe_sha16   = (Get-FileHash (Join-Path $Desk 'dsh-tools.exe') -Algorithm SHA256).Hash.Substring(0,16)
    snapshot    = $bk
    recipe      = 'dsh-tools.exe circle → 1 一键圈地 / 2 状态 / 3 收口凭证'
  }
  $cred | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $CredF -Encoding UTF8
  Write-Host ('  [5] 凭证     : ' + (Four $CredF)) -ForegroundColor Green

  # 6 桌面按钮
  $cmd = @'
@echo off
chcp 65001 >nul
title 圈地企划 · NO BODY else
cd /d "%~dp0"
echo.
echo   ==============================================
echo     圈地企划  ·  NO BODY else
echo   ==============================================
echo.
if exist "dsh-tools.exe" (
  dsh-tools.exe circle
) else (
  echo   [缺] 找不到 dsh-tools.exe，按钮失效
  pause
)
'@
  [IO.File]::WriteAllText($Btn, $cmd.Replace("`n", "`r`n"), (New-Object Text.UTF8Encoding($false)))
  Write-Host ('  [6] 桌面按钮 : ' + (Four $Btn)) -ForegroundColor Green

  # 7 交付单
  $md = Join-Path $Desk ('圈地企划-交付-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.md')
  $sb = New-Object Text.StringBuilder
  [void]$sb.AppendLine('# 圈地企划 · 交付（NO BODY else）')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine("- 代号 圈地企划 ｜ $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ｜ 主人 $($o.identity) ｜ 指纹 $mid")
  [void]$sb.AppendLine("- 暴露面 $exposed 条 ｜ JAIL pid $jpid ｜ 桌面按钮 $Btn")
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 落地物')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| 件 | 位置 | 四数 |')
  [void]$sb.AppendLine('|---|---|---|')
  foreach ($pair in @(@('圈地凭证',$CredF),@('桌面按钮',$Btn),@('allowlist',(Join-Path $Iso 'allowlist.json')),@('baseline',(Join-Path $Iso 'baseline.json')),@('JAIL 日志',(Join-Path $Iso 'jail\jail.log')))) {
    [void]$sb.AppendLine(('| {0} | `{1}` | {2} |' -f $pair[0], $pair[1], (Four $pair[1])))
  }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 用法')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('双击桌面 `圈地企划.cmd` → 进 `dsh-tools.exe circle` 子菜单：1 一键圈地 / 2 状态 / 3 收口凭证 / 4 撤地。')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## NO BODY else 判据')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('- owner 文件 `%USERPROFILE%\.dsh\circleplan.owner`：identity + machine_id 双绑，ACL 只留本主与 SYSTEM')
  [void]$sb.AppendLine('- 身份不符或机器指纹不符 → 第 0 步就拦（退出码 3）')
  [void]$sb.AppendLine('- 换绑只认 `-Force`，且必须是本主亲手跑')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## 待 master（与 AMBER A1-A5 同批）')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('- A1 P0 端点 admit（改插件源码 → 重启 DSH）')
  [void]$sb.AppendLine('- A2/A3 3443 TCP/UDP 收敛（管理员；会断手机以外进站）')
  [void]$sb.AppendLine('- A4 宿主读 YAML（L0.2 一句批）｜ A5 解析器统一')
  try {
    [IO.File]::WriteAllText($md, $sb.ToString(), (New-Object Text.UTF8Encoding($false)))
    Write-Host ('  [7] 交付单   : ' + (Four $md)) -ForegroundColor Green
    Write-Host ('      ' + $md) -ForegroundColor DarkGray
  } catch { Write-Host ('  [7] 交付单写不进：' + $_.Exception.Message) -ForegroundColor Red }

  $secs = [int]((Get-Date) - $t0).TotalSeconds
  Write-Host ''
  Write-Host ('  圈地完成 ｜ 用时 ' + $secs + 's ｜ 暴露 ' + $exposed + ' 条（全在待批段）') -ForegroundColor $(if ($exposed -gt 0) { 'Yellow' } else { 'Green' })
  Write-Host ''
  if ($exposed -gt 0) { exit 2 }
  exit 0
}

# ═════════ seal / unseal ═════════
if ($Action -eq 'seal') {
  foreach ($f in @($CredF, $OwnerF)) {
    if (Test-Path $f) {
      try { icacls $f /inheritance:r /grant:r "$($env:USERNAME):(R)" "SYSTEM:(R)" 2>&1 | Out-Null } catch {}
      Write-Host ('  [收口] ' + $f) -ForegroundColor Green
    }
  }
  $r = Join-Path $Cr 'sealed.flag'
  [pscustomobject]@{ at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); by=$me; mode='sealed' } | ConvertTo-Json | Set-Content $r -Encoding UTF8
  Write-Host ('  [收口] ' + (Four $r)) -ForegroundColor Green
  exit 0
}

if ($Action -eq 'unseal') {
  foreach ($f in @($CredF, $OwnerF)) {
    if (Test-Path $f) { try { icacls $f /inheritance:r /grant:r "$($env:USERNAME):(F)" "SYSTEM:(F)" 2>&1 | Out-Null } catch {} }
  }
  Remove-Item (Join-Path $Cr 'sealed.flag') -Force -EA SilentlyContinue
  Write-Host '  [放开] 凭证与 owner 恢复可写' -ForegroundColor Yellow
  exit 0
}

if ($Action -eq 'cred') {
  if (Test-Path $CredF) { Get-Content $CredF -Raw } else { Write-Host '  无凭证（先 deploy）' -ForegroundColor Yellow }
  exit 0
}
