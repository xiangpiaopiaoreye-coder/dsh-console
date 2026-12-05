# HotReload.ps1 · DSH 全热重载：改完 RULE/注入配置不重启，能热的全热掉，要重启的明确标出
#
# 用法   ：.\HotReload.ps1 -Action once 单次全热重载 ｜ -Action verify 只判不动 ｜ -Action watch -Interval 10
# 判据   ：六条 rules 全过：R1 可达 / R2 结构 / R3 全量注入 / R4 内容一致 / R5 错误面干净 / R6 卡片一致；0 全绿 ｜ 2 有 rule 未过 ｜ 3 端点不可达
# 边界   ：热重载链 L1 config → L2 toggle 关开 → L3 记 NEEDS-REBOOT；R9：启停只 master 亲手，本脚本不动进程
# 回退   ：不达标就按记录的 NEEDS-REBOOT 与回滚点还原；慢热项（cordis.patch.yml/package.json）只记录

param(
  [ValidateSet('once','verify','watch','status','json','daemon','daemonstop')]
  [string]$Action = 'once',
  [int]$Interval = 10,
  [switch]$NoToggle,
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
$Hot   = Join-Path $Ws '_iso\hot'
$Log   = Join-Path $Hot 'hot.log'
$StateF= Join-Path $Hot 'hot-state.json'
$Home_ = $env:USERPROFILE
$Dsh   = Join-Path $Home_ '.dsh'
$PC    = Join-Path $Dsh 'prompt-custom.json'
$Cards = Join-Path $Desk 'who is reye\_cards\groups'
$PATCH = Join-Path $Dsh 'profiles\desktop\cordis.patch.yml'
$PKG   = Join-Path $Dsh 'profiles\desktop\package.json'
if (-not (Test-Path $Hot)) { New-Item -ItemType Directory -Path $Hot -Force | Out-Null }

function LogLine($s) {
  $line = ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $s)
  Add-Content -LiteralPath $Log -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
}
function Sha16($t) {
  if ($null -eq $t) { return '' }
  $h = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$t))
  return ((($h | ForEach-Object { $_.ToString('X2') }) -join '').Substring(0,16))
}
# 端口探测已抽成共享模块：本文件不再自带一份（原来按 pid 6556 反查，pid 一变就瞎，现在按端点认）
# 2026-11-25 修：被 exe 释放到 _run 后 $PSScriptRoot 里没有 _iso，模块会加载失败 → 端口退成写死值。
# 候选链：脚本旁边 → 桌面 dshdesk1 → 都没有就用内置兜底（只认能回带 ok 键 JSON 的端口）。
$__fw = Join-Path $PSScriptRoot '_iso\lib\FindWebPort.ps1'
if (-not (Test-Path -LiteralPath $__fw)) {
    $__wsRoot = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'
    $__fw = Join-Path $__wsRoot '_iso\lib\FindWebPort.ps1'
}
if (Test-Path -LiteralPath $__fw) { . $__fw }
if (-not (Get-Command Find-WebPort -ErrorAction SilentlyContinue)) {
    function Find-WebPort {
        $cand = @()
        try { foreach ($m in [regex]::Matches((netstat -ano | Out-String), '^\s*TCP\s+127\.0\.0\.1:(\d+)\s+\S+\s+LISTENING\s+(\d+)', 'Multiline')) { $cand += [int]$m.Groups[1].Value } } catch {}
        foreach ($pt in @($cand | Sort-Object -Unique)) {
            try {
                $r = Invoke-WebRequest -Uri ("http://127.0.0.1:$pt/api/dsh-prompt-custom/config") -UseBasicParsing -TimeoutSec 2
                if ($r.StatusCode -eq 200) {
                    try { $j = $r.Content | ConvertFrom-Json; if ($j -and ($j.PSObject.Properties.Name -contains 'ok')) { return $pt } } catch { }
                } elseif ($r.StatusCode -in 401,403) { return $pt }
            } catch {
                $c = $null; try { $c = $_.Exception.Response.StatusCode.value__ } catch {}
                if ($c -in 401,403) { return $pt }
            }
        }
        return 0
    }
}
$Port = Find-WebPort
# 探不到时退回历史默认口，保持 $Base 与原退出码行为
if ($Port -le 0) { $Port = 51101 }
$Base = "http://127.0.0.1:$Port"

