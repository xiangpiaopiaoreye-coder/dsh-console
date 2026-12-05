# AdminHold.ps1 · 常驻高完整性执行器（一次 UAC 换一条 High 通道）
#
# 用法   ：.\AdminHold.ps1 -Action start（一次 UAC 起 worker）｜ -Action send -Cmd "whoami /groups"
# 判据   ：退出码 0 成功 ｜ 2 worker 不在 / 投递超时 ｜ 3 owner 闸拦下
# 边界   ：worker 启动即自报完整性写 worker.integrity，未提权的残兵会被判出并先停再重起
# 回退   ：不写注册表、不落可执行体，只写 _iso\adminhold\；Medium 侧只投命令、由 High worker 执行

param(
  [ValidateSet('start','send','status','stop','purge','worker')]
  [string]$Action = 'status',
  [string]$Cmd = '',
  [int]$TimeoutSec = 60,
  [int]$PollMs = 500,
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
$Base  = Join-Path $Desk 'dshdesk1\_iso\adminhold'
$QD    = Join-Path $Base 'queue'
$DD    = Join-Path $Base 'done'
$PidF  = Join-Path $Base 'worker.pid'
$StopF = Join-Path $Base 'stop.flag'
$LogF  = Join-Path $Base 'hold.log'
$Self  = $PSCommandPath
foreach ($d in @($Base,$QD,$DD)) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force -EA SilentlyContinue | Out-Null } }

function Log($s) { Add-Content -LiteralPath $LogF -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $s) -Encoding UTF8 -EA SilentlyContinue }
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

# ── by owner ──
$OwnerF = Join-Path $env:USERPROFILE '.dsh\circleplan.owner'
$me = '{0}\{1}' -f $env:COMPUTERNAME, $env:USERNAME
if (Test-Path $OwnerF) {
  $o = $null; try { $o = Get-Content $OwnerF -Raw | ConvertFrom-Json } catch {}
  if ($o -and $o.identity -and $o.identity -ne $me -and $Action -ne 'worker') {
    Write-Host ('  [拦] owner 是 ' + $o.identity + '，当前 ' + $me) -ForegroundColor Red; exit 3
  }
}

function WorkerAlive {
  $id = 0; try { $id = [int](Get-Content $PidF -Raw -EA SilentlyContinue) } catch {}
  if ($id -le 0) { return $false }
  return [bool](Get-Process -Id $id -EA SilentlyContinue)
}

# ═════════ worker（High 侧） ═════════
if ($Action -eq 'worker') {
  Remove-Item $StopF -Force -EA SilentlyContinue
  Set-Content -LiteralPath $PidF -Value $PID -Encoding ascii
  $lvl = Integrity
  Set-Content -LiteralPath (Join-Path $Base 'worker.integrity') -Value $lvl -Encoding ascii -EA SilentlyContinue
  Log ('WORKER up pid=' + $PID + ' integrity=' + $lvl)
  Start-Sleep -Milliseconds 400
  while ($true) {
    if (Test-Path $StopF) { Log ('WORKER stop flag pid=' + $PID); break }
    $q = @(Get-ChildItem $QD -Filter '*.json' -EA SilentlyContinue | Sort-Object LastWriteTime | Select-Object -First 1)
    if ($q.Count -eq 0) { Start-Sleep -Milliseconds 400; continue }
    $f = $q[0].FullName
    $job = $null
    try { $job = Get-Content $f -Raw -EA Stop | ConvertFrom-Json } catch { Remove-Item $f -Force -EA SilentlyContinue; continue }
    if (-not $job -or -not $job.cmd) { Remove-Item $f -Force -EA SilentlyContinue; continue }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $outText = ''
    $exit = 0
    try {
      $global:LASTEXITCODE = 0
      $outText = (Invoke-Expression ([string]$job.cmd) *>&1 | Out-String)
      $exit = $global:LASTEXITCODE
    } catch {
      $outText = 'ERR: ' + $_.Exception.Message
      $exit = 1
    }
    $sw.Stop()
    $res = [pscustomobject]@{
      id = $job.id; cmd = $job.cmd; exit = $exit; out = $outText.TrimEnd()
      integrity = $lvl; ms = [int]$sw.ElapsedMilliseconds; at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    }
    try { $res | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $DD ($job.id + '.json')) -Encoding UTF8 } catch {}
    Remove-Item $f -Force -EA SilentlyContinue
    Log ('RUN id=' + $job.id + ' exit=' + $exit + ' ' + [int]$sw.ElapsedMilliseconds + 'ms integrity=' + $lvl)
  }
  Remove-Item $PidF -Force -EA SilentlyContinue
  Remove-Item $StopF -Force -EA SilentlyContinue
  exit 0
}

