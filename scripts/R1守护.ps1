# R1 守护 · 碰 R1 的加固全在本地可恢复前提下
# 2026-11-14 04:22  d5（dn）  老板令「r1相关加固自己也加进那个dn的exe」
#
# 为什么存在：check-r1 只出退出码，改完注入源没有一条能一键回到上一刻的路。
#             本脚本把「拍快照 / 自检 / 回滚」三件事做成一个入口，exe 的 R 键调它。
#
# 三动作
#   check    只读：跑 check-r1.ps1 + 拉 live preview → 四项结论
#   backup   碰 R1 前必做：prompt-custom.json + fujiang-armor\prompts\*.md 全拍快照
#   restore  出事回滚：从最近快照原样放回 + 自动复验
#
# 硬边界（代码里只出现这三个路径，别处一行都碰不到）
#   1  ~\.dsh\prompt-custom.json
#   2  ~\.dsh\plugins\fujiang-armor\prompts\*.md
#   3  ~\.dsh\plugins\fujiang-armor\   （备份用，读）
#   禁碰 app.asar / sessions\** / 别人工作区

param(
    [ValidateSet('check','backup','restore')]
    [string]$Action = 'check',
    [int]$Port = 0,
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
$Prompt   = Join-Path $DshHome 'prompt-custom.json'
$ArmorDir = Join-Path $DshHome 'plugins\fujiang-armor\prompts'
$Ws       = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'; if (-not (Test-Path -LiteralPath $Ws)) { $Ws = $PSScriptRoot }
$SnapRoot = Join-Path $Ws '_backup\r1'
$HitRx    = 'must begin with'
$Ws    = Join-Path ([Environment]::GetFolderPath('Desktop')) 'dshdesk1'; if (-not (Test-Path -LiteralPath $Ws)) { $Ws = $PSScriptRoot }

function Head($t) {
    Write-Host ''
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
    Write-Host "  $t" -ForegroundColor Cyan
    Write-Host ('─' * 58) -ForegroundColor DarkCyan
}

function Get-Targets {
    $list = @()
    if (Test-Path $Prompt) { $list += Get-Item $Prompt }
    if (Test-Path $ArmorDir) {
        $list += Get-ChildItem $ArmorDir -Filter '*.md' -File -ErrorAction SilentlyContinue
    }
    $list
}

function Detect-Port {
    if ($Port -gt 0) { return $Port }
    try {
        $line = netstat -ano | Select-String 'LISTENING' | Select-String '127\.0\.0\.1:' | Select-Object -First 1
        if ($line) {
            $m = [regex]::Match($line.ToString(), '127\.0\.0\.1:(\d+)')
            if ($m.Success) { return [int]$m.Groups[1].Value }
        }
    } catch { }
    return 0
}

# ────────────────────────── check（只读） ──────────────────────────
function Do-Check {
    Head 'R1 守护 · 自检（只读，一个字节不写）'
    $exit = $null
    $script = Join-Path $Ws 'check-r1.ps1'
    if (Test-Path $script) {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script *>&1
        $exit = $LASTEXITCODE
        $out | Select-Object -Last 8 | ForEach-Object { '  ' + $_ }
    } else {
        Write-Host '  check-r1.ps1 不在，跳过 ①' -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host ("  ① check-r1 退出码 : {0}" -f $(if ($null -eq $exit) { '未跑' } else { "$exit（0 全清 / 2 事故 / 3 仅备份池 / 4 live 失败）" }))

    $p = Detect-Port
    if ($p -gt 0) {
        try {
            $prev = Invoke-RestMethod "http://127.0.0.1:$p/api/dsh-prompt-custom/preview" -TimeoutSec 8
            $hit  = [bool]($prev.effective -match $HitRx)
            $len  = if ($prev.effective) { $prev.effective.Length } else { 0 }
            Write-Host ("  ② live 注入       : 端口 {0} · armed={1} · injected={2} · 长度 {3}" -f $p, $prev.armed, $prev.injected, $len)
            Write-Host ("  ③ R1 命中         : {0}" -f $(if ($hit) { '⚠ True —— 事故级，立刻跑 restore' } else { 'False —— 干净' }))
        } catch {
            Write-Host ("  ② live 注入       : 端口 {0} 无响应（DSH 未跑属正常）" -f $p) -ForegroundColor Yellow
            Write-Host '  ③ R1 命中         : 未验（live 拿不到）' -ForegroundColor Yellow
        }
    } else {
        Write-Host '  ② live 注入       : 未探测到端口' -ForegroundColor Yellow
        Write-Host '  ③ R1 命中         : 未验' -ForegroundColor Yellow
    }

    Write-Host ''
    $snaps = @(Get-ChildItem $SnapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($snaps.Count -gt 0) {
        Write-Host ("  ④ 可用快照        : {0} 个，最近 {1}（{2}）" -f $snaps.Count, $snaps[0].Name, $snaps[0].LastWriteTime.ToString('MM-dd HH:mm:ss'))
    } else {
        Write-Host '  ④ 可用快照        : 暂无 —— 碰 R1 之前先跑 backup' -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host '  总结：' -NoNewline
    if ($exit -eq 2 -or ($exit -ne $null -and $hit)) {
        Write-Host '有事故级问题 → 跑 R1守护.ps1 restore' -ForegroundColor Red
    } elseif ($exit -eq 3) {
        Write-Host '运行时干净，备份池有旧句（已知遗留，别用旧备份回滚 R1）' -ForegroundColor Yellow
    } elseif ($exit -eq 0) {
        Write-Host '全清' -ForegroundColor Green
    } else {
        Write-Host '见上面各项' -ForegroundColor Yellow
    }
}

# ────────────────────────── backup ──────────────────────────
function Do-Backup {
    Head 'R1 守护 · 拍快照（碰 R1 之前必做）'
    $ts  = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dir = Join-Path $SnapRoot "before-$ts"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null

    $files = Get-Targets
    if ($files.Count -eq 0) {
        Write-Host '  没有可备份的目标（prompt-custom 与 armor prompts 都不在）' -ForegroundColor Yellow
        return
    }

    $manifest = @()
    foreach ($f in $files) {
        $leaf = $f.Name
        $dest = Join-Path $dir $leaf
        Copy-Item $f.FullName $dest -Force
        $h = Get-FileHash $f.FullName -Algorithm SHA256
        $manifest += [pscustomobject]@{
            path  = $f.FullName
            bytes = $f.Length
            sha256= $h.Hash
            mtime = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        }
        Write-Host ("  ✓ {0,-28} {1,7} B  {2}…" -f $leaf, $f.Length, $h.Hash.Substring(0, 16))
    }

    $manifest | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'manifest.json') -Encoding UTF8
    Write-Host ''
    Write-Host ("  快照目录 : {0}" -f $dir) -ForegroundColor Green
    Write-Host ("  文件数   : {0}   清单 manifest.json 已写" -f $manifest.Count)
    Write-Host '  回滚命令 : R1守护.ps1 restore' -ForegroundColor DarkGray
}

# ────────────────────────── restore ──────────────────────────
function Do-Restore {
    Head 'R1 守护 · 回滚到最近快照'
    $snaps = @(Get-ChildItem $SnapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($snaps.Count -eq 0) {
        Write-Host '  没有可用快照，无法回滚。' -ForegroundColor Red
        return
    }
    $last = $snaps[0]
    $mf   = Join-Path $last.FullName 'manifest.json'
    if (-not (Test-Path $mf)) {
        Write-Host ('  快照 {0} 缺 manifest.json，拒绝回滚（怕乱放）' -f $last.Name) -ForegroundColor Red
        return
    }

    Write-Host ("  取快照 : {0}（{1}）" -f $last.Name, $last.LastWriteTime.ToString('MM-dd HH:mm:ss'))
    $manifest = Get-Content $mf -Raw -Encoding UTF8 | ConvertFrom-Json

    $ok = 0; $bad = 0
    foreach ($it in $manifest) {
        $src = Join-Path $last.FullName (Split-Path $it.path -Leaf)
        if (-not (Test-Path $src)) { Write-Host ("  ✗ 快照缺文件 {0}" -f $it.path) -ForegroundColor Red; $bad++; continue }
        $cur = if (Test-Path $it.path) { (Get-FileHash $it.path -Algorithm SHA256).Hash } else { '(不存在)' }
        $state = if ($cur -eq $it.sha256) { '未变' } else { '将从 ' + $cur.Substring(0, [Math]::Min(12, $cur.Length)) + '… 恢复' }
        Copy-Item $src $it.path -Force
        $new = (Get-FileHash $it.path -Algorithm SHA256).Hash
        if ($new -eq $it.sha256) {
            Write-Host ("  ✓ {0,-28} {1}" -f (Split-Path $it.path -Leaf), $state) -ForegroundColor Green
            $ok++
        } else {
            Write-Host ("  ✗ {0,-28} 恢复后哈希不符" -f (Split-Path $it.path -Leaf)) -ForegroundColor Red
            $bad++
        }
    }

    Write-Host ''
    Write-Host ("  结果：{0} 成功 / {1} 失败" -f $ok, $bad)
    Write-Host '  自动复验：' -ForegroundColor DarkGray
    Do-Check
}

# ────────────────────────── 入口 ──────────────────────────
switch ($Action) {
    'check'   { Do-Check }
    'backup'  { Do-Backup }
    'restore' { Do-Restore }
}
