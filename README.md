# dsh-console · DSH 控制台

单文件 Windows 控制台工具箱：**宿主体检 · 端口溯源 · 会话统计 · 配置校验 · 备份修复**。
一个 exe，21 个脚本内嵌，零依赖，复制即用。

`
dsh-tools-core.exe            # 双击 = 菜单
dsh-tools-core.exe sys all    # 全系统只读体检，出报告
dsh-tools-core.exe sys sess   # DSH 会话体检（多帧 zstd 真解）
dsh-tools-core.exe sys llm     # 模型花费：token 与参考金额按模型/按天
dsh-tools-core.exe version    # 自证：字节 / sha / 资源清单
`

---

## 它解决什么

跑本地大模型 / 自托管 Agent 宿主的人都会遇到同一类问题：**出事了，但不知道去哪看**。

- 端口被谁占了？→ `sys ports` 端口 → PID → 进程名 → 完整命令行
- 8199 起不来？→ `sys ports` 末尾直接比对 Windows 保留区间（Hyper-V / WSL 会静默占段）
- 模型越跑越慢、上下文越来越贵？→ `sys sess` 解开会话日志，看压缩次数、重试次数、工具调用比
- 这周花了多少钱、缓存命中多少？→ `sys llm` 从 usage 字段累加 token，按模型/按天出表
- 改了配置文件下次启动就崩？→ `sys dsh` 真解析 `cordis.patch.yml`，解析不过当场红
- 开机变慢、莫名多出计划任务？→ `sys startup` 启动项 + 非微软计划任务 + 结果码
- 蓝屏过但没人看？→ `sys evt` 按 Provider/EventID 归类（1001 蓝屏 / 1000 崩溃 / 41 断电）

这些事单看每条都能手工做，但没人愿意在出故障的当口现查 WMI 字段名。

## 它不做什么

- 不改注册表、不删文件、不动服务（`sys` 组全部只读）
- 不联网、不上报、不需要 key
- 修复类动作（`fix` / `backup` / `close` / `launch`）**必须由你敲子命令**，且先拍快照

---

## 快速开始

`powershell
# 1. 拿 exe（或自己编，见「构建」）
# 2. 先看它能干什么
.\dsh-tools-core.exe help

# 3. 换机器 / 换用户后的第一件事：路径探测
.\dsh-tools-core.exe findpath

# 4. 全系统只读体检（约 10 秒，写一份报告）
.\dsh-tools-core.exe sys all

# 5. 只查一件事
.\dsh-tools-core.exe sys ports
`

`sys all` 的报告落在 exe 同级的 `_run\sysreport-yyyyMMdd-HHmmss.txt`（UTF-8 BOM，记事本直接打开）。

---

## 命令矩阵

### 系统诊断 `sys`（16 项，全只读）

| 子命令 | 内容 |
|---|---|
| `sys` / `overview` | 一屏概览：系统 + 监听端口 + 关键进程 + 宿主现场 |
| `sys info` | 版本 / CPU / 内存 / 主板 / BIOS / 开机时长 / 补丁 / 卷 |
| `sys ports [all]` | 端口 → PID → 进程 → 命令行；末尾比对保留区间冲突 |
| `sys procs [关键字]` | 内存 Top20 + 宿主相关进程 + 父 PID + 启动时间 |
| `sys net` | 代理三处对比（环境变量 / WinHTTP / IE 注册表）、DNS、网关、对外监听 |
| `sys startup` | Run / RunOnce / 启动文件夹 + 非微软计划任务（含结果码） |
| `sys svc` | 非微软服务 + 第三方驱动 |
| `sys evt [n]` | 最近 n 条 Error/Critical + 蓝屏 1001 / 崩溃 1000 / 断电 41 各 5 条 |
| `sys disk [路径]` | 卷容量 + 大文件 Top15（10 秒上限，跳过 node_modules 等） |
| `sys path` | PATH 同名冲突 + 运行时版本矩阵 + git 全局配置风险 |
| `sys sec` | Defender / 防火墙 / UAC / 执行策略 / 对外暴露面 |
| `sys dsh` | 宿主现场：会话字节数、插件与 bundle、端口归属、patch 真解析、配置体检 |
| `sys sess [n\|all]` | 会话体检：多帧 zstd 切帧真解，输出压缩/重试/时长/反模式判据 |
| `sys llm [n\|all]` | 模型花费：usage 累加，按模型/按天 + 缓存命中率 + 参考金额（价格表可覆盖） |
| `sys scriptsrc [目录]` | 脚本溯源：内嵌资源与源文件逐个 sha256 比对，红项=跑的不是当前源 |
| `sys all` | 全跑一遍 → 报告文件 |

### 宿主维护

| 命令 | 作用 |
|---|---|
| `menu` | 交互菜单（默认） |
| `status` | 进程数 + 端口 + 关键路径存在性 |
| `check` / `fixcheck` | 只读体检 / 修复预演（一个字节都不改） |
| `fix` | 内置修复（要求宿主已关闭，先自动拍快照） |
| `snapshot` / `backup` | 拍快照 / 列快照 |
| `close` / `launch` | 关闭 / 启动宿主 |
| `findpath` | 探测全部路径 + 存在性 + 端口 |
| `v` / `version` | 自证：字节 / sha16 / 时间 / 资源清单 |
| `selftest` | 跑全部只读项，21 项逐一报 OK |

