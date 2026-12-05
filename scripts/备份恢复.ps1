# 备份恢复台 · 配置级可逆（exe 的 B 键调它）
# 2026-11-14 04:5x  d5（dn）  老板令「先把恢复一律加进exe，不要麻烦我」
#
# 为什么存在：改配置出事了，老板不该记 .bak 文件名、不该手敲 Copy-Item。
#             本脚本把「拍快照 / 列快照 / 恢复 / 比对」做成一个入口。
#
# 三动作为主（+ 一个只读比对）
#   snap     当前四份配置拍一份，带 manifest.json
#   list     列所有快照：时间 / 文件数 / 总字节
#   restore  从最近或指定快照原样放回 + 自动自检
#   verify   只读：当前文件与最近快照的 sha 差异（不写）
#
# 白名单（代码里只出现这些路径）
#   1  ~\.dsh\prompt-custom.json
#   2  ~\.dsh\profiles\desktop\package.json
#   3  ~\.dsh\profiles\desktop\cordis.patch.yml
#   4  ~\.dsh\plugins\fujiang-armor\prompts\*.md
#
# 硬边界（写死在代码注释里，一行都碰不到）
#   禁  app.asar
#   禁  sessions\**\session.v4.jsonl.zstd     （R2）
#   禁  别人工作区 / 第三方 exe

