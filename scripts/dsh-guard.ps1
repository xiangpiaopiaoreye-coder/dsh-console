#requires -version 5.1
<#
  DSH Guard - backup / check / fix / launch / emergency
  Actions: backup | check | fix | launch | emergency-off | emergency-on | status
  All logic is ASCII so it runs under Windows PowerShell 5.1 with no BOM issues.
#>
[CmdletBinding()]
param(
  [ValidateSet('backup','check','fix','launch','emergency-off','emergency-on','status')]
  [string]$Action = 'status',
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
$Desktop  = [Environment]::GetFolderPath('Desktop')
$Health   = $null
foreach ($__h in @(
    (Join-Path $Desktop 'dsh-health'),
    (Join-Path $Desktop '_归档\桌面归档-20261121\dsh小件\dsh-health'),
    (Join-Path $Desktop '旧记录\前记录记录\dsh\工具\dsh-health'),
    (Join-Path $PSScriptRoot 'dsh-health')
  )) { if (Test-Path -LiteralPath $__h) { $Health = $__h; break } }
if (-not $Health) { $Health = Join-Path $Desktop 'dsh-health' }
$DshHome  = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
$Cfg      = Join-Path $DshHome 'prompt-custom.json'
$WsJson   = Join-Path $DshHome 'storages\workspace.json'
$ProfileDir = Join-Path $DshHome 'profiles\desktop'
$BackupRoot = Join-Path $Health 'backups'
$LogFile  = Join-Path $Health 'guard.log'
$Stamp    = Get-Date -Format 'yyyyMMdd-HHmmss'

function Say($t, $c = 'Gray') { Write-Host $t -ForegroundColor $c }
function Log($t) {
  try {
    if (-not (Test-Path $Health)) { New-Item -ItemType Directory -Force -Path $Health | Out-Null }
    Add-Content -Path $LogFile -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $t) -Encoding UTF8
  } catch { }
}

function Get-HarnessProcesses {
  @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like '*DeepSeek*Harness*' })
}

function Get-ListeningPorts {
  try {
    $lines = netstat -ano | Select-String 'LISTENING' | ForEach-Object { $_.Line.Trim() }
    $ports = @()
    foreach ($l in $lines) {
      if ($l -match '127\.0\.0\.1:(\d{4,5})\s') { $ports += [int]$Matches[1] }
    }
    $ports | Sort-Object -Unique
  } catch { @() }
}

function Do-Backup([string]$Tag) {
  if (-not (Test-Path $BackupRoot)) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
  $dir = Join-Path $BackupRoot ("$Stamp-$Tag")
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $map = @(
    @{ s = $Cfg;                          d = 'prompt-custom.json' },
    @{ s = $WsJson;                       d = 'workspace.json' },
    @{ s = (Join-Path $ProfileDir 'package.json');      d = 'profile-package.json' },
    @{ s = (Join-Path $ProfileDir 'cordis.patch.yml');  d = 'cordis.patch.yml' },
    @{ s = (Join-Path $ProfileDir 'cordis.yml');        d = 'cordis.yml' }
  )
  $ok = 0
  foreach ($m in $map) {
    if (Test-Path -LiteralPath $m.s) {
      try { Copy-Item -LiteralPath $m.s -Destination (Join-Path $dir $m.d) -Force -ErrorAction Stop; $ok++ } catch { }
    }
  }
  Say ("  [ok] backup written: $dir  ($ok files)") 'Green'
  Log "backup -> $dir ($ok files)"
  return $dir
}