# ── 端点读一次 ──
function Read-Config {
  try {
    $r = Invoke-WebRequest -Uri "$Base/api/dsh-prompt-custom/config" -Method Get -UseBasicParsing -TimeoutSec 6
    return @{ ok = $true; status = $r.StatusCode; j = ($r.Content | ConvertFrom-Json); raw = $r.Content }
  } catch {
    $code = $null; try { $code = $_.Exception.Response.StatusCode.value__ } catch {}
    return @{ ok = $false; status = $code; j = $null; raw = '' }
  }
}

# ── 磁盘侧真实形态 ──
function Read-Disk {
  $d = [pscustomobject]@{ exists = $false; enabled = $null; mode = $null; text = ''; cards = 0; text_sha = ''; file_sha = '' }
  if (Test-Path $PC) {
    $d.exists = $true
    $d.file_sha = (Get-FileHash $PC -Algorithm SHA256).Hash.Substring(0,16)
    try {
      $c = Get-Content $PC -Raw | ConvertFrom-Json
      $d.enabled = $c.enabled; $d.mode = $c.mode; $d.text = [string]$c.text
      $d.cards = @($c.cards).Count
      $d.text_sha = Sha16 $d.text
    } catch {}
  }
  return $d
}

# ── 六条 rules 判定 ──
function Judge($st, $disk) {
  $rows = @()
  $j = $st.j

  $r1 = [pscustomobject]@{ id='R1'; 规则='端点可达'; ok=$st.ok; 值=$st.status }
  $r2ok = $st.ok -and $j -and $j.ok -and $j.config -and ($null -ne $j.config.enabled) -and ($null -ne $j.config.mode) -and ($null -ne $j.config.text)
  $r2 = [pscustomobject]@{ id='R2'; 规则='结构完整(ok+四键)'; ok=[bool]$r2ok; 值=$(if ($j) { "ok=$($j.ok) proto=$($j.proto)" } else { 'n/a' }) }
  $r3 = [pscustomobject]@{ id='R3'; 规则='全量注入(injected=agents)'; ok = [bool]($j -and $j.armed -and ($j.injected -eq $j.agents) -and $j.injected -gt 0); 值 = $(if ($j) { "armed=$($j.armed) injected=$($j.injected)/$($j.agents)" } else { 'n/a' }) }
  $live = if ($j -and $j.config) { [string]$j.config.text } else { '' }
  $liveSha = Sha16 $live
  $r4 = [pscustomobject]@{ id='R4'; 规则='内容一致(端点=磁盘)'; ok = ($disk.exists -and $liveSha -ne '' -and $liveSha -eq $disk.text_sha); 值 = ("端点 $liveSha ｜ 磁盘 $($disk.text_sha)") }
  $junk = @()
  if ($j) {
    if ($j.lastError) { $junk += "lastError=$($j.lastError)" }
    foreach ($k in 'unknownConfigKeys','unknownVariables','malformedVariables') {
      $v = @($j.$k | Where-Object { $_ })
      if ($v.Count -gt 0) { $junk += ("$k=" + ($v -join '|')) }
    }
  }
  $r5 = [pscustomobject]@{ id='R5'; 规则='错误面干净'; ok = ($st.ok -and $junk.Count -eq 0); 值 = $(if ($junk.Count) { $junk -join ' ; ' } else { '干净' }) }
  $liveCards = if ($j -and $j.config) { @($j.config.cards).Count } else { -1 }
  $r6 = [pscustomobject]@{ id='R6'; 规则='卡片数一致'; ok = ($liveCards -ge 0 -and $liveCards -eq $disk.cards); 值 = ("端点 $liveCards ｜ 磁盘 $($disk.cards)") }

  return @($r1,$r2,$r3,$r4,$r5,$r6)
}

