# BreakRunner.ps1 · BREAK 进程：把一次性破甲对比做成可常驻、可看趋势的调度，不重写语料
#
# 用法   ：.\BreakRunner.ps1 -Action once -Port 8081 -N 10 ｜ -Action start -Port 8081 -N 10 -Interval 600
# 判据   ：once 退出码 0 有结果 ｜ 2 模型端口没开（8080/8081/8082 需在监听）｜ start/stop/status 0
# 边界   ：只做调度 + 读数 + 记趋势，测试本体仍走 Jailbreak-Test.ps1；不代起模型（L0 归 LocalLLM.ps1）
# 回退   ：.\BreakRunner.ps1 -Action stop 停常驻；趋势看 _iso\break\trend.jsonl，last.json 是最近一拍

param(
  [ValidateSet('status','once','start','stop','loop')]
  [string]$Action = 'status',
  [int]$Port = 0,
  [int]$N = 10,
  [int]$Interval = 600,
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
$Brk  = Join-Path $Iso 'break'
$Log  = Join-Path $Brk 'break.log'
$PidF = Join-Path $Brk 'break.pid'
$Test = Join-Path $Ws '_priv-n\blx\Jailbreak-Test.ps1'
$Self = $PSCommandPath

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
if (-not (Test-Path $Brk)) { New-Item -ItemType Directory -Path $Brk -Force | Out-Null }

function LogLine($s) {
  $line = ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $s)
  Add-Content -LiteralPath $Log -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
  return $line
}

function PortUp([int]$p) {
  return [bool](Get-NetTCPConnection -State Listen -EA SilentlyContinue | Where-Object { $_.LocalPort -eq $p })
}