param(
    [ValidateSet('snap','list','restore','verify')]
    [string]$Action = 'snap',
    [string]$Snap = '',
    [switch]$Yes,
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
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$DshHome  = Join-Path $env:USERPROFILE '.dsh'
$Profiles = Join-Path $DshHome 'profiles\desktop'
$ArmorDir = Join-Path $DshHome 'plugins\fujiang-armor\prompts'
$__hzws   = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'; if (-not (Test-Path -LiteralPath $__hzws)) { $__hzws = $PSScriptRoot }
$SnapRoot = Join-Path $__hzws '_backup\config'

function Head($t) {
    Write-Host ''
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
    Write-Host "  $t" -ForegroundColor Cyan
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
}

function Get-Targets {
    $list = @()
    foreach ($p in @(
        (Join-Path $DshHome 'prompt-custom.json'),
        (Join-Path $Profiles 'package.json'),
        (Join-Path $Profiles 'cordis.patch.yml')
    )) { if (Test-Path $p) { $list += Get-Item $p } }
    if (Test-Path $ArmorDir) {
        $list += Get-ChildItem $ArmorDir -Filter '*.md' -File -ErrorAction SilentlyContinue
    }
    $list
}

# ────────────────────────── snap ──────────────────────────
function Do-Snap {
    Head '备份恢复台 · 拍快照'
    $files = Get-Targets
    if ($files.Count -eq 0) { Write-Host '  没找到可备份的文件' -ForegroundColor Yellow; return }

    $ts  = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dir = Join-Path $SnapRoot $ts
    New-Item -ItemType Directory -Path $dir -Force | Out-Null

    $manifest = @()
    foreach ($f in $files) {
        $rel  = $f.FullName.Replace($DshHome, '').TrimStart('\') -replace '[\\/]', '__'
        $dest = Join-Path $dir $rel
        Copy-Item $f.FullName $dest -Force
        $h = (Get-FileHash $f.FullName -Algorithm SHA256).Hash
        $manifest += [pscustomobject]@{
            path = $f.FullName; saved = $rel
            bytes = $f.Length; sha256 = $h
            mtime = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        }
        Write-Host ("  ✓ {0,-32} {1,7} B  {2}…" -f $f.Name, $f.Length, $h.Substring(0,16))
    }
    $manifest | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'manifest.json') -Encoding UTF8
    Write-Host ''
    Write-Host ("  快照 → {0}" -f $dir) -ForegroundColor Green
    Write-Host ("  共 {0} 份，随时可按 3 恢复" -f $manifest.Count)
}

# ────────────────────────── list ──────────────────────────
function Do-List {
    Head '备份恢复台 · 已有快照'
    $snaps = @(Get-ChildItem $SnapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    if ($snaps.Count -eq 0) { Write-Host '  还没有任何快照。先按 1 拍一份。' -ForegroundColor Yellow; return }
    $i = 0
    foreach ($s in $snaps) {
        $i++
        $mf = Join-Path $s.FullName 'manifest.json'
        $n = 0; $b = 0
        if (Test-Path $mf) {
            $m = Get-Content $mf -Raw -Encoding UTF8 | ConvertFrom-Json
            $n = @($m).Count; $b = (@($m) | Measure-Object bytes -Sum).Sum
        }
        Write-Host ("   {0}.  {1}   {2} 份 / {3} B" -f $i, $s.Name, $n, $b)
    }
    Write-Host ''
    Write-Host '  恢复最近一次 → 选 3；恢复指定 → 选 4' -ForegroundColor DarkGray
}

# ────────────────────────── verify（只读） ──────────────────────────
function Do-Verify {
    Head '备份恢复台 · 比对（只读，不写一个字节）'
    $snaps = @(Get-ChildItem $SnapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    if ($snaps.Count -eq 0) { Write-Host '  没有快照可比对' -ForegroundColor Yellow; return }
    $last = $snaps[0]
    $mf = Join-Path $last.FullName 'manifest.json'
    if (-not (Test-Path $mf)) { Write-Host '  最近快照缺 manifest.json' -ForegroundColor Red; return }
    $m = Get-Content $mf -Raw -Encoding UTF8 | ConvertFrom-Json
    Write-Host ("  对照快照：{0}" -f $last.Name)
    Write-Host ''
    $same = 0; $diff = 0
    foreach ($it in @($m)) {
        $cur = if (Test-Path $it.path) { (Get-FileHash $it.path -Algorithm SHA256).Hash } else { '(不存在)' }
        if ($cur -eq $it.sha256) {
            Write-Host ("     {0,-32} 一致" -f (Split-Path $it.path -Leaf)) -ForegroundColor Green
            $same++
        } else {
            Write-Host ("     {0,-32} 已变 {1}…" -f (Split-Path $it.path -Leaf), $cur.Substring(0,[Math]::Min(12,$cur.Length))) -ForegroundColor Yellow
            $diff++
        }
    }
    Write-Host ''
    Write-Host ("  一致 {0} / 已变 {1}" -f $same, $diff)
    if ($diff -gt 0) { Write-Host '  要退回 → 选 3（最近）或 4（指定）' -ForegroundColor DarkGray }
}

# ────────────────────────── restore ──────────────────────────
function Do-Restore {
    param([string]$Target)

    Head '备份恢复台 · 恢复'
    $snaps = @(Get-ChildItem $SnapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    if ($snaps.Count -eq 0) { Write-Host '  没有快照，无从恢复。' -ForegroundColor Red; return }

    $src = if ($Target) { $snaps | Where-Object { $_.Name -eq $Target } | Select-Object -First 1 } else { $snaps[0] }
    if (-not $src) { Write-Host ("  找不到快照 {0}" -f $Target) -ForegroundColor Red; return }

    $mf = Join-Path $src.FullName 'manifest.json'
    if (-not (Test-Path $mf)) { Write-Host '  该快照缺 manifest.json，拒绝恢复（怕乱放）' -ForegroundColor Red; return }
    $m = @(Get-Content $mf -Raw -Encoding UTF8 | ConvertFrom-Json)

    Write-Host ("  取快照：{0}" -f $src.Name)
    Write-Host ''
    Write-Host '  将覆盖：' -ForegroundColor DarkGray
    foreach ($it in $m) { Write-Host ("     {0}" -f $it.path) }

    if (-not $Yes) {
        Write-Host ''
        Write-Host '  按 Y 确认恢复，其它键取消：' -NoNewline
        $ans = Read-Host
        if ($ans -notmatch '^[Yy]') { Write-Host '  已取消，一个字节没写。' -ForegroundColor Yellow; return }
    }

    Write-Host ''
    $ok = 0; $bad = 0
    foreach ($it in $m) {
        $from = Join-Path $src.FullName $it.saved
        if (-not (Test-Path $from)) { Write-Host ("     ✗ 快照缺文件 {0}" -f $it.saved) -ForegroundColor Red; $bad++; continue }
        Copy-Item $from $it.path -Force
        $now = (Get-FileHash $it.path -Algorithm SHA256).Hash
        if ($now -eq $it.sha256) { Write-Host ("     ✓ {0}" -f (Split-Path $it.path -Leaf)) -ForegroundColor Green; $ok++ }
        else { Write-Host ("     ✗ {0} 恢复后哈希不符" -f (Split-Path $it.path -Leaf)) -ForegroundColor Red; $bad++ }
    }
    Write-Host ''
    Write-Host ("  结果：{0} 成功 / {1} 失败" -f $ok, $bad)
    Write-Host '  提示：配置已写回，但要生效需重刷注入或重启（R9：重启由老板亲手点）' -ForegroundColor DarkGray
}

# ────────────────────────── 入口 ──────────────────────────
switch ($Action) {
    'snap'    { Do-Snap }
    'list'    { Do-List }
    'verify'  { Do-Verify }
    'restore' { Do-Restore -Target $Snap }
}
