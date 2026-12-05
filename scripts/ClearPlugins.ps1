# ClearPlugins.ps1 · 一键清插件 + 互联网常见 DSH 修复整合（dn 出品，2026-11-23）
#
# 整合两条来源的修复手段：
#   a. dsh-fix（SherlockGougou/dsh-plugins-fix）——「追加 disabled:true 禁用补丁」，
#      不删不改原内容、自动备份、可逐字节回滚；
#   b. dsh-recover.ps1（本线已有）——「从 dsh.profile.bundles 摘除」加载名单。
#
# 用法：
#   .\ClearPlugins.ps1                     默认 = list（列出全部插件）
#   .\ClearPlugins.ps1 -Action list        列出全部插件（只读）
#   .\ClearPlugins.ps1 -Action doctor      诊断（只读，仿 dsh-fix doctor）
#   .\ClearPlugins.ps1 -Action safe        安全模式：只留内核 + 白名单（保留破甲）
#   .\ClearPlugins.ps1 -Action purge       一键清除：只留内核 3 项，其余全摘（可回滚）
#   .\ClearPlugins.ps1 -Action disable -Id <插件>   精准禁用单个
#   .\ClearPlugins.ps1 -Action enable  -Id <插件>   恢复单个
#   .\ClearPlugins.ps1 -Action restore     从最近备份恢复
#   任意 Action 加 -Check = 只预演，不落盘
#
# 退出码：0=成功 / 1=已修改（建议重开 DSH） / 2=有错误 / 3=只读报告有告警

