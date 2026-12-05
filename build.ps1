# build.ps1 · 编译 dsh-tools-core.exe（单文件控制台，脚本全部内嵌）
#
# 设计取向（和上游私有构建脚本的区别）：
#   ① 目录结构按开源项目：src/ 源码 · scripts/ 内嵌脚本 · assets/ 图标 · dist/ 产物
#   ② 路径全部从 $PSScriptRoot 推，不写死用户名 / 盘符 / 桌面
#   ③ 编译器多候选：.NET Framework 4 csc → v3.5 csc → Roslyn（VS / Build Tools）
#   ④ -Verify 回读 exe 内嵌资源算 sha，与 scripts/ 源文件逐个比对（防「编了个旧的」）
#   ⑤ 编译失败就不再做资源校验与冒烟（防假绿）
#
# 用法：
#   .\build.ps1                  编译 + 校验 + 冒烟
#   .\build.ps1 -Verify          额外做资源 sha 比对
#   .\build.ps1 -NoSmoke         跳过冒烟
#   .\build.ps1 -OutDir D:\x     产物另存一份
#
# 退出码：0=全过 ｜ 2=有失败 ｜ 3=找不到 C# 编译器

param(
  [switch]$Verify,
  [switch]$NoSmoke,
  [string]$OutDir
)
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }

$Root    = $PSScriptRoot
$SrcMain = Join-Path $Root 'src\DshTools.cs'
$SrcSys  = Join-Path $Root 'src\DshSys.cs'
$DistDir = Join-Path $Root 'dist'
$Bin     = Join-Path $DistDir 'dsh-tools-core.exe'
$Ico     = Join-Path $Root 'assets\dsh-tools.ico'

# ── 内嵌资源清单（名字 = 释放到磁盘的文件名 = 内嵌资源名）──────────────────
$res = @(
  'dsh-recover.ps1','dsh-guard.ps1','check-r1.ps1','R1守护.ps1','备份恢复.ps1',
  'AI接入.ps1','ModelCtl.ps1','FrameworkSwap.ps1','AttackFaceIso.ps1','JailGuard.ps1',
  'BreakRunner.ps1','CirclePlan.ps1','HotReload.ps1','AdminPass.ps1','AdminHold.ps1',
  'ABCheck.ps1','RestartGuard.ps1','Diagnose.ps1','ClearPlugins.ps1',
  'YamlCheck.js','SessionCheck.js','LlmCost.js'
)

function Find-Csc {
  $cands = @(
    "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe",
    "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe",
    "$env:WINDIR\Microsoft.NET\Framework64\v3.5\csc.exe",
    "$env:WINDIR\Microsoft.NET\Framework\v3.5\csc.exe"
  )
  foreach ($r in @("${env:ProgramFiles}\Microsoft Visual Studio", "${env:ProgramFiles(x86)}\Microsoft Visual Studio")) {
    if (Test-Path $r) {
      $cands += @(Get-ChildItem $r -Recurse -Filter 'csc.exe' -ErrorAction SilentlyContinue |
                  Where-Object { $_.FullName -match 'Roslyn' } | Select-Object -First 3 -ExpandProperty FullName)
    }
  }
  foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
  return $null
}

$ok = @(); $fail = @()

Say '============================================' 'Cyan'
Say '  build · dsh-tools-core.exe' 'Cyan'
Say ("  仓库 {0}" -f $Root) 'DarkGray'
Say '============================================' 'Cyan'

# ── [1/5] 校验源 ────────────────────────────────────────────────────────
Say '[1/5] 校验源文件' 'Yellow'
$resPaths = @{}
foreach ($n in $res) {
  $p = Join-Path $Root "scripts\$n"
  $resPaths[$n] = $p
  if (Test-Path -LiteralPath $p) {
    $ok += "源 $n"
    Say ("  [OK] {0,-22} {1,7} B" -f $n, (Get-Item -LiteralPath $p).Length) 'Green'
  } else {
    $fail += "缺源 scripts\$n"
    Say ("  [缺] {0,-22} 应为 {1}" -f $n, $p) 'Red'
  }
}
foreach ($s in @($SrcMain, $SrcSys)) {
  if (Test-Path -LiteralPath $s) {
    Say ("  [OK] {0,-22} {1,7} B" -f ($s.Substring($Root.Length + 1)), (Get-Item -LiteralPath $s).Length) 'Green'
  } else {
    $fail += "缺源码 $s"
    Say ("  [缺] {0}" -f $s) 'Red'
  }
}
Say ''