### 扩展线（按需，不碰不影响主流程）

`guard` 护盾 · `swap` 框架更换 · `iso` 攻击面隔离 · `jail` 进程守卫 · `break` 执行器 · `circle` 圈地企划 · `hot` 热重载 · `admin` 提权检查 · `hold` 常驻通道 · `clear` 插件清理 · `extract` 释放内置脚本

每个都有独立 `help`：`dsh-tools-core.exe <子命令> help`。

---

## 退出码

| 码 | 含义 |
|---|---|
| 0 | 正常 |
| 2 | 有红项（体检发现问题）或子命令失败 |
| 3 | 找不到 C# 编译器（仅构建时） |

`sys` 组统一 `0 = 正常 / 2 = 有红项`，方便接 CI 或计划任务。

---

## 构建

要求：Windows + .NET Framework 4.x（系统自带 csc 即可）。

`powershell
git clone https://github.com/<你的账号>/dsh-console.git
cd dsh-console
.\build.ps1              # 编译 + 资源校验 + 10 项冒烟
.\build.ps1 -Verify      # 额外比对内嵌资源 sha256 与 scripts/ 源文件
`

产物 `dist\dsh-tools-core.exe`。构建脚本做四件事：

1. 校验 `src/` 与 `scripts/` 全部源文件在位
2. 找 csc（Framework64 → Framework → v3.5 → Roslyn）
3. `csc /target:exe /resource:<file>,<name> ...` 把 21 个脚本打进 exe
4. 回读内嵌资源 + 跑只读冒烟矩阵

> 编译失败会直接停掉后续校验，不会拿旧产物冒充成功。
>
> 用 .NET Framework 自带 csc 编译时，产物**不保证逐字节可复现**（PE 头带时间戳，老 csc 不支持 `/deterministic`）。字节数稳定，sha256 每次不同 —— Release 附件请以对应 tag 的 sha256 为准。

## 目录结构

`
dsh-console/
├── src/
│   ├── DshTools.cs        主程序：路径探测 / 修复 / 备份 / 菜单 / 分发
│   └── DshSys.cs          sys 组 16 项 + 中文宽度对齐 / WMI / netstat 解析
├── scripts/               21 个内嵌脚本（运行期释放到 _run\ 执行）
│   ├── dsh-recover.ps1    崩溃恢复
│   ├── dsh-guard.ps1      护盾
│   ├── check-r1.ps1       自检
│   ├── YamlCheck.js       cordis.patch.yml 真解析（js-yaml + !!js 标签）
│   ├── SessionCheck.js    会话日志多帧 zstd 解析
│   ├── LlmCost.js         usage 累加 → token / 花费 / 缓存命中
│   └── ...
├── assets/dsh-tools.ico
├── docs/
│   ├── 功能清单.md
│   └── 架构.md
├── build.ps1
└── dist/                  构建产物（不入库）
`

## 三个实现要点

**1. 内嵌脚本，运行期释放。**
exe 里带 21 个资源，执行时释放到 `_run\`（优先 `DSH_TOOLS_RUN` 环境变量 → exe 同级非公共目录 → `%LOCALAPPDATA%\dsh-tools\run`），退出后保留供排查。换机器只需拷 exe。

**2. 会话日志是多帧 zstd。**
宿主把长期会话写成 `session.v4.jsonl.zstd`，**每一帧一个独立 zstd 流拼接**。按单帧解只拿到开头几行。`SessionCheck.js` 按 magic `28 B5 2F FD` 切帧，逐帧 `zlib.zstdDecompressSync` 后再拼 JSONL —— 36 MB / 1.9 万帧的会话 1.7 秒解完。

**3. 配置文件真解析，不数行数。**
`cordis.patch.yml` 里有自定义标签 `!!js`，普通 YAML 解析器会直接抛。`YamlCheck.js` 注册 `tag:yaml.org,2002:js` scalar 类型到 `DEFAULT_SCHEMA`，再输出结构化判据（条数 / id 重复 / preset / prefix 长度 / jsTags）。解析不过 = 下次启动必炸，当场红。

## FAQ

**Q：`sys ports` 里显示 `System` / `Idle` 占着我想要的端口？**
那是 Windows 保留区间在起作用（Hyper-V / WSL / Docker 会整段预留）。`sys ports` 末尾会列出 `netsh int ipv4 show excludedportrange` 的所有段并跟你的监听端口求交。要放出来：`netsh int ipv4 set dynamic tcp start=<port> num=<n>` 后重启，或换端口。

**Q：一定要管理员吗？**
`sys` 组大部分不需要。SMART、部分服务/驱动信息、Defender 排除项需要管理员；提权项会明说「需要管理员」而不是静默返回空。

**Q：能只当系统工具箱用吗？**
`sys` 组不依赖宿主存在。宿主不在时 `sys` 仍可用，只是 `sys dsh` 会报「没找到宿主」。

## 许可

MIT，见 [LICENSE](LICENSE)。
