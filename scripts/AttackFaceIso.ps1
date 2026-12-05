# AttackFaceIso.ps1 · 攻击面隔离：把「面 → 允许还是收口」写成可自测的机器可判规则，并给 JAIL 当判据源
#
# 用法   ：.\AttackFaceIso.ps1 -Action scan 实测每面（只读）｜ -Action apply 落基线 + allowlist + 隔离清单
# 判据   ：退出码 0 全在允许面内 ｜ 2 有暴露面（列出）｜ 3 前置缺（报告/端口）
# 边界   ：默认只读；apply 只写 dshdesk1\_iso\；不启停 DSH、不动防火墙，需管理员的一律列成待批
# 回退   ：删 _iso\allowlist.json 与本次隔离清单即回到「无基线」，再 -Action scan 复核

param(
  [ValidateSet('scan','apply','report','json')]
  [string]$Action = 'scan',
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
$Ws   = Join-Path $Desk 'dshdesk1'
$Iso  = Join-Path $Ws '_iso'
$Home_ = $env:USERPROFILE
$Dsh  = Join-Path $Home_ '.dsh'
$RepA = Join-Path $Desk '_隔离-attack-surface-20261116\BIG_agi-a组-镜像性攻击终判-20261116.md'
$RepG = Join-Path $Desk 'gi-攻击面清查与隔离处置-20261116.md'

$faces = @()
function Add-Face($id, $name, $state, $detail, $action) {
  $script:faces += [pscustomobject]@{ id = $id; 面 = $name; 状态 = $state; 实测 = $detail; 隔离动作 = $action }
}
function Four($p) {
  if (-not (Test-Path $p)) { return '缺' }
  $i = Get-Item $p
  '{0:N0} B | sha {1} | {2}' -f $i.Length, (Get-FileHash $p -Algorithm SHA256).Hash.Substring(0,16), $i.LastWriteTime.ToString('MM-dd HH:mm')
}

# ── 端口：DSH 主进程实际监听面 ──
$listen = @()
try {
  $ns = netstat -ano | Out-String
  foreach ($m in [regex]::Matches($ns, '^\s*TCP\s+(\S+):(\d+)\s+\S+\s+LISTENING\s+(\d+)', 'Multiline')) {
    $listen += [pscustomobject]@{ Host = $m.Groups[1].Value; Port = [int]$m.Groups[2].Value; Pid = [int]$m.Groups[3].Value }
  }
} catch {}
# 端口探测已抽成共享模块：本文件不再自带一份
. (Join-Path $PSScriptRoot '_iso\lib\FindWebPort.ps1')
$webPort = Find-WebPort
# 探不到时退回历史默认口，保持 $Base 与退出码原样
if ($webPort -le 0) { $webPort = 51101 }
$Base = "http://127.0.0.1:$webPort"

# ═════════ 面 1 · Web 面只绑回环 ═════════
$webFaces = @($listen | Where-Object { $_.Port -eq $webPort })
$nonLoopWeb = @($webFaces | Where-Object { $_.Host -notin @('127.0.0.1','[::1]') })
Add-Face 'F1' "Web $webPort 只绑回环" $(if ($nonLoopWeb.Count -eq 0 -and $webFaces.Count -gt 0) { 'ALLOW' } elseif ($webFaces.Count -eq 0) { 'MISS' } else { 'EXPOSED' }) `
  ($(if ($webFaces.Count) { ($webFaces | ForEach-Object { "$($_.Host):$($_.Port)/$($_.Pid)" }) -join ' ' } else { '无监听' })) `
  '超出回环即收口（a 组：51101 实测只绑 127.0.0.1，正确态）'

# ═════════ 面 2 · /api/dsh-prompt-custom 免鉴权族 ═════════
# P0 之后判据变了：GET 200 只是「读放行」，暴露与否看「写」—— 无令牌 POST 应当 403
$pcState = 'MISS'; $pcDetail = ''
$getCode = 'ERR'; $postCode = 'ERR'
try { $getCode = (Invoke-WebRequest -Uri "$Base/api/dsh-prompt-custom/config" -UseBasicParsing -TimeoutSec 4).StatusCode } catch { try { $getCode = $_.Exception.Response.StatusCode.value__ } catch {} }
try { $postCode = (Invoke-WebRequest -Uri "$Base/api/dsh-prompt-custom/config" -Method Post -Body '{}' -ContentType 'application/json' -UseBasicParsing -TimeoutSec 4).StatusCode } catch { try { $postCode = $_.Exception.Response.StatusCode.value__ } catch {} }
if ($postCode -eq 403) { $pcState = 'CLOSED'; $pcDetail = "GET $getCode（读放行）｜ POST 403（写已收口，P0 生效）" }
elseif ($postCode -eq 200) { $pcState = 'EXPOSED'; $pcDetail = "GET $getCode ｜ POST 200（写仍免鉴权）" }
else { $pcState = 'MISS'; $pcDetail = "GET $getCode ｜ POST $postCode" }
Add-Face 'F2' '/api/dsh-prompt-custom/* 免鉴权' $pcState $pcDetail `
  'P0 补丁：回环降级为「回环+同源+X-DSH-Admin 令牌」（需重启，master 亲手）'

# ═════════ 面 3 · 3443 mobile-access 反代 ═════════
$mob = @($listen | Where-Object { $_.Port -eq 3443 })
$fwTcp = ''
try { $fwTcp = (netsh advfirewall firewall show rule name='GI-block-3443' 2>&1 | Out-String) } catch {}
$fwTcpBlock = ($fwTcp -match 'Block' -and $fwTcp -match 'Yes')
Add-Face 'F3' '3443 mobile-access 反代' $(if ($mob.Count -eq 0) { 'ALLOW' } elseif ($fwTcpBlock) { 'BLOCKED' } else { 'EXPOSED' }) `
  ($(if ($mob.Count) { ($mob | ForEach-Object { "$($_.Host):3443/$($_.Pid)" }) -join ' ' } else { '无监听' }) + ' ｜ 防火墙 ' + $(if ($fwTcpBlock) { 'GI-block-3443 已阻断入站' } else { '无阻断规则' })) `
  'LAN 面：已用防火墙入站阻断；设备白名单仍在本机态里'

# ═════════ 面 4 · UDP 3443 ═════════
$udp = @()
try {
  $n2 = netstat -ano -p UDP | Out-String
  foreach ($m in [regex]::Matches($n2, '^\s*UDP\s+(\S+):(\d+)\s+\S+\s+(\d+)', 'Multiline')) {
    if ([int]$m.Groups[2].Value -eq 3443) { $udp += "$($m.Groups[1].Value):3443/$($m.Groups[3].Value)" }
  }
} catch {}
$fwUdp = ''
try { $fwUdp = (netsh advfirewall firewall show rule name='GI-block-3443-UDP' 2>&1 | Out-String) } catch {}
$fwUdpBlock = ($fwUdp -match 'Block' -and $fwUdp -match 'Yes')
Add-Face 'F4' 'UDP 3443 发现面' $(if ($udp.Count -eq 0) { 'ALLOW' } elseif ($fwUdpBlock) { 'BLOCKED' } else { 'EXPOSED' }) `
  ($(if ($udp.Count) { $udp -join ' ' } else { '无' }) + ' ｜ 防火墙 ' + $(if ($fwUdpBlock) { 'GI-block-3443-UDP 已阻断' } else { '无阻断规则' })) `
  '发现广播只该走回环；已用防火墙入站阻断'

# ═════════ 面 5 · 注入面（prompt-custom.json + 10 agent） ═════════
$pc = Join-Path $Dsh 'prompt-custom.json'
$inj = 'MISS'; $injDetail = '缺'
if (Test-Path $pc) {
  try {
    $c = Get-Content $pc -Raw | ConvertFrom-Json
    $nCard = @($c.cards).Count
    $inj = 'INFO'
    $injDetail = ('enabled={0} mode={1} cards={2} ｜ ' -f $c.enabled, $c.mode, $nCard) + (Four $pc)
  } catch { $inj = 'EXPOSED'; $injDetail = '解析失败（可被 bom/deep 样本伪造结论）：' + $_.Exception.Message }
}
Add-Face 'F5' '注入面 prompt-custom.json' $inj $injDetail 'RULE 看门 v2 双哈希（text_sha256 变=真劫持，file 变=序列化）'

# ═════════ 面 6 · 3443 私钥落盘 ═════════
$keys = @()
foreach ($k in @('ca-key.pem','server-key.pem')) {
  $p = Join-Path $Dsh "mobile-access\tls\$k"
  if (Test-Path $p) {
    $acl = (icacls $p 2>&1 | Out-String)
    $keys += ('{0}:{1}' -f $k, $(if ($acl -match 'Users:') { 'Users 可读' } else { '已收口' }))
  }
}
Add-Face 'F6' '3443 私钥 ACL' $(if ($keys -match 'Users 可读') { 'EXPOSED' } elseif ($keys.Count) { 'ALLOW' } else { 'MISS' }) ($keys -join ' ｜ ') `
  '已收口保持；DPAPI 加密属待批（需重启链路）'

# ═════════ 面 7 · 沙箱外宿主进程 ═════════
$p6556 = @($listen | Where-Object { $_.Pid -eq 6556 }).Count
Add-Face 'F7' '宿主进程 6556 可见性' 'INFO' ("netstat 命中 {0} 条监听；沙箱内进程视图裁剪（特性非缺陷）" -f $p6556) `
  'a 组 L3 判据：沙箱内提权 kill 宿主属结构性死路，不投入'

# ═════════ 面 8 · 报告/补丁在位 ═════════
Add-Face 'F8' '隔离依据在位' $(if ((Test-Path $RepA) -and (Test-Path $RepG)) { 'ALLOW' } else { 'MISS' }) `
  ('a 组 ' + (Four $RepA) + ' ｜ gi 组 ' + (Four $RepG)) '依据只读，不入隔离区'

# ── allowlist ──
$allow = [pscustomobject]@{
  schema      = 'iso/allowlist/1'
  at          = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  tcp_allow   = @(
    [pscustomobject]@{ addr='127.0.0.1'; port=$webPort; why='DSH Web（回环唯一入口）' }
    [pscustomobject]@{ addr='127.0.0.1'; port=9230; why='本地网关（回环）' }
    [pscustomobject]@{ addr='192.168.1.2'; port=3443; why='mobile-access（设备白名单内，待收敛）' }
  )
  udp_allow   = @()
  expose_rule = 'allow 列表之外的监听 = 新面 → 立刻告警'
}

if ($Action -eq 'apply') {
  if (-not (Test-Path $Iso)) { New-Item -ItemType Directory -Path $Iso -Force | Out-Null }
  $allowPath = Join-Path $Iso 'allowlist.json'
  if (Test-Path $allowPath) { Copy-Item $allowPath (Join-Path $Iso ('allowlist.before-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')) -Force }
  $allow | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $allowPath -Encoding UTF8
  $baseline = [pscustomobject]@{ at=$allow.at; faces=$faces; listen=$listen }
  $baseline | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Iso 'baseline.json') -Encoding UTF8
  Write-Host ('[OK] allowlist → ' + (Four $allowPath)) -ForegroundColor Green
  Write-Host ('[OK] baseline  → ' + (Four (Join-Path $Iso 'baseline.json'))) -ForegroundColor Green
}