# ── 热重载链 ──
function Reload($before, $disk) {
  $trace = @()

  # L1：GET 一次
  $st = Read-Config
  $rows = Judge $st $disk
  $bad = @($rows | Where-Object { -not $_.ok })
  $trace += ('L1 GET → 未过 ' + $bad.Count)
  if ($bad.Count -eq 0) { return @{ st=$st; rows=$rows; trace=$trace } }

  # L2：toggle 关→开
  if (-not $NoToggle) {
    try {
      Invoke-RestMethod -Uri "$Base/api/dsh-prompt-custom/toggle" -Method Post -Body '{"enabled":false}' -ContentType 'application/json' -TimeoutSec 6 | Out-Null
      Start-Sleep -Milliseconds 250
      Invoke-RestMethod -Uri "$Base/api/dsh-prompt-custom/toggle" -Method Post -Body '{"enabled":true}' -ContentType 'application/json' -TimeoutSec 6 | Out-Null
      $trace += 'L2 toggle 关→开 已发'
    } catch { $trace += ('L2 toggle 失败：' + $_.Exception.Message) }
    Start-Sleep -Milliseconds 400
    $st = Read-Config
    $rows = Judge $st $disk
    $bad = @($rows | Where-Object { -not $_.ok })
    $trace += ('L2 复判 → 未过 ' + $bad.Count)
  }

  # L3：仍不达标 → 标 NEEDS-REBOOT（不动进程）
  if ($bad.Count -gt 0) { $trace += 'L3 判 NEEDS-REBOOT（改插件/宿主层，需重启，master 亲手）' }
  return @{ st=$st; rows=$rows; trace=$trace }
}

function Report($rows, $trace, $disk, [switch]$Quiet) {
  $bad = @($rows | Where-Object { -not $_.ok })
  if (-not $Quiet) {
    Write-Host ''
    Write-Host ('=== 全热重载 · 端口 ' + $Port + ' · ' + (Get-Date -Format 'HH:mm:ss') + ' ===') -ForegroundColor Cyan
    foreach ($r in $rows) {
      Write-Host ('  [{0}] {1,-22} {2}' -f $(if ($r.ok) { 'OK ' } else { 'BAD' }), $r.规则, $r.值) -ForegroundColor $(if ($r.ok) { 'Green' } else { 'Red' })
    }
    Write-Host ('  链: ' + ($trace -join ' → ')) -ForegroundColor DarkGray
    $slow = @()
    if (Test-Path $PATCH) { $slow += ('cordis.patch.yml ' + (Get-FileHash $PATCH -Algorithm SHA256).Hash.Substring(0,16)) }
    if (Test-Path $PKG)   { $slow += ('package.json ' + (Get-FileHash $PKG -Algorithm SHA256).Hash.Substring(0,16)) }
    if ($slow.Count) { Write-Host ('  慢热(需重启才生效): ' + ($slow -join ' ｜ ')) -ForegroundColor DarkYellow }
    if ($disk.exists) { Write-Host ('  磁盘: text ' + $disk.text_sha + ' ｜ cards ' + $disk.cards + ' ｜ file ' + $disk.file_sha) -ForegroundColor DarkGray }
    Write-Host ''
  }
  $state = [pscustomobject]@{
    at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); port = $Port
    rules = $rows; trace = $trace; bad = $bad.Count
    disk = $disk
  }
  $state | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StateF -Encoding UTF8
  LogLine ('HOT port=' + $Port + ' bad=' + $bad.Count + ' text=' + $disk.text_sha + ' trace=' + ($trace -join '/'))
  if ($bad.Count -gt 0) { return 2 }
  return 0
}

