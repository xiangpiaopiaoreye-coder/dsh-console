# Changelog

格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号用 `MAJOR.MINOR`。

## [2.1.0] - 2026-12-05

### Added
- `sys llm [n|all]`：模型花费统计。从 `assistant/message` 的 `data.usage`（input / output / cacheRead）累加，按模型、按天出表，算缓存命中率，并可给参考金额。价格表内置一份参考价（标注来源、非官方账单），把 `Pricing.json` 放进释放目录即可覆盖
- `sys scriptsrc [目录]`：脚本溯源。对 22 个内嵌资源逐个释放、算 sha256，再与源目录（默认当前目录，兼容 `tools/` 子目录）的同名文件比对，红项 = exe 里跑的不是当前源
- `sys all` 顺序里加入 `sys llm`

### Fixed
- 内嵌 JS 资源被额外补了 3 字节 UTF-8 BOM，导致与源文件 sha256 不一致。改为只对 `.ps1` 补 BOM（PowerShell 5.1 需要），`.js` 交给 node 原样读取
## [2.0.0] - 2026-12-05

首个公开版本。相对内部早期构建（1.x）的变化：

### Added
- `sys` 系统诊断组 14 项，全部只读：`overview / info / ports / procs / net / startup / svc / evt / disk / path / sec / dsh / sess / all`
- `sys all` 生成 `_run\sysreport-<时间>.txt` 单文件报告（UTF-8 BOM）
- `sys sess`：会话日志多帧 zstd 真解析（切帧 → 逐帧解压 → 拼 JSONL），输出帧数、事件数、工具调用/结果比、压缩次数、重试次数、时长，带反模式判据
- `sys ports` 末尾追加 Windows 保留区间比对（`netsh int ipv4 show excludedportrange`），标出被静默预留的端口段
- `sys dsh` 真解析 `cordis.patch.yml`（注册 `!!js` 自定义标签），解析失败直接判红；附配置体检（非 ASCII 路径 / 目录可写 / 磁盘余量）
- `sys path` 追加 git 全局配置风险检查（`core.hooksPath` / 代理 / 用户身份）
- `selftest` 子命令：21 项只读检查逐条报 OK/FAIL
- 中文显示宽度对齐（CJK 记 2 列，超宽截断加省略号）
- 程序集元信息（FileVersion / Product / Description），`version` 自证字节、sha、资源清单

### Changed
- 编译脚本改为开源结构（`src/` + `scripts/` + `dist/`），构建失败不再继续校验旧产物（防假绿）
- 内嵌资源 19 → 21（新增 `YamlCheck.js`、`SessionCheck.js`）
- 释放目录三级回退：`DSH_TOOLS_RUN` → exe 同级非公共目录 → `%LOCALAPPDATA%\dsh-tools\run`，不再往桌面根写
- 用户目录兜底改为运行时推导，不写死任何用户名

### Fixed
- `check` 恒返回 1：子进程 `PSModulePath` 被 PowerShell 7 模块目录污染，导致 5.1 的 `Get-FileHash` 不可用。改为子脚本开头自愈模块路径
- csc 资源参数双层引号导致 `CS2021 文件名太长或无效`（原生参数不应自带引号）
- `sys evt` 的 `Get-WinEvent` 在多层引号嵌套下返回空 → 改为写临时 `.ps1` 用 `-File` 执行
- `sys path` 把 `foo.exe` 与 `foo.vbs` 误判成 PATH 冲突（key 改为含扩展名的文件名）
- `sys svc` 把 WMI 返回的相对路径 `system32\svchost.exe` 误判为第三方服务
- `sys sec` 的「执行策略」改为直接读注册表（嵌套 `-File` 下 `Get-ExecutionPolicy -List` 返回空）

## [1.x]

内部构建，未公开。功能集中在宿主关闭/启动/修复/备份与几条扩展线（护盾、攻击面隔离、热重载、插件清理）。