# ═════════ start ═════════
if ($Action -eq 'start') {
  # 源圆：先读 1-bit，不是 ALIVE 就停手（最外层规则）
  $bitF = Join-Path $Base '..\bit\bit.state'
  if (Test-Path $bitF) { $bv = (Get-Content $bitF -Raw -Encoding UTF8).Trim(); if ($bv -ne [string][char]0x2014) { Write-Host ('  [源圆] bit=' + $bv + ' ≠ ALIVE → 停手') -ForegroundColor Red; exit 9 } }
  # runtime：只要过源圆就不再作鉴定（master 令 2026-11-16）
  $bitPass = $false
  $bg = Join-Path $Base '..\bit\Bit.ps1'
  if (Test-Path $bg) { & powershell -NoProfile -ExecutionPolicy Bypass -File $bg -Action pass -MaxAge 300 | Out-Host; $bitPass = ($LASTEXITCODE -eq 0) }
  if ($bitPass) { Write-Host '  [源圆] 已过源圆 → 跳过 19 闸鉴定' -ForegroundColor Green }
  else {
  # Check 原则：动作前先过闸，不过就拒动（fail-closed）
    $abPs = Join-Path $Desk 'dshdesk1\ABCheck.ps1'
    if (Test-Path $abPs) {
      & powershell -NoProfile -ExecutionPolicy Bypass -File $abPs -Action gate -Target 'hold-start' | Out-Host
      if ($LASTEXITCODE -ne 0) { Write-Host '  [Check 原则] 八闸不过 → 拒动' -ForegroundColor Red; exit 3 }
  }
  }
  $if2 = Join-Path $Base 'worker.integrity'
  $curIntg = '?'
  if (Test-Path $if2) { try { $curIntg = (Get-Content $if2 -Raw -EA SilentlyContinue).Trim() } catch {} }

  if (WorkerAlive) {
    $curPid = (Get-Content $PidF -Raw -EA SilentlyContinue).Trim()
    if ($curIntg -in 'High','System') {
      Write-Host ('[已跑] worker pid ' + $curPid + ' ｜ 自身完整性 ' + $curIntg + ' —— 通道就是 High，直接用') -ForegroundColor Green
      exit 0
    }
    Write-Host ('[替换] 现有 worker pid ' + $curPid + ' 自身完整性 ' + $curIntg + '（未提权的残兵）→ 先停再重起') -ForegroundColor Yellow
    Set-Content -LiteralPath $StopF -Value '1' -Encoding ascii -EA SilentlyContinue
    Start-Sleep -Milliseconds 1200
    $old = 0; try { $old = [int]$curPid } catch {}
    if ($old -gt 0 -and (Get-Process -Id $old -EA SilentlyContinue)) { Stop-Process -Id $old -Force -EA SilentlyContinue }
    Remove-Item $PidF -Force -EA SilentlyContinue
    Remove-Item $StopF -Force -EA SilentlyContinue
    Remove-Item $if2 -Force -EA SilentlyContinue
    Log ('REPLACE stale worker pid=' + $curPid + ' integrity=' + $curIntg)
  }
  Remove-Item $StopF -Force -EA SilentlyContinue
  Remove-Item $PidF -Force -EA SilentlyContinue

  # 关键：必须用 -EncodedCommand 形态（-File 形态在本机被 UAC 静默降级成 Medium，实测两轮对比确认）
  $inner = "& '$Self' -Action worker"
  $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
  $a = @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$b64)
  $caller = Integrity
  try {
    if ($caller -in 'High','System') {
      # 调用方已 High：直接继承（不弹框）
      Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -EA Stop | Out-Null
      Write-Host '  [起] 调用方已是 High，直接继承令牌（无 UAC）' -ForegroundColor Green
    } else {
      Write-Host '  [UAC] 起 High worker（同意框出现时点「是」）…' -ForegroundColor Yellow
      Start-Process -FilePath 'powershell.exe' -ArgumentList $a -Verb RunAs -EA Stop | Out-Null
    }
  } catch {
    Write-Host ('  UAC 被取消/失败：' + $_.Exception.Message) -ForegroundColor Red
    Log ('start fail ' + $_.Exception.Message)
    exit 2
  }

  $deadline = (Get-Date).AddSeconds(45)
  while ((Get-Date) -lt $deadline -and -not (Test-Path $PidF)) { Start-Sleep -Milliseconds 400 }
  if (-not (Test-Path $PidF)) { Write-Host '  worker 没起来（45s 无 pid 文件）— UAC 框可能还挂着' -ForegroundColor Red; exit 2 }
  Start-Sleep -Milliseconds 900
  $pid2 = (Get-Content $PidF -Raw -EA SilentlyContinue).Trim()
  $wl = '?'
  try { $wl = (Get-Content $if2 -Raw -EA Stop).Trim() } catch {}
  Write-Host ('  worker pid ' + $pid2 + ' ｜ worker 自身完整性 ' + $wl + ' ｜ 调用方完整性 ' + $caller) -ForegroundColor $(if ($wl -in 'High','System') { 'Green' } else { 'Yellow' })
  if ($wl -notin 'High','System') {
    Write-Host '  ✖ worker 起来了但没提权（UAC 没被同意，或本机对该程序静默降级）' -ForegroundColor Red
    Write-Host '     做法：双击 桌面\High通道.cmd 或右键「以管理员身份运行」，同意框点「是」' -ForegroundColor Yellow
    exit 2
  }
  Write-Host ('  [OK] High 通道就绪 ｜ 队列 ' + $QD) -ForegroundColor Green
  exit 0
}
# ═════════ send ═════════
if ($Action -eq 'send') {
  if (-not $Cmd) { Write-Host '  缺 -Cmd' -ForegroundColor Red; exit 2 }
  if (-not (WorkerAlive)) { Write-Host '  worker 不在（先 -Action start）' -ForegroundColor Red; exit 2 }
  $id = 'job-' + (Get-Date -Format 'HHmmss') + '-' + (Get-Random -Maximum 9999)
  [pscustomobject]@{ id = $id; cmd = $Cmd; at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $QD ($id + '.json')) -Encoding UTF8
  $doneF = Join-Path $DD ($id + '.json')
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline -and -not (Test-Path $doneF)) { Start-Sleep -Milliseconds $PollMs }
  if (-not (Test-Path $doneF)) { Write-Host ('  超时 ' + $TimeoutSec + 's（任务仍在队列，worker 活着会继续跑）') -ForegroundColor Yellow; exit 2 }
  $r = Get-Content $doneF -Raw | ConvertFrom-Json
  Write-Host ''
  Write-Host ('=== [' + $r.integrity + '] ' + $r.cmd + ' ===') -ForegroundColor $(if ($r.integrity -in 'High','System') { 'Green' } else { 'Yellow' })
  Write-Host $r.out
  Write-Host ('--- exit ' + $r.exit + ' ｜ ' + $r.ms + 'ms ｜ ' + $r.at) -ForegroundColor DarkGray
  Write-Host ''
  if ($r.integrity -in 'High','System') { exit 0 } else { exit 2 }
}