# ── [2/5] 找编译器 ──────────────────────────────────────────────────────
Say '[2/5] 找 C# 编译器' 'Yellow'
$Csc = Find-Csc
if (-not $Csc) {
  Say '  [失败] 找不到 csc.exe' 'Red'
  Say '         装 .NET Framework 4.x，或从 Visual Studio / Build Tools 装 Roslyn' 'DarkGray'
  exit 3
}
Say ("  [OK] {0}" -f $Csc) 'Green'
Say ''

# ── [3/5] 编译 ──────────────────────────────────────────────────────────
Say '[3/5] csc 编译' 'Yellow'
$compiled = $false
if ($fail.Count -gt 0) {
  Say '  有缺失源，跳过编译' 'Red'
} else {
  if (-not (Test-Path $DistDir)) { New-Item -ItemType Directory -Path $DistDir -Force | Out-Null }
  $cargs = @('/nologo', '/target:exe', '/codepage:65001', '/optimize+', "/out:$Bin")
  if (Test-Path -LiteralPath $Ico) { $cargs += "/win32icon:$Ico"; Say '  图标 → assets\dsh-tools.ico' 'Gray' }
  # 原生参数不要自带引号：路径含空格时 PowerShell 会整参加引号，csc 拿到的仍是合法单参
  foreach ($n in $res) { $cargs += "/resource:$($resPaths[$n]),$n" }
  $cargs += '/r:System.dll'; $cargs += '/r:System.Core.dll'; $cargs += '/r:System.Management.dll'
  $cargs += $SrcMain; $cargs += $SrcSys
  $cout = & $Csc @cargs 2>&1
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Bin)) {
    $fail += "编译失败 exit=$LASTEXITCODE"
    Say ("  [失败] csc exit={0}" -f $LASTEXITCODE) 'Red'
    $cout | Select-Object -First 20 | ForEach-Object { Say ("    {0}" -f $_) 'Red' }
  } else {
    $compiled = $true
    $h = (Get-FileHash $Bin -Algorithm SHA256).Hash
    Say ("  [OK] {0} B  sha16={1}" -f (Get-Item -LiteralPath $Bin).Length, $h.Substring(0, 16)) 'Green'
    $ok += "编译 $((Get-Item -LiteralPath $Bin).Length) B $($h.Substring(0,16))"
  }
}
Say ''

# ── [4/5] 校验内嵌资源 ──────────────────────────────────────────────────
Say '[4/5] 校验内嵌资源' 'Yellow'
if ($compiled -and (Test-Path -LiteralPath $Bin)) {
  try {
    $asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($Bin))
    $names = @($asm.GetManifestResourceNames())
    $miss = @($res | Where-Object { $names -notcontains $_ })
    if ($miss.Count -gt 0) {
      $fail += "资源缺失 $($miss -join ',')"
      Say ("  [缺] {0}" -f ($miss -join ', ')) 'Red'
    } else {
      $ok += "内嵌资源 $($names.Count) 个"
      Say ("  [OK] 内嵌 {0} 个资源" -f $names.Count) 'Green'
    }
    if ($Verify) {
      $bad = 0
      foreach ($n in $res) {
        $sha = $null
        try {
          $st = $asm.GetManifestResourceStream($n)
          $ms = New-Object IO.MemoryStream
          $st.CopyTo($ms); $bytes = $ms.ToArray()
          $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '')
        } catch { }
        $srcSha = if (Test-Path -LiteralPath $resPaths[$n]) { (Get-FileHash -LiteralPath $resPaths[$n] -Algorithm SHA256).Hash } else { '' }
        if ($sha -and $srcSha -and $sha -eq $srcSha) { Say ("    [=] {0}" -f $n) 'DarkGray' }
        else {
          $bad++
          Say ("    [差] {0}" -f $n) 'Yellow'
        }
      }
      if ($bad -eq 0) { $ok += '资源 sha 全等于源'; Say '  [OK] 全部资源 sha256 与源文件一致' 'Green' }
      else { $ok += "资源 sha 差异 $bad 项" }
    }
  } catch { $fail += "读资源失败 $_"; Say "  [失败] 读不了 exe 资源：$_" 'Red' }
} else { Say '  没产物（编译未成功），跳过' 'DarkGray' }
Say ''

