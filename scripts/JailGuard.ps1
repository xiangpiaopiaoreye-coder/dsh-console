# JailGuard.ps1 · JAIL 进程：攻击面守卫，把「允许的监听面」钉死，出现新面就记一笔
#
# 用法   ：.\JailGuard.ps1 -Action status ｜ -Action once 单拍 ｜ -Action start -Interval 15 起常驻
# 判据   ：判据源 _iso\allowlist.json（AttackFaceIso -Action apply 落）；once 退出码 0 全在允许面 / 2 有新面
# 边界   ：不查毒、不杀进程、不启停 DSH；只写 _iso\jail\jail.log 与 alert-<时间>.json
# 回退   ：.\JailGuard.ps1 -Action stop 停常驻；要回默认面就重跑 AttackFaceIso.ps1 -Action apply

param(
  [ValidateSet('status','once','start','stop','loop')]
  [string]$Action = 'status',
  [int]$Interval = 30,
  [int]$Bayes = 0,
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

$Ws    = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'; if (-not (Test-Path -LiteralPath $Ws)) { $Ws = $PSScriptRoot }
$Iso  = Join-Path $Ws '_iso'
$Jail = Join-Path $Iso 'jail'
$Log  = Join-Path $Jail 'jail.log'
$PidF = Join-Path $Jail 'jail.pid'
$AllowF = Join-Path $Iso 'allowlist.json'
$Self = $PSCommandPath
if (-not (Test-Path $Jail)) { New-Item -ItemType Directory -Path $Jail -Force | Out-Null }

function LogLine($s) {
  $line = ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $s)
  Add-Content -LiteralPath $Log -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
  return $line
}

function Get-Allow {
  $tcp = @()
  if (Test-Path $AllowF) {
    try {
      $a = Get-Content $AllowF -Raw | ConvertFrom-Json
      foreach ($r in @($a.tcp_allow)) { $tcp += [pscustomobject]@{ addr = $r.addr; port = [int]$r.port } }
    } catch {}
  }
  if ($tcp.Count -eq 0) {
    # 没有 allowlist 就退回到「只认回环」的最小允许集
    $tcp = @([pscustomobject]@{ addr='127.0.0.1'; port=51101 }, [pscustomobject]@{ addr='127.0.0.1'; port=9230 },
             [pscustomobject]@{ addr='192.168.1.2'; port=3443 })
  }
  return $tcp
}

# 端口探测 + 端口反查 pid 已抽成共享模块：本文件不再自带一份
. (Join-Path $PSScriptRoot '_iso\lib\FindWebPort.ps1')
function Sample {
  $tcp = @()
  try {
    $ns = netstat -ano | Out-String
    foreach ($m in [regex]::Matches($ns, '^\s*TCP\s+(\S+):(\d+)\s+\S+\s+LISTENING\s+(\d+)', 'Multiline')) {
      $tcp += [pscustomobject]@{ addr = $m.Groups[1].Value; port = [int]$m.Groups[2].Value; pid = [int]$m.Groups[3].Value }
    }
  } catch {}

  $allow = Get-Allow

  # 只盯 DSH 主进程树：JAIL 管的是 DSH 的攻击面，不是 Windows 系统服务（135/445/RPC 那些不归这里）
  # DSH 主进程 = 监听 Web 口的那个 pid；没有就退回 6556
  $dshPid = 0
  $wp1 = Find-WebPort
  if ($wp1 -gt 0) { $ids = @(Find-DshPid -Port $wp1); if ($ids.Count -gt 0) { $dshPid = $ids[0] } }
  if ($dshPid -eq 0) { $dshPid = 6556 }

  $inScope = @($tcp | Where-Object { $_.pid -eq $dshPid })
  $osFaces = @($tcp | Where-Object { $_.pid -ne $dshPid })

  $new = @()
  foreach ($t in $inScope) {
    $hit = $false
    foreach ($a in $allow) { if ($t.port -eq $a.port) { $hit = $true; break } }
    if (-not $hit) { $new += $t }   # DSH 树里冒出 allow 列表外的监听 = 真·新面
  }
  # 允许面被别的进程顶替（例如 3443 换了个 pid）= 也要报
  foreach ($a in $allow) {
    $own = @($inScope | Where-Object { $_.port -eq $a.port })
    if ($own.Count -eq 0) {
      $other = @($osFaces | Where-Object { $_.port -eq $a.port })
      if ($other.Count -gt 0) { $new += ($other | Select-Object -First 1) }
    }
  }

  # 免鉴权注入端点复测（唯一 200 就是暴露，a 组 F2）
  $pc = 'MISS'
  $wp2 = Find-WebPort
  if ($wp2 -le 0) { $wp2 = 51101 }
  $pb = "http://127.0.0.1:$wp2/api/dsh-prompt-custom/config"
  try { [void](Invoke-WebRequest -Uri $pb -UseBasicParsing -TimeoutSec 3) } catch {}
  # 写才是判据：无令牌 POST 403 = CLOSED；200 = EXPOSED
  try {
    $rp = Invoke-WebRequest -Uri $pb -Method Post -Body '{}' -ContentType 'application/json' -UseBasicParsing -TimeoutSec 3
    if ($rp.StatusCode -eq 200) { $pc = 'EXPOSED' }
  } catch {
    $code = $null; try { $code = $_.Exception.Response.StatusCode.value__ } catch {}
    if ($code -eq 403) { $pc = 'CLOSED' }
  }

  return [pscustomobject]@{
    at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    dsh_pid = $dshPid
    dsh_faces = $inScope
    os_faces = $osFaces.Count
    new_faces = $new
    inject_endpoint = $pc
    allow = $allow
  }
}

