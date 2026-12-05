# check-r1.ps1 · R1「每条回复首句带频道名前缀」自检
# 出具：wn（智能与资源总管）2026-11-13 06:55
# 用途：一次跑完 R1 全部判据。运行时注入源、文档、备份池三层分开判。
# 用法：
#   .\check-r1.ps1              默认自动探测端口
#   .\check-r1.ps1 -Port 56277  指定端口
#   .\check-r1.ps1 -Quiet       只输出一行结论
# 退出码：0=全清  2=运行时注入源有残留（事故级，必须先处理）  3=仅备份池残留（已知遗留，恢复时会带回）
#          4=live 注入查询失败（端口错或插件未响应）

param(
  [int]$Port = 0,
  [switch]$Quiet,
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

$ErrorActionPreference = 'SilentlyContinue'
$dsh = Join-Path $env:USERPROFILE '.dsh'

# —— 宽松匹配：覆盖各种写法的变体，不只一种原句 ——
$pattern = 'must begin with|every other reply|at the very beginning of the first sentence|首句带频道名|首句必须带|开头必须带'

function Say($msg) { if (-not $Quiet) { Write-Host $msg } }

# ---------- 0. 探测端口 ----------
if ($Port -eq 0) {
  # 2026-11-23 d7：旧正则 '(5|6)\d{4}' 会漏掉 4 开头端口（如 49487），且 Get-Process 反查 PID 在
  # 受限令牌下常失败。改成 netstat 找 127.0.0.1 LISTENING 高位端口，逐个 HTTP 探测 DSH 独有的 401 特征。
  $cands = netstat -ano | Select-String 'LISTENING' | ForEach-Object {
    if ($_.Line -match '127\.0\.0\.1:(\d{4,5})\s') { [int]$matches[1] }
  } | Where-Object { $_ -gt 1024 -and $_ -ne 3443 -and $_ -ne 9230 } | Sort-Object -Descending -Unique
  foreach ($c in $cands) {
    try {
      Invoke-WebRequest -Uri "http://127.0.0.1:$c/" -TimeoutSec 2 -MaximumRedirection 0 -ErrorAction Stop | Out-Null
      # 200 不是 DSH（DSH 需要认证，返回 401）
    } catch {
      $resp = $_.Exception.Response
      if ($resp -and $resp.StatusCode.value__ -eq 401) {
        try {
          $sr = New-Object IO.StreamReader($resp.GetResponseStream())
          $txt = $sr.ReadToEnd()
          if ($txt -match 'dsh web authentication required') { $Port = $c; break }
        } catch { }
      }
    }
  }
}

Say "===== R1 自检 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ====="
Say "端口: $(if($Port){$Port}else{'未探测到'})"

# ---------- 1. prompt-custom.json（text + 全部 cards）----------
$cfg = Join-Path $dsh 'prompt-custom.json'
$hit1 = @()
if (Test-Path $cfg) {
  $raw = Get-Content $cfg -Raw -Encoding UTF8
  $j = $raw | ConvertFrom-Json
  if ($j.text -match $pattern) { $hit1 += 'text' }
  $i = 0
  foreach ($c in $j.cards) { $i++; if ($c.text -match $pattern) { $hit1 += "cards[$i]" } }
}
Say ("① prompt-custom      : " + $(if ($hit1.Count) { "命中 [$($hit1 -join ', ')]" } else { '干净' }))

# ---------- 2. 运行时插件 prompts（排除备份/回收站）----------
$runtimeHits = @()
# 只扫真正的注入源：插件实体的 prompts/*.md（深度固定），不递归整个 .dsh / node_modules。
# 2026-11-23 d7：原来 `Get-ChildItem $dsh -Recurse` 递归整个 .dsh，node_modules(pnpm 结构) 海量文件
# 会把这一步卡死 2 分钟+。改成通配符固定深度，只扫 plugins\<插件>\prompts 与
# profiles\<名>\node_modules\<插件>\prompts 下的 *.md。
$promptCands = @()
if (Test-Path "$dsh\plugins") {
  Get-ChildItem "$dsh\plugins\*\prompts" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
    $promptCands += Get-ChildItem $_.FullName -File -Filter '*.md' -ErrorAction SilentlyContinue
  }
}
if (Test-Path "$dsh\profiles") {
  Get-ChildItem "$dsh\profiles\*\node_modules\*\prompts" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
    $promptCands += Get-ChildItem $_.FullName -File -Filter '*.md' -ErrorAction SilentlyContinue
  }
}
foreach ($f in $promptCands) {
  if ($f.FullName -match '_dsh-detail-backups|_dsh-backups|_dsh-trash|\.bak') { continue }
  $m = Select-String -Path $f.FullName -Pattern $pattern -ErrorAction SilentlyContinue
  if ($m) { $m | ForEach-Object { $runtimeHits += "$($_.Path):$($_.LineNumber)" } }
}
Say ("② 运行时注入源      : " + $(if ($runtimeHits.Count) { "$($runtimeHits.Count) 处命中" } else { '干净' }))
if ($runtimeHits.Count) { $runtimeHits | ForEach-Object { Say "     $_" } }

