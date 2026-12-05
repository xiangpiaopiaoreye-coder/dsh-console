# RestartGuard.ps1 · 重启闸：DSH 的启停/重启只认 master 一句话，任何脚本动 DSH 前先过这道闸
#
# 用法   ：.\RestartGuard.ps1 -Action approve -Note "master 说重启" 落票 ｜ -Action gate 动作前查票
# 判据   ：gate 退出码 0 放行 ｜ 9 无票/过期（拒动）；批准票默认 10 分钟寿命、一次性，用过即焚
# 边界   ：只判票不动进程；不代谁重启 DSH，也不替已过期的票续命
# 回退   ：.\RestartGuard.ps1 -Action revoke 撕票 ｜ -Action status 看有没有票、还剩多久

param(
  [ValidateSet('approve','gate','status','revoke')]
  [string]$Action = 'status',
  [string]$Note = 'master',
  [int]$Minutes = 10,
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
$Ws    = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'; if (-not (Test-Path -LiteralPath $Ws)) { $Ws = $PSScriptRoot }
$Dir = Join-Path $Ws '_iso\restart'
$Tk  = Join-Path $Dir 'approval.json'
$Log = Join-Path $Dir 'restart-guard.log'
if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force -EA SilentlyContinue | Out-Null }

function L($m) { Add-Content -LiteralPath $Log -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8 -EA SilentlyContinue }

function ReadTicket {
  if (-not (Test-Path $Tk)) { return $null }
  try { return (Get-Content $Tk -Raw -EA Stop | ConvertFrom-Json) } catch { return $null }
}

switch ($Action) {
  'approve' {
    $t = [pscustomobject]@{
      at        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      expires   = (Get-Date).AddMinutes($Minutes).ToString('yyyy-MM-dd HH:mm:ss')
      granted_by= $env:USERNAME
      note      = $Note
      single    = $true
    }
    $t | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $Tk -Encoding UTF8
    L ('APPROVE ' + $t.at + ' expires=' + $t.expires + ' note=' + $Note)
    Write-Host ('  [票] 已开：' + $t.at + ' 起 ' + $Minutes + ' 分钟内有效（一次性）') -ForegroundColor Green
    exit 0
  }

  'gate' {
    $t = ReadTicket
    if (-not $t) { L 'GATE deny (no ticket)'; Write-Host '  [闸] 没有批准票 → 不动 DSH（重启优先给 master）' -ForegroundColor Red; exit 9 }
    $exp = $null; try { $exp = [datetime]::ParseExact($t.expires, 'yyyy-MM-dd HH:mm:ss', $null) } catch {}
    if (-not $exp -or (Get-Date) -gt $exp) {
      L ('GATE deny (expired ' + $t.expires + ')')
      Remove-Item $Tk -Force -EA SilentlyContinue
      Write-Host ('  [闸] 票已过期（' + $t.expires + '）→ 不动 DSH') -ForegroundColor Red
      exit 9
    }
    # 一次性：用过即焚
    Remove-Item $Tk -Force -EA SilentlyContinue
    L 'GATE pass (ticket consumed)'
    Write-Host ('  [闸] 放行（' + $t.note + '，' + $t.at + ' 批，已焚票）') -ForegroundColor Green
    exit 0
  }

  'status' {
    $t = ReadTicket
    Write-Host ''
    Write-Host '=== 重启闸 ===' -ForegroundColor Cyan
    if (-not $t) { Write-Host '  当前：无票（任何重启动作都会被拒）' -ForegroundColor Yellow }
    else {
      $exp = $null; try { $exp = [datetime]::ParseExact($t.expires, 'yyyy-MM-dd HH:mm:ss', $null) } catch {}
      $left = if ($exp) { [int]($exp - (Get-Date)).TotalSeconds } else { 0 }
      Write-Host ('  当前：有票 ｜ 批于 ' + $t.at + ' ｜ 到期 ' + $t.expires + ' ｜ 剩 ' + $left + ' 秒 ｜ 备注 ' + $t.note) -ForegroundColor $(if ($left -gt 0) { 'Green' } else { 'Yellow' })
    }
    Write-Host ('  日志：' + $Log)
    Write-Host ''
    exit 0
  }

  'revoke' {
    Remove-Item $Tk -Force -EA SilentlyContinue
    L 'REVOKE'
    Write-Host '  [票] 已撕' -ForegroundColor Yellow
    exit 0
  }
}