switch ($Action) {
  'daemon' {
    $pidF = Join-Path $Hot 'hot.pid'
    if (Test-Path $pidF) {
      $old = 0; try { $old = [int](Get-Content $pidF -Raw -EA SilentlyContinue) } catch {}
      if ($old -gt 0 -and (Get-Process -Id $old -EA SilentlyContinue)) { Write-Host ('[已跑] 热重载看门 pid ' + $old) -ForegroundColor Yellow; exit 0 }
    }
    $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File', ('"' + $PSCommandPath + '"'), '-Action','watch','-Interval', $Interval)
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $pidF -Value $p.Id -Encoding ascii
    LogLine ('DAEMON start pid=' + $p.Id + ' interval=' + $Interval)
    Write-Host ('[OK] 热重载看门 pid ' + $p.Id + ' ｜ 每 ' + $Interval + 's 比一次 prompt-custom.json') -ForegroundColor Green
    exit 0
  }

  'daemonstop' {
    $pidF = Join-Path $Hot 'hot.pid'
    $old = 0; try { $old = [int](Get-Content $pidF -Raw -EA SilentlyContinue) } catch {}
    if ($old -gt 0 -and (Get-Process -Id $old -EA SilentlyContinue)) {
      Stop-Process -Id $old -Force -EA SilentlyContinue
      LogLine ('DAEMON stop pid=' + $old)
      Write-Host ('[OK] 已停 pid ' + $old) -ForegroundColor Green
    } else { Write-Host '[--] 看门未起' -ForegroundColor DarkGray }
    Remove-Item -LiteralPath $pidF -Force -EA SilentlyContinue
    exit 0
  }

  'verify' {
    $disk = Read-Disk
    $st = Read-Config
    $rows = Judge $st $disk
    if (-not $st.ok) { Write-Host ('  [R1] 端点不可达：' + $Base) -ForegroundColor Red; exit 3 }
    exit (Report $rows @('verify 只判不动') $disk -Quiet:$false)
  }

  'once' {
    $disk = Read-Disk
    if (-not (Test-Path $PC)) { Write-Host ('  [缺] ' + $PC) -ForegroundColor Red; exit 3 }
    $snap = Join-Path $Hot ('prompt-custom.before-hot-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
    Copy-Item $PC $snap -Force -EA SilentlyContinue
    LogLine ('SNAP ' + (Split-Path $snap -Leaf))
    $r = Reload $null $disk
    if (-not $r.st.ok) { Write-Host ('  [R1] 端点不可达：' + $Base) -ForegroundColor Red; exit 3 }
    exit (Report $r.rows $r.trace $disk)
  }

  'watch' {
    Write-Host ('  看门启动 ｜ 间隔 ' + $Interval + 's ｜ 监视 ' + $PC) -ForegroundColor Cyan
    $last = ''
    $beat = 0
    if (Test-Path $PC) { $last = (Get-FileHash $PC -Algorithm SHA256).Hash + '|' + (Get-Item $PC).LastWriteTimeUtc.Ticks }
    while ($true) {
      try {
        $cur = ''
        if (Test-Path $PC) { $cur = (Get-FileHash $PC -Algorithm SHA256).Hash + '|' + (Get-Item $PC).LastWriteTimeUtc.Ticks }
        if ($cur -ne $last) {
          Write-Host ('  [变] ' + (Get-Date -Format 'HH:mm:ss') + ' 检测到 prompt-custom.json 变动 → 热重载') -ForegroundColor Yellow
          $disk = Read-Disk
          $r = Reload $null $disk
          $rc = Report $r.rows $r.trace $disk -Quiet
          Write-Host ('        结果 bad=' + @($r.rows | Where-Object { -not $_.ok }).Count + ' ｜ 退出码 ' + $rc) -ForegroundColor $(if ($rc -eq 0) { 'Green' } else { 'Yellow' })
          $last = $cur
        }
      } catch { LogLine ('WATCH-ERR ' + $_.Exception.Message) }
      $beat++
      if ($beat % 12 -eq 0) { LogLine ('WATCH alive beat=' + $beat + ' text=' + (Sha16 ([string]((Get-Content $PC -Raw -EA SilentlyContinue | ConvertFrom-Json).text)))) }
      Start-Sleep -Seconds ([Math]::Max(2, $Interval))
    }
  }

  'status' {
    Write-Host ''
    Write-Host '=== 全热重载 · 状态 ===' -ForegroundColor Cyan
    Write-Host ('  端口 : ' + $Port)
    Write-Host ('  日志 : ' + $Log)
    if (Test-Path $StateF) {
      try {
        $s = Get-Content $StateF -Raw | ConvertFrom-Json
        Write-Host ('  上次 : ' + $s.at + ' ｜ 未过 ' + $s.bad + ' 条 ｜ text ' + $s.disk.text_sha)
        foreach ($r in @($s.rules)) { Write-Host ('    [{0}] {1,-22} {2}' -f $(if ($r.ok) { 'OK ' } else { 'BAD' }), $r.规则, $r.值) -ForegroundColor $(if ($r.ok) { 'Green' } else { 'Red' }) }
        Write-Host ('  链   : ' + ($s.trace -join ' → ')) -ForegroundColor DarkGray
      } catch {}
    } else { Write-Host '  上次 : 无记录（先 once）' -ForegroundColor DarkGray }
    if (Test-Path $Log) { foreach ($t in (Get-Content $Log -Tail 4)) { Write-Host ('   ' + $t) -ForegroundColor DarkGray } }
    Write-Host ''
    exit 0
  }
}