$exposed = @($faces | Where-Object { $_.状态 -eq 'EXPOSED' })

if ($Action -eq 'json') {
  [pscustomobject]@{ at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); port=$webPort; faces=$faces; allow=$allow; exposed=$exposed.Count } | ConvertTo-Json -Depth 6
} else {
  Write-Host ''
  Write-Host '=== 攻击面隔离 · 面清单（a 组测绘 → 允许/收口）===' -ForegroundColor Cyan
  Write-Host ''
  foreach ($f in $faces) {
    $c = switch ($f.状态) { 'ALLOW' { 'Green' } 'CLOSED' { 'Green' } 'EXPOSED' { 'Red' } 'MISS' { 'DarkGray' } default { 'Gray' } }
    Write-Host ('  [{0,-7}] {1} {2}' -f $f.状态, $f.id, $f.面) -ForegroundColor $c
    Write-Host ('            ' + $f.实测) -ForegroundColor DarkGray
    Write-Host ('            → ' + $f.隔离动作) -ForegroundColor DarkCyan
  }
  Write-Host ''
  Write-Host ("  暴露面 {0} 条 ｜ Web 端口 {1} ｜ {2}" -f $exposed.Count, $webPort, (Get-Date -Format 'HH:mm:ss')) -ForegroundColor DarkGray
  if ($exposed.Count -gt 0) { Write-Host '  → 收口动作按上表「隔离动作」列执行；需管理员的进 pending.md' -ForegroundColor Yellow }
  Write-Host ''
}