function Show-Status {
  Say "`n=== STATUS ===" 'Cyan'
  $procs = Get-HarnessProcesses
  Say ("  harness processes : " + $procs.Count)
  if ($procs.Count) { Say ("  pids              : " + (($procs | ForEach-Object { $_.Id }) -join ', ')) }
  $ports = Get-ListeningPorts
  Say ("  listening(local)  : " + (($ports | Select-Object -First 6) -join ', '))

  if (Test-Path $Cfg) {
    $size = (Get-Item $Cfg).Length
    Say ("  prompt-custom.json: $size bytes, mtime " + (Get-Item $Cfg).LastWriteTime.ToString('MM-dd HH:mm:ss'))
    try {
      $j = Get-Content $Cfg -Raw -Encoding UTF8 | ConvertFrom-Json
      $len = $j.text.Length
      $cards = @($j.cards).Count
      $bad = $j.text.Contains('every other reply must have')
      Say ("    enabled=" + $j.enabled + " mode=" + $j.mode + " text=" + $len + " cards=" + $cards)
      if ($bad) { Say "    [WARN] forbidden prefix clause is BACK in text" 'Red' } else { Say "    prefix clause: absent" 'Green' }
      if (Test-Path $WsJson) {
        $wsSize = (Get-Item $WsJson).Length
        Say ("    workspace.json: $wsSize bytes, mtime " + (Get-Item $WsJson).LastWriteTime.ToString('MM-dd HH:mm:ss'))
      }
    } catch {
      Say ("    [BAD] JSON parse failed: " + $_.Exception.Message) 'Red'
    }
  } else {
    Say "  [BAD] prompt-custom.json missing" 'Red'
  }

  $bk = @()
  $latestName = 'none'
  if (Test-Path $BackupRoot) {
    $bk = @(Get-ChildItem $BackupRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    if ($bk.Count -gt 0) { $latestName = $bk[0].Name }
    Say ("  guard backups     : " + $bk.Count + " (latest: " + $latestName + ")")
  }
  Say ""
}

function Do-Check {
  Say "`n=== CHECK ===" 'Cyan'
  $script = Join-Path $Health 'dsh-health.ps1'
  if (-not (Test-Path $script)) {
    Say "  [BAD] dsh-health.ps1 not found: $script" 'Red'
    Log 'check failed: health script missing'
    return 1
  }
  & powershell -NoProfile -ExecutionPolicy Bypass -File $script
  $code = $LASTEXITCODE
  if ($code -eq 0) { Say "  [ok] health check clean" 'Green' } else { Say "  [warn] health check reported $code" 'Yellow' }
  Log "check -> exit $code"
  return $code
}

function Do-Fix {
  Say "`n=== FIX ===" 'Cyan'
  $procs = Get-HarnessProcesses
  if ($procs.Count -gt 0) {
    Say ("  [STOP] harness is running (" + $procs.Count + " processes). Close it first.") 'Red'
    Log "fix aborted: harness running ($($procs.Count))"
    return 2
  }
  $b = Do-Backup 'before-fix'
  $script = Join-Path $Health 'dsh-health.ps1'
  if (-not (Test-Path $script)) { Say "  [BAD] health script missing" 'Red'; return 1 }
  & powershell -NoProfile -ExecutionPolicy Bypass -File $script -Fix -Deep
  $code = $LASTEXITCODE
  Say ("  fix finished, exit code $code") 'Yellow'
  Say ("  rollback files are in: $b") 'Gray'
  Log "fix -> exit $code, backup $b"
  return $code
}

function Find-Launcher {
  $cands = @(
    (Join-Path $Desktop 'DeepSeek Harness.lnk'),
    (Join-Path $env:USERPROFILE 'OneDrive\Desktop\DeepSeek Harness.lnk'),
    (Join-Path $env:PUBLIC 'Desktop\DeepSeek Harness.lnk'),
    (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\DeepSeek Harness.lnk'),
    (Join-Path $env:USERPROFILE 'project\.ddsh\DeepSeek Harness.exe'),
    (Join-Path $env:USERPROFILE 'Project\.ddsh\DeepSeek Harness.exe'),
    'D:\project\.ddsh\DeepSeek Harness.exe',
    (Join-Path $Desktop 'dshdesk1\.ddsh\DeepSeek Harness.exe')
  )
  foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
  try {
    $__lp = Get-Process 'DeepSeek Harness' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($__lp -and $__lp.Path -and (Test-Path -LiteralPath $__lp.Path)) { return $__lp.Path }
  } catch { }
  return $null
}

function Do-Launch {
  Say "`n=== LAUNCH ===" 'Cyan'
  $procs = Get-HarnessProcesses
  if ($procs.Count -gt 0) {
    Say ("  [warn] harness processes already running: " + $procs.Count + " (1 instance uses several processes)") 'Yellow'
    Say "  Open a second instance and ports may collide." 'Yellow'
    return 3
  }
  $b = Do-Backup 'before-launch'
  $code = Do-Check
  if ($code -ne 0) {
    Say "  [warn] health check flagged issues; launch anyway only if you accept the risk." 'Yellow'
  }
  $lnk = Find-Launcher
  if (-not $lnk) { Say "  [BAD] launcher shortcut not found in known locations" 'Red'; Log 'launch failed: no shortcut'; return 4 }
  Say ("  starting: $lnk") 'Gray'
  Start-Process -FilePath $lnk
  Start-Sleep -Seconds 6
  $after = Get-HarnessProcesses
  if ($after.Count -eq 0) {
    Say "  [BAD] no process after 6s. Run option 3 (fix) or restore the emergency step." 'Red'
    Log 'launch failed: process did not start'
    return 5
  }
  $ports = Get-ListeningPorts
  Say ("  [ok] started, processes=" + $after.Count + " ports=" + (($ports | Select-Object -First 4) -join ',')) 'Green'
  Say ("  backup of this launch: $b") 'Gray'
  Log ("launch ok, procs=$($after.Count), ports=" + (($ports | Select-Object -First 4) -join ','))
  return 0
}

function Do-EmergencyOff {
  Say "`n=== EMERGENCY: disable custom prompt ===" 'Cyan'
  if (-not (Test-Path $Cfg)) { Say "  [info] prompt-custom.json already absent" 'Yellow'; return 0 }
  $b = Do-Backup 'before-emergency'
  $target = $Cfg + '.disabled'
  try {
    if (Test-Path $target) { Remove-Item $target -Force }
    Rename-Item -LiteralPath $Cfg -NewName (Split-Path $target -Leaf) -ErrorAction Stop
    Say "  [ok] renamed to prompt-custom.json.disabled - harness will fall back to default persona" 'Green'
    Say "  restore later with option 6" 'Gray'
    Log "emergency-off done, backup $b"
    return 0
  } catch {
    Say ("  [BAD] " + $_.Exception.Message) 'Red'
    Log ("emergency-off failed: " + $_.Exception.Message)
    return 1
  }
}

function Do-EmergencyOn {
  Say "`n=== EMERGENCY: restore custom prompt ===" 'Cyan'
  $src = $Cfg + '.disabled'
  if (-not (Test-Path $src)) { Say "  [info] nothing to restore (no .disabled file)" 'Yellow'; return 0 }
  try {
    if (Test-Path $Cfg) { Copy-Item $Cfg ($Cfg + '.bak-' + $Stamp) -Force }
    Move-Item -LiteralPath $src -Destination $Cfg -Force -ErrorAction Stop
    Say "  [ok] restored prompt-custom.json" 'Green'
    Log 'emergency-on done'
    return 0
  } catch {
    Say ("  [BAD] " + $_.Exception.Message) 'Red'
    Log ("emergency-on failed: " + $_.Exception.Message)
    return 1
  }
}

switch ($Action) {
  'status'         { Show-Status; exit 0 }
  'backup'         { $null = Do-Backup 'manual'; exit 0 }
  'check'          { exit (Do-Check) }
  'fix'            { exit (Do-Fix) }
  'launch'         { exit (Do-Launch) }
  'emergency-off'  { exit (Do-EmergencyOff) }
  'emergency-on'   { exit (Do-EmergencyOn) }
}