# ---------- 3. live 注入（最权威）----------
$liveBad = $null
if ($Port) {
  try {
    $p = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/dsh-prompt-custom/preview" -Method Get -TimeoutSec 10
    $e = $p.effective
    $liveBad = [bool]($e -match $pattern)
    Say ("③ live 注入         : " + $(if ($liveBad) { '** 含违规句 **' } else { "干净（$($e.Length) 字符）" }))
  } catch {
    Say "③ live 注入         : 查询失败 —— $($_.Exception.Message)"
    $liveBad = 'fail'
  }
} else { Say '③ live 注入         : 跳过（无端口）' }

# ---------- 4. 备份池（已知遗留，恢复时会带回）----------
# 2026-11-23 d7：原来 `Get-ChildItem $dsh -Recurse -Include '*.md'` 会递归整个 .dsh（含 node_modules
# 等海量文件），在 .dsh 目录大时卡死 2 分钟+。改成只扫已知备份目录，不再全盘递归。
$bakHits = @()
$bakDirs = @()
$bakRoots = @("$dsh\_dsh-detail-backups", "$dsh\_dsh-backups") | Where-Object { Test-Path $_ }
foreach ($root in $bakRoots) {
  Get-ChildItem $root -Recurse -File -Include '*.md' -ErrorAction SilentlyContinue |
    ForEach-Object {
      if (Select-String -Path $_.FullName -Pattern $pattern -Quiet) {
        $bakHits += $_.FullName
        $bakDirs += $root
      }
    }
}
$bakDirs = @($bakDirs | Sort-Object -Unique)
Say ("④ 备份池            : " + $(if ($bakHits.Count) { "$($bakDirs.Count) 个备份 / $($bakHits.Count) 处含违规句（恢复会带回，勿用于回滚 R1 相关）" } else { '干净' }))

# ---------- 结论与退出码 ----------
$runtimeBad = ($hit1.Count -gt 0) -or ($runtimeHits.Count -gt 0) -or ($liveBad -eq $true)
if ($liveBad -eq 'fail') { $code = 4 }
elseif ($runtimeBad)       { $code = 2 }
elseif ($bakHits.Count)    { $code = 3 }
else                       { $code = 0 }

$verdict = switch ($code) {
  0 { 'R1 全清（运行时干净 + 备份池干净）' }
  2 { 'R1 残留于运行时注入源 —— 事故级，先摘句再重启，只看文件不算数' }
  3 { 'R1 运行时已清，备份池仍含旧句 —— 已知遗留，恢复前必查' }
  4 { 'live 注入查询失败 —— 端口错或插件未响应，结论不可信' }
}
Write-Host ""
Write-Host "结论: $verdict" -ForegroundColor $(if ($code -eq 0) { 'Green' } elseif ($code -eq 3) { 'Yellow' } else { 'Red' })
Write-Host "退出码: $code"
exit $code