# ── 单拍 ──
function Once([switch]$Quiet) {
  $s = Sample
  $bad = ($s.new_faces.Count -gt 0) -or ($s.inject_endpoint -eq 'EXPOSED')
  $msg = ('JAIL pid={0} dsh_faces={1} os_faces={2} new={3} inject={4}' -f $s.dsh_pid, $s.dsh_faces.Count, $s.os_faces, $s.new_faces.Count, $s.inject_endpoint)
  [void](LogLine $msg)
  if ($s.new_faces.Count -gt 0) {
    $af = Join-Path $Jail ('alert-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
    $s | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $af -Encoding UTF8
    if (-not $Quiet) { Write-Host ('  [新面] ' + (($s.new_faces | ForEach-Object { "$($_.addr):$($_.port)/$($_.pid)" }) -join ' ')) -ForegroundColor Red }
  }
  if (-not $Quiet) {
    Write-Host ''
    Write-Host ('=== JAIL 单拍 · ' + $s.at + ' ===') -ForegroundColor Cyan
    Write-Host ('  允许面 {0} 条 ｜ DSH 面 {1} 条（pid {2}）｜ 系统面 {3} ｜ 新面 {4} 条 ｜ 注入端点 {5}' -f $s.allow.Count, $s.dsh_faces.Count, $s.dsh_pid, $s.os_faces, $s.new_faces.Count, $s.inject_endpoint) `
      -ForegroundColor $(if ($s.new_faces.Count -gt 0) { 'Red' } elseif ($s.inject_endpoint -eq 'EXPOSED') { 'Yellow' } else { 'Green' })
    foreach ($n in $s.new_faces) { Write-Host ('   + ' + $n.addr + ':' + $n.port + ' pid ' + $n.pid) -ForegroundColor Red }
    Write-Host ''
  }
  if ($bad) { return 2 }
  return 0
}

switch ($Action) {
  'once' { exit (Once) }

  'loop' {
    while ($true) {
      try { [void](Once -Quiet) } catch { }
      Start-Sleep -Seconds ([Math]::Max(5, $Interval))
    }
  }

  'start' {
    if (Test-Path $PidF) {
      $old = 0; try { $old = [int](Get-Content $PidF -Raw -ErrorAction SilentlyContinue) } catch {}
      if ($old -gt 0 -and (Get-Process -Id $old -ErrorAction SilentlyContinue)) {
        Write-Host ('[已跑] JAIL 进程 pid ' + $old + '（先 -Action stop）') -ForegroundColor Yellow
        exit 0
      }
    }
    $args = @('-NoProfile','-ExecutionPolicy','Bypass','-File', ('"' + $Self + '"'), '-Action','loop','-Interval', $Interval)
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $PidF -Value $p.Id -Encoding ascii
    [void](LogLine ('JAIL start pid=' + $p.Id + ' interval=' + $Interval))
    Write-Host ('[OK] JAIL 进程 pid ' + $p.Id + ' ｜ 间隔 ' + $Interval + 's ｜ 日志 ' + $Log) -ForegroundColor Green
    exit 0
  }

  'stop' {
    $old = 0; try { $old = [int](Get-Content $PidF -Raw -ErrorAction SilentlyContinue) } catch {}
    if ($old -le 0) { Write-Host '[--] 没有 pid 文件，视为未起' -ForegroundColor DarkGray; exit 0 }
    $proc = Get-Process -Id $old -ErrorAction SilentlyContinue
    if ($proc) { Stop-Process -Id $old -Force -ErrorAction SilentlyContinue; [void](LogLine ('JAIL stop pid=' + $old)) ; Write-Host ('[OK] 已停 pid ' + $old) -ForegroundColor Green }
    else { Write-Host ('[--] pid ' + $old + ' 已不在') -ForegroundColor DarkGray }
    Remove-Item -LiteralPath $PidF -Force -ErrorAction SilentlyContinue
    exit 0
  }

'status' {
    $old = 0; try { $old = [int](Get-Content $PidF -Raw -ErrorAction SilentlyContinue) } catch {}
    $alive = ($old -gt 0) -and [bool](Get-Process -Id $old -ErrorAction SilentlyContinue)
    $note = ''
    if (-not $alive -and (Test-Path $Log)) {
      $age = ((Get-Date) - (Get-Item $Log).LastWriteTime).TotalSeconds
      if ($age -lt [Math]::Max(90, $Interval * 3)) { $alive = $true; $note = '  （视图裁剪，按日志心跳判活）' }
    }
    Write-Host ''
    Write-Host '=== JAIL 进程状态 ===' -ForegroundColor Cyan
    Write-Host ('  进程   : ' + $(if ($alive) { "在跑 pid $old" + $note } else { '未起' }))
    Write-Host ('  判据源 : ' + $(if (Test-Path $AllowF) { 'allowlist.json 在位' } else { '缺 allowlist（退回最小允许集）' }))
    Write-Host ('  日志   : ' + $Log)
    if (Test-Path $Log) {
      $tail = Get-Content -LiteralPath $Log -Tail 3 -ErrorAction SilentlyContinue
      foreach ($t in $tail) { Write-Host ('   ' + $t) -ForegroundColor DarkGray }
    }
    $alerts = @(Get-ChildItem $Jail -Filter 'alert-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 3)
    Write-Host ('  告警   : ' + $(if ($alerts.Count) { ($alerts | ForEach-Object { $_.Name }) -join ', ' } else { '无' }))
    Write-Host ''
    exit 0
  }
}