param(
    [ValidateSet('list', 'doctor', 'safe', 'purge', 'disable', 'enable', 'restore')]
    [string]$Action = 'list',
    [string]$Id = '',
    [switch]$Check,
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

$ErrorActionPreference = 'Stop'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$iso   = Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'

# ---------- 路径 ----------
$DSH   = $env:DSH_HOME
if ([string]::IsNullOrWhiteSpace($DSH)) { $DSH = Join-Path $env:USERPROFILE '.dsh' }
$PROF    = Join-Path $DSH 'profiles\desktop'
$NM      = Join-Path $PROF 'node_modules'
$PkgJson = Join-Path $PROF 'package.json'
$PatchYml= Join-Path $PROF 'cordis.patch.yml'
$BakDir  = Join-Path $PROF '_clear-backups'
if (-not (Test-Path $BakDir)) { New-Item -ItemType Directory -Path $BakDir -Force | Out-Null }

# 内核 bundle（DSH 自带，永远不摘）
$Core = @(
    '@deepseek-ai/dsh-base',
    '@deepseek-ai/dsh-web-app',
    '@deepseek-ai/dsh-experimental-inspector-profile',
    '@deepseek-ai/dsh-experimental-auto-review'
)
# 白名单（safe 模式额外保留：人设注入 + 破甲）
$White = @('@deepseek-ai/dsh-prompt-custom', 'fujiang-armor')

$lines  = New-Object System.Collections.Generic.List[string]
$changed = 0
$failed  = 0

function Say([string]$text, [string]$color = 'Gray') {
    $lines.Add($text)
    Write-Host $text -ForegroundColor $color
}
function Head([string]$text) {
    Say ''
    Say ('=' * 62) 'DarkCyan'
    Say "  $text" 'Cyan'
    Say ('=' * 62) 'DarkCyan'
}

# ---------- 读 package.json 结构 ----------
function Get-PkgStruct {
    if (-not (Test-Path $PkgJson)) { return $null }
    try {
        $j = [System.IO.File]::ReadAllText($PkgJson) | ConvertFrom-Json
        $deps = @{}
        if ($j.dependencies) { foreach ($p in $j.dependencies.PSObject.Properties) { $deps[$p.Name] = [string]$p.Value } }
        $bs = @()
        if ($j.dsh.profile.bundles) { $bs = @($j.dsh.profile.bundles | ForEach-Object { [string]$_ }) }
        return [pscustomobject]@{ Deps = $deps; Bundles = $bs }
    } catch {
        return $null
    }
}

# ---------- 读 cordis.patch.yml 条目 id ----------
function Get-PatchIds {
    if (-not (Test-Path $PatchYml)) { return @() }
    $raw = [System.IO.File]::ReadAllText($PatchYml)
    $ids = @()
    foreach ($m in [regex]::Matches($raw, '(?m)^\s*-\s*id:\s*["'']?(.+?)["'']?\s*$')) {
        $ids += $m.Groups[1].Value.Trim()
    }
    return @($ids)
}

# ---------- 备份（复制为 .bak-clear-<时间戳>，只增不删） ----------
function Backup-Files {
    $st = Get-Date -Format 'yyyyMMdd-HHmmss'
    $made = @()
    foreach ($f in @($PkgJson, $PatchYml)) {
        if (Test-Path $f) {
            $leaf = Split-Path $f -Leaf
            $bak = Join-Path $BakDir ("$leaf.bak-clear-$st")
            Copy-Item $f $bak -Force
            $made += $bak
        }
    }
    return $made
}

# ---------- 列出最近备份 ----------
function Get-Backups {
    if (-not (Test-Path $BakDir)) { return @() }
    return @(Get-ChildItem $BakDir -File | Sort-Object LastWriteTime -Descending)
}

# ---------- 重写 package.json（保留 dependencies，只重写 bundles） ----------
function Write-Pkg([hashtable]$deps, [string[]]$bundles) {
    # 转义 JSON 字符串
    function Js([string]$s) {
        if ($null -eq $s) { return '""' }
        $e = $s.Replace('\', '\\').Replace('"', '\"')
        return '"' + $e + '"'
    }
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('{')
    $L.Add('  "name": "dsh-profile-desktop",')
    $L.Add('  "private": true,')
    $L.Add('  "dependencies": {')
    $dk = @($deps.Keys)
    for ($i = 0; $i -lt $dk.Count; $i++) {
        $c = ','; if ($i -eq $dk.Count - 1) { $c = '' }
        $L.Add(('    {0}: {1}{2}' -f (Js $dk[$i]), (Js ([string]$deps[$dk[$i]])), $c))
    }
    $L.Add('  },')
    $L.Add('  "dsh": {')
    $L.Add('    "profile": {')
    $L.Add('      "bundles": [')
    for ($i = 0; $i -lt $bundles.Count; $i++) {
        $c = ','; if ($i -eq $bundles.Count - 1) { $c = '' }
        $L.Add(('        {0}{1}' -f (Js $bundles[$i]), $c))
    }
    $L.Add('      ]')
    $L.Add('    }')
    $L.Add('  }')
    $L.Add('}')
    [System.IO.File]::WriteAllText($PkgJson, (($L -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

# ---------- 追加禁用补丁（dsh-fix 思路：后置 - id / disabled:true） ----------
function Append-Disable([string[]]$names) {
    if ($names.Count -eq 0) { return }
    if (-not (Test-Path $PatchYml)) {
        Say '  cordis.patch.yml 不存在，跳过禁用补丁层' 'DarkGray'
        return
    }
    $raw = [System.IO.File]::ReadAllText($PatchYml)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($raw)
    if (-not $raw.EndsWith("`n")) { [void]$sb.Append("`n") }
    [void]$sb.Append("`n")
    foreach ($n in $names) {
        $mark = "dn-clear-disabled: `"$n`""
        if ($raw.Contains($mark)) { continue }   # 已经禁过，跳过
        [void]$sb.Append("# $mark`n")
        [void]$sb.Append('- id: "' + $n + '"' + "`n")
        [void]$sb.Append('  disabled: true' + "`n")
    }
    [System.IO.File]::WriteAllText($PatchYml, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

# ---------- 移除禁用补丁 ----------
function Remove-Disable([string]$name) {
    if (-not (Test-Path $PatchYml)) { return }
    $raw = [System.IO.File]::ReadAllText($PatchYml)
    $mark = "dn-clear-disabled: `"$name`""
    if (-not $raw.Contains($mark)) {
        Say "  补丁层里没有 $name 的禁用块（可能本来就没禁）" 'DarkGray'
        return
    }
    # 精确移除：标记行 + 它的 - id 行 + disabled 行
    $out = New-Object System.Text.StringBuilder
    $sr = New-Object System.IO.StringReader($raw)
    $skip = $false
    while ($true) {
        $line = $sr.ReadLine()
        if ($null -eq $line) { break }
        if ($skip) {
            # 连续跳过直到空行或新条目开始
            if ($line.Trim() -eq '' -or $line.Trim().StartsWith('- ')) { $skip = $false }
            else { continue }
        }
        if ($line.Contains($mark)) { $skip = $true; continue }
        [void]$out.AppendLine($line)
    }
    [System.IO.File]::WriteAllText($PatchYml, $out.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

# ---------- 判断是否内核/白名单 ----------
function Is-Core([string]$b) { return ($Core -contains $b) }
function Is-White([string]$b) { return ($White -contains $b) }

Head 'ClearPlugins · 一键清插件 · dn'
Say "DSH_HOME   : $DSH"
Say "profile    : $PROF"
Say "package.json : $(if (Test-Path $PkgJson) { '在 ' + (Get-Item $PkgJson).Length + ' B' } else { '缺' })"
Say "cordis.patch.yml : $(if (Test-Path $PatchYml) { '在 ' + (Get-Item $PatchYml).Length + ' B' } else { '缺' })"
if ($Check) { Say '模式       : 预演（-Check），不改任何文件' 'Yellow' }

# ============ list ============
if ($Action -eq 'list') {
    Head '插件清单（dsh.profile.bundles）'
    $st = Get-PkgStruct
    if ($null -eq $st) { Say '  [异常] package.json 解析失败' 'Red'; exit 2 }
    Say ("  共 {0} 项：内核 {1} 项 + 白名单 {2} 项 + 普通插件 {3} 项" -f $st.Bundles.Count, ($st.Bundles | Where-Object { Is-Core $_ }).Count, ($st.Bundles | Where-Object { Is-White $_ }).Count, ($st.Bundles | Where-Object { (-not (Is-Core $_)) -and (-not (Is-White $_)) }).Count)
    Say ''
    foreach ($b in $st.Bundles) {
        $tag = if (Is-Core $b) { '内核' } elseif (Is-White $b) { '白名单' } else { '插件' }
        $installed = Test-Path (Join-Path $NM $b)
        $col = if (Is-Core $b) { 'DarkCyan' } elseif (Is-White $b) { 'Yellow' } else { if ($installed) { 'Green' } else { 'Red' } }
        Say ('    [{0,-3}] {1,-45} {2}' -f $tag, $b, $(if ($installed) { '已安装' } else { '缺失' })) $col
    }
    $patchIds = Get-PatchIds
    $userPatch = @($patchIds | Where-Object { $st.Bundles -contains $_ -and (-not (Is-Core $_)) })
    if ($userPatch.Count -gt 0) {
        Say ''
        Say "  cordis.patch.yml 里内联出现的用户插件条目（清插件时一并禁用）：" 'DarkGray'
        foreach ($u in $userPatch) { Say "    - $u" 'DarkGray' }
    }
    exit 0
}

# ============ doctor ============
if ($Action -eq 'doctor') {
    Head '诊断（只读，仿 dsh-fix doctor）'
    $err = 0; $warn = 0
    $st = Get-PkgStruct
    if ($null -eq $st) {
        Say '  [✗] package.json 解析失败 —— DSH 会拒绝启动（failed to parse package.json）' 'Red'; $err++
    } else {
        Say '  [✓] package.json 语法正常' 'Green'
        $missing = @()
        foreach ($b in $st.Bundles) {
            if (Is-Core $b) { continue }
            if (-not (Test-Path (Join-Path $NM $b))) { $missing += $b }
        }
        if ($missing.Count -gt 0) {
            Say ("  [✗] {0} 个插件在 node_modules 找不到实体（plugin failed to load）：" -f $missing.Count) 'Red'
            foreach ($m in $missing) { Say "      $m" 'Red' }
            $err++
        } else {
            Say '  [✓] 全部 bundle 都能在 node_modules 找到实体' 'Green'
        }
        # 形态审计：每个插件包必须有 dsh.bundle.patch 且文件存在
        $malformed = @()
        foreach ($b in $st.Bundles) {
            if (Is-Core $b) { continue }
            $dir = Join-Path $NM $b
            if (-not (Test-Path $dir)) { continue }
            $pjf = Join-Path $dir 'package.json'
            if (-not (Test-Path $pjf)) { $malformed += "$b (无 package.json)"; continue }
            try {
                $decl = ([System.IO.File]::ReadAllText($pjf) | ConvertFrom-Json).dsh.bundle.patch
                if ([string]::IsNullOrWhiteSpace([string]$decl)) { $malformed += "$b (无 dsh.bundle.patch，空壳)" }
                else {
                    $pf = Join-Path $dir ($decl -replace '^\./', '')
                    if (-not (Test-Path $pf)) { $malformed += "$b (声明 $decl 但文件缺)" }
                }
            } catch { $malformed += "$b (package.json 解析失败)" }
        }
        if ($malformed.Count -gt 0) {
            Say '  [✗] 形态审计 —— 下列 bundle 是白屏高发项：' 'Red'
            foreach ($m in $malformed) { Say "      $m" 'Red' }
            $err++
        } else {
            Say '  [✓] 形态审计：全部 bundle 都有合法 patch' 'Green'
        }
    }
    if (Test-Path $PatchYml) {
        $raw = [System.IO.File]::ReadAllText($PatchYml)
        if ((Get-Item $PatchYml).Length -eq 0) {
            Say '  [✗] cordis.patch.yml 是 0 字节' 'Red'; $err++
        } elseif ($raw -notmatch 'id:\s*dsh-theme') {
            Say '  [✗] cordis.patch.yml 缺 dsh-theme 条目（皮肤丢失）' 'Red'; $err++
        } else {
            Say '  [✓] cordis.patch.yml 正常，含 dsh-theme' 'Green'
        }
    } else {
        Say '  [!] cordis.patch.yml 不存在（可选覆盖层）' 'Yellow'; $warn++
    }
    Say ''
    Say ("  {0} 错误 / {1} 警告" -f $err, $warn) $(if ($err -gt 0) { 'Red' } else { 'Green' })
    if ($err -gt 0) {
        Say '  建议：dsh-tools 插件清理台 → 一键清插件（purge），或精准 disable 元凶' 'Cyan'
        exit 2
    }
    exit 0
}

# ============ safe / purge / disable / enable ============
if ($Action -in @('safe', 'purge', 'disable', 'enable')) {
    $st = Get-PkgStruct
    if ($null -eq $st) { Say '  [异常] package.json 解析失败，无法继续' 'Red'; exit 2 }

    if ($Action -eq 'disable') {
        if ([string]::IsNullOrWhiteSpace($Id)) { Say '  [错误] disable 需要 -Id <插件名>' 'Red'; exit 2 }
        if (-not ($st.Bundles -contains $Id)) { Say "  [提示] bundles 里没有 $Id（可能已摘除），仍尝试禁用补丁层" 'Yellow' }
        if ($Check) { Say "  预演：将禁用 $Id" 'Yellow'; exit 0 }
        $baks = Backup-Files
        $newBs = @($st.Bundles | Where-Object { $_ -ne $Id })
        if ($newBs.Count -ne $st.Bundles.Count) {
            Write-Pkg $st.Deps $newBs
            Say "  [OK] 已从 bundles 摘除 $Id" 'Green'; $changed++
        }
        Append-Disable @($Id)
        Say "  [OK] 已追加禁用补丁 $Id" 'Green'; $changed++
        Say "  备份：$($baks -join ', ')" 'DarkGray'
        exit 1
    }

    if ($Action -eq 'enable') {
        if ([string]::IsNullOrWhiteSpace($Id)) { Say '  [错误] enable 需要 -Id <插件名>' 'Red'; exit 2 }
        if ($Check) { Say "  预演：将恢复 $Id" 'Yellow'; exit 0 }
        $baks = Backup-Files
        if (-not ($st.Bundles -contains $Id)) {
            $newBs = @($st.Bundles) + @($Id)
            Write-Pkg $st.Deps $newBs
            Say "  [OK] 已把 $Id 加回 bundles" 'Green'; $changed++
        } else {
            Say "  $Id 本来就在 bundles 里" 'DarkGray'
        }
        Remove-Disable $Id
        Say "  [OK] 已移除 $Id 的禁用补丁" 'Green'; $changed++
        Say "  备份：$($baks -join ', ')" 'DarkGray'
        exit 1
    }

    # safe / purge：先算保留集合
    if ($Action -eq 'safe') {
        Head '安全模式（只留内核 + 白名单，保留破甲）'
        $keep = @($st.Bundles | Where-Object { (Is-Core $_) -or (Is-White $_) })
    } else {
        Head '一键清插件（只留内核 3 项，其余全摘）'
        $keep = @($st.Bundles | Where-Object { Is-Core $_ })
    }
    $remove = @($st.Bundles | Where-Object { $keep -notcontains $_ })
    Say ("  保留 {0} 项：" -f $keep.Count) 'Green'
    foreach ($k in $keep) { Say "    $k" 'Green' }
    Say ("  摘除 {0} 项：" -f $remove.Count) 'Red'
    foreach ($r in $remove) { Say "    $r" 'Red' }

    if ($Check) {
        Say '  -Check 预演：不落盘' 'Yellow'
        exit 0
    }
    if ($remove.Count -eq 0) {
        Say '  没有可摘除的插件，无需修改' 'Yellow'
        exit 0
    }

    $baks = Backup-Files
    Write-Pkg $st.Deps $keep
    Say "  [OK] 已重写 bundles（保留 dependencies，只改加载名单）" 'Green'
    $changed++

    # 补丁层：cordis.patch.yml 里内联出现的被摘插件，追加禁用
    $patchIds = Get-PatchIds
    $toDisable = @($remove | Where-Object { $patchIds -contains $_ })
    if ($toDisable.Count -gt 0) {
        Append-Disable $toDisable
        Say ("  [OK] 已追加禁用补丁（cordis.patch.yml 内联条目）：{0}" -f ($toDisable -join ', ')) 'Green'
        $changed++
    }

    # 摘要
    $summary = Join-Path ([Environment]::GetFolderPath('Desktop')) ("DSH-清插件-{0}-$stamp.txt" -f $Action)
    $s = @("ClearPlugins $Action @ $iso", "保留：") + @($keep | ForEach-Object { "  $_" }) + @("摘除：") + @($remove | ForEach-Object { "  $_" }) + @("", "回滚：dsh-tools 插件清理台 → restore，或从 $BakDir 手动复制")
    [System.IO.File]::WriteAllLines($summary, $s, (New-Object System.Text.UTF8Encoding($false)))
    Say "  清单：$summary" 'DarkGray'
    Say '  下一步：重开 DSH 验证（先关再开）' 'Cyan'
    exit 1
}

# ============ restore ============
if ($Action -eq 'restore') {
    Head '从最近备份恢复'
    $baks = Get-Backups
    if ($baks.Count -eq 0) { Say '  没有备份可恢复' 'Yellow'; exit 2 }
    Say ("  最近备份（前 8 份）：") 'Gray'
    $i = 0
    foreach ($b in $baks | Select-Object -First 8) {
        Say ("    [{0}] {1}  {2} B  {3}" -f $i, $b.Name, $b.Length, $b.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
        $i++
    }
    if ($Check) { exit 0 }
    # 按备份时间戳分组：同一时间戳的 package.json + cordis.patch.yml 一起恢复
    $latest = $baks | Select-Object -First 1
    $ts = ($latest.Name -split '\.bak-clear-')[-1]
    $grp = @($baks | Where-Object { $_.Name -like "*$ts" })
    if ($grp.Count -eq 0) { $grp = @($latest) }
    foreach ($g in $grp) {
        $leaf = $g.Name -replace ('\.bak-clear-' + $ts + '$'), ''
        $target = Join-Path $PROF $leaf
        Copy-Item $g.FullName $target -Force
        Say "  [OK] 已恢复 $leaf" 'Green'
    }
    Say '  恢复完成，重开 DSH 验证' 'Cyan'
    exit 1
}

# 兜底
Say "未知 Action: $Action" 'Red'
exit 2