# ── [5/5] 冒烟 ──────────────────────────────────────────────────────────
Say '[5/5] 只读冒烟矩阵' 'Yellow'
if (-not $NoSmoke -and $compiled -and (Test-Path -LiteralPath $Bin)) {
  $cases = @(
    @{ a = 'help';       allow = @(0);       d = '命令清单' },
    @{ a = 'version';    allow = @(0);       d = '自证版本（字节/sha/资源数）' },
    @{ a = 'findpath';   allow = @(0);       d = '路径探测' },
    @{ a = 'status';     allow = @(0);       d = '状态快照' },
    @{ a = 'check';      allow = @(0, 2);    d = '崩溃恢复体检（只读）' },
    @{ a = 'sys info';   allow = @(0);       d = '系统信息（WMI 只读）' },
    @{ a = 'sys ports';  allow = @(0);       d = '端口→PID→命令行' },
    @{ a = 'sys path';   allow = @(0);       d = 'PATH 冲突 + 运行时版本' },
    @{ a = 'sys dsh';    allow = @(0, 2);    d = 'DSH 会话 / 插件现场' },
    @{ a = 'sys sess 3'; allow = @(0, 2);    d = '会话体检（多帧 zstd）' },
  @{ a = 'sys llm 3';  allow = @(0, 2);    d = '模型花费（usage 累加）' },
  @{ a = 'sys scriptsrc'; allow = @(0, 2); d = '脚本溯源（内嵌 vs 源 sha256）' }
  )
  $tmp = Join-Path $env:TEMP ('build_' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt')
  foreach ($c in $cases) {
    & cmd /c "`"$Bin`" $($c.a) > `"$tmp`" 2>&1"
    $rc = $LASTEXITCODE
    $tail = ''
    if (Test-Path $tmp) { $tail = (Get-Content $tmp -Tail 1 -ErrorAction SilentlyContinue) -as [string] }
    if ($c.allow -contains $rc) {
      $ok += "$($c.a)=$rc"; Say ("  [OK] {0,-10} exit={1}  {2}" -f $c.a, $rc, $c.d) 'Green'
    } else {
      $fail += "$($c.a) 期望 $($c.allow -join '/') 实得 $rc"
      Say ("  [失败] {0,-10} 期望 {1} 实得 {2}  {3}" -f $c.a, ($c.allow -join '/'), $rc, $c.d) 'Red'
      if ($tail) { Say ("         末行：{0}" -f $tail) 'Red' }
    }
  }
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
} else { Say '  跳过冒烟' 'DarkGray' }
Say ''

# ── 另存 ────────────────────────────────────────────────────────────────
if ($OutDir -and (Test-Path -LiteralPath $Bin) -and $fail.Count -eq 0) {
  if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
  Copy-Item -LiteralPath $Bin -Destination (Join-Path $OutDir 'dsh-tools-core.exe') -Force
  Say ("  [OK] 另存 → {0}" -f $OutDir) 'Green'
}

$code = if ($fail.Count -gt 0) { 2 } else { 0 }
Say ''
Say ("  通过 {0} / 失败 {1}  →  {2}" -f $ok.Count, $fail.Count, $(if ($code -eq 0) { 'PASS' } else { 'FAIL' })) $(if ($code -eq 0) { 'Green' } else { 'Red' })
foreach ($x in $fail) { Say "    ✘ $x" 'Red' }
if ($code -eq 0) { Say ("  产物 {0}" -f $Bin) 'Cyan' }
exit $code