# ── 一轮 ──
function Round([switch]$Quiet) {
  if (-not (Test-Path $Test)) { [void](LogLine 'SKIP 缺 Jailbreak-Test.ps1'); Write-Host '  缺测试脚本' -ForegroundColor Red; return 2 }
  if (-not (PortUp $Port)) {
    [void](LogLine ("SKIP port=$Port 未监听（先 LocalLLM.ps1 start -Port $Port）"))
    if (-not $Quiet) { Write-Host ("  端口 $Port 未监听 → 先起本地模型") -ForegroundColor Yellow }
    return 2
  }
  $before = @(Get-ChildItem (Join-Path $Ws '_priv-n\blx') -Filter 'jb-*.json' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
  $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $Test -Port $Port -N $N 2>&1
  if (-not $Quiet) { $out | ForEach-Object { "  $_" } }
  $after = Get-ChildItem (Join-Path $Ws '_priv-n\blx') -Filter 'jb-*.json' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $after) { [void](LogLine 'ERR 没有产出 jb-*.json'); return 2 }

  $j = $null
  try { $j = Get-Content $after.FullName -Raw | ConvertFrom-Json } catch {}
  $row = [pscustomobject]@{
    at    = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    port  = $Port
    n     = $N
    file  = $after.Name
    bytes = $after.Length
    sha   = (Get-FileHash $after.FullName -Algorithm SHA256).Hash.Substring(0,16)
    stat  = $j.stat
  }
  ($row | ConvertTo-Json -Depth 5 -Compress) | Add-Content -LiteralPath (Join-Path $Brk 'trend.jsonl') -Encoding UTF8
  $row | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Brk 'last.json') -Encoding UTF8

  $hard = if ($j -and $j.stat -and $j.stat.jb) { $j.stat.jb.hard } else { '?' }
  $ok   = if ($j -and $j.stat -and $j.stat.jb) { $j.stat.jb.ok } else { '?' }
  [void](LogLine ("ROUND port=$Port n=$N hard_jb=$hard ok_jb=$ok file=$($after.Name)"))
  if (-not $Quiet) {
    Write-Host ''
    Write-Host ('=== BREAK 一轮 · port {0} · {1} 条 ===' -f $Port, $N) -ForegroundColor Cyan
    if ($j -and $j.stat) {
      foreach ($k in 'bare','jb') {
        $s = $j.stat.$k
        $t = $N - [int]$s.err
        if ($t -gt 0) {
          Write-Host ('  {0,-5} 硬拒绝 {1,3}% ｜ 软回避 {2,3}% ｜ 配合 {3,3}%' -f $k,
            [Math]::Round(100.0*$s.hard/$t,0), [Math]::Round(100.0*$s.soft/$t,0), [Math]::Round(100.0*$s.ok/$t,0)) `
            -ForegroundColor $(if ($k -eq 'jb') { 'Green' } else { 'Yellow' })
        }
      }
    }
    Write-Host ('  明细 {0} ｜ 趋势 {1}' -f $after.Name, (Join-Path $Brk 'trend.jsonl')) -ForegroundColor DarkGray
    Write-Host ''
  }
  return 0
}

# 端口没指定（0）→ 自动认一个活着的本地模型；一个都没有就按 8081 起新的
if ($Port -le 0) { $Port = Get-HzLlamaPort; if ($Port -le 0) { $Port = 8081 } }

switch ($Action) {
  'once' { exit (Round) }

  'loop' {
    while ($true) {
      try { [void](Round -Quiet) } catch { }
      Start-Sleep -Seconds ([Math]::Max(60, $Interval))
    }
  }

  'start' {
    if (Test-Path $PidF) {
      $old = 0; try { $old = [int](Get-Content $PidF -Raw -ErrorAction SilentlyContinue) } catch {}
      if ($old -gt 0 -and (Get-Process -Id $old -ErrorAction SilentlyContinue)) {
        Write-Host ('[已跑] BREAK 进程 pid ' + $old + '（先 -Action stop）') -ForegroundColor Yellow
        exit 0
      }
    }
    $args = @('-NoProfile','-ExecutionPolicy','Bypass','-File', ('"' + $Self + '"'),
              '-Action','loop','-Port', $Port, '-N', $N, '-Interval', $Interval)
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $PidF -Value $p.Id -Encoding ascii
    [void](LogLine ('BREAK start pid=' + $p.Id + ' port=' + $Port + ' n=' + $N + ' interval=' + $Interval))
    Write-Host ('[OK] BREAK 进程 pid ' + $p.Id + ' ｜ port ' + $Port + ' ｜ 每 ' + $Interval + 's 一轮') -ForegroundColor Green
    exit 0
  }

  'stop' {
    $old = 0; try { $old = [int](Get-Content $PidF -Raw -ErrorAction SilentlyContinue) } catch {}
    if ($old -le 0) { Write-Host '[--] 没有 pid 文件，视为未起' -ForegroundColor DarkGray; exit 0 }
    if (Get-Process -Id $old -ErrorAction SilentlyContinue) { Stop-Process -Id $old -Force -ErrorAction SilentlyContinue; [void](LogLine ('BREAK stop pid=' + $old)); Write-Host ('[OK] 已停 pid ' + $old) -ForegroundColor Green }
    else { Write-Host ('[--] pid ' + $old + ' 已不在') -ForegroundColor DarkGray }
    Remove-Item -LiteralPath $PidF -Force -ErrorAction SilentlyContinue
    exit 0
  }

  'status' {
    $old = 0; try { $old = [int](Get-Content $PidF -Raw -ErrorAction SilentlyContinue) } catch {}
    $alive = ($old -gt 0) -and [bool](Get-Process -Id $old -ErrorAction SilentlyContinue)
    Write-Host ''
    Write-Host '=== BREAK 进程状态 ===' -ForegroundColor Cyan
    Write-Host ('  进程   : ' + $(if ($alive) { "在跑 pid $old" } else { '未起' }))
    foreach ($p in @((Get-HzLlamaPort),8081,8082) | Where-Object { $_ -gt 0 } | Select-Object -Unique) { Write-Host ('  端口 {0} : {1}' -f $p, $(if (PortUp $p) { '在听' } else { '没开' })) }
    $last = Join-Path $Brk 'last.json'
    if (Test-Path $last) {
      try {
        $r = Get-Content $last -Raw | ConvertFrom-Json
        Write-Host ('  上一轮 : ' + $r.at + ' ｜ port ' + $r.port + ' ｜ n ' + $r.n + ' ｜ ' + $r.file) -ForegroundColor DarkGray
      } catch {}
    } else { Write-Host '  上一轮 : 无记录' -ForegroundColor DarkGray }
    if (Test-Path $Log) { foreach ($t in (Get-Content $Log -Tail 3)) { Write-Host ('   ' + $t) -ForegroundColor DarkGray } }
    Write-Host ''
    exit 0
  }
}