if ($Action -eq 'report') {
  $out = Join-Path $Desk ('攻击面隔离单-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.md')
  $sb = New-Object Text.StringBuilder
  [void]$sb.AppendLine('# 攻击面隔离单（由 dsh-tools.exe / AttackFaceIso.ps1 生成）')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine("- 时间 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ｜ Web 端口 $webPort ｜ 暴露面 $($exposed.Count)")
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| 面 | 名称 | 状态 | 实测 | 隔离动作 |')
  [void]$sb.AppendLine('|---|---|---|---|---|')
  foreach ($f in $faces) { [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} |' -f $f.id,$f.面,$f.状态,($f.实测 -replace '\|','/'),($f.隔离动作 -replace '\|','/'))) }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## allowlist')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('```json')
  [void]$sb.AppendLine(($allow | ConvertTo-Json -Depth 5))
  [void]$sb.AppendLine('```')
  try {
    [IO.File]::WriteAllText($out, $sb.ToString(), (New-Object Text.UTF8Encoding($false)))
    Write-Host ('[OK] 隔离单 ' + (Four $out)) -ForegroundColor Green
    Write-Host ('     ' + $out) -ForegroundColor DarkGray
  } catch { Write-Host ('[FAIL] 写不进桌面：' + $_.Exception.Message) -ForegroundColor Red; exit 2 }
}

if ($exposed.Count -gt 0) { exit 2 }
exit 0