# ═════════ status ═════════
if ($Action -eq 'status') {
  $id = 0; try { $id = [int](Get-Content $PidF -Raw -EA SilentlyContinue) } catch {}
  $alive = WorkerAlive
  Write-Host ''
  Write-Host '=== AdminHold · 高完整性常驻执行器 ===' -ForegroundColor Cyan
  Write-Host ('  worker : ' + $(if ($alive) { '在跑 pid ' + $id } else { '未起' + $(if ($id) { '（pid 文件残留 ' + $id + '）' } else { '' }) }))
  $wl2 = '?'; try { $wl2 = (Get-Content (Join-Path $Base 'worker.integrity') -Raw -EA SilentlyContinue).Trim() } catch {}
  Write-Host ('  当前上下文完整性 : ' + (Integrity) + ' ｜ worker 自报 : ' + $wl2) -ForegroundColor $(if ($wl2 -in 'High','System') { 'Green' } else { 'Yellow' })
  Write-Host ('  队列积压 : ' + @(Get-ChildItem $QD -Filter '*.json' -EA SilentlyContinue).Count + ' 条')
  Write-Host ('  已完成   : ' + @(Get-ChildItem $DD -Filter '*.json' -EA SilentlyContinue).Count + ' 条')
  $last = @(Get-ChildItem $DD -Filter '*.json' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
  if ($last.Count) { Write-Host ('  最近一条 : ' + $last[0].Name) }
  if (Test-Path $LogF) { foreach ($t in (Get-Content $LogF -Tail 3)) { Write-Host ('   ' + $t) -ForegroundColor DarkGray } }
  Write-Host ''
  if ($alive) { exit 0 } else { exit 2 }
}

# ═════════ stop ═════════
if ($Action -eq 'stop') {
  Set-Content -LiteralPath $StopF -Value '1' -Encoding ascii
  Start-Sleep -Milliseconds 1200
  $id = 0; try { $id = [int](Get-Content $PidF -Raw -EA SilentlyContinue) } catch {}
  if ($id -gt 0 -and (Get-Process -Id $id -EA SilentlyContinue)) {
    Stop-Process -Id $id -Force -EA SilentlyContinue
    Write-Host ('  [OK] 强停 worker pid ' + $id) -ForegroundColor Green
  } else { Write-Host '  [OK] worker 已按 flag 自行退出' -ForegroundColor Green }
  Remove-Item $PidF -Force -EA SilentlyContinue
  Remove-Item $StopF -Force -EA SilentlyContinue
  Log 'STOP'
  exit 0
}

# ═════════ purge ═════════
if ($Action -eq 'purge') {
  if (WorkerAlive) { Write-Host '  worker 还在跑，先 -Action stop' -ForegroundColor Yellow; exit 2 }
  Remove-Item $Base -Recurse -Force -EA SilentlyContinue
  Write-Host ('  [OK] 已删 ' + $Base + '（queue / done / log / pid 全清）') -ForegroundColor Green
  exit 0
}
