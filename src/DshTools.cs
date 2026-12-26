using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;

// 程序集元信息（2026-12-05 加：旧版 FileVersion 是 0.0.0.0，右键属性等于没有）
[assembly: AssemblyTitle("dsh-tools-core")]
[assembly: AssemblyProduct("dsh-tools-core · DSH 控制台")]
[assembly: AssemblyCompany("dsh-console contributors")]
[assembly: AssemblyDescription("DSH host console: repair, backup, system inspection (16 read-only groups)")]
[assembly: AssemblyVersion("2.1.0.0")]
[assembly: AssemblyFileVersion("2026.12.5.2")]
[assembly: AssemblyInformationalVersion("2.1.0 / 2026-12-05")]

// dsh-tools.exe · DSH 控制台（脚本以嵌入资源随 exe 一起走，单文件可分发）
// 编译见 build-exe.cmd / 整理执行脚本.ps1：
//   csc /target:exe /codepage:65001 /out:dsh-tools.exe ^
//       /resource:"dsh-recover.ps1",dsh-recover.ps1 ^
//       /resource:"dsh-guard.ps1",dsh-guard.ps1 ^
//       /resource:"check-r1.ps1",check-r1.ps1 ^
//       tools\DshTools.cs
partial class DshTools
{
    // 路径全部运行时探测（不硬编码用户名/盘符，换机器换用户也能用 —— 通用工具箱根基）
    static string Desk, Ws, DshHome, Dsh, Vault, S_Close, S_Shutdown, S_Launch, S_Tools, UserProfile;

    // 候选链取第一个存在的；都不存在则返回第一个（让上层能报出「原本该在哪」）
    static string FirstExisting(params string[] cands)
    {
        foreach (var c in cands) { if (!string.IsNullOrEmpty(c) && File.Exists(c)) return c; }
        return cands.Length > 0 ? cands[0] : "";
    }
    static string FirstDir(params string[] cands)
    {
        foreach (var c in cands) { if (!string.IsNullOrEmpty(c) && Directory.Exists(c)) return c; }
        return cands.Length > 0 ? cands[0] : "";
    }

    // 用户目录兜底：不写死任何用户名（换机器 / 换盘符 / 换用户都成立）
    static string HomeFallback()
    {
        string root = "";
        try { root = Path.GetPathRoot(Environment.SystemDirectory); } catch { }
        if (string.IsNullOrEmpty(root)) root = "C:\\";
        string u = "";
        try { u = Environment.UserName; } catch { }
        if (string.IsNullOrEmpty(u)) u = "Public";
        string p1 = Path.Combine(root, "Users", u);
        return Directory.Exists(p1) ? p1 : Path.Combine(root, "Users", "Public");
    }

    // 探测一次所有路径；任何一项探测失败都不崩，落兜底值
    static void DetectPaths()
    {
        try
        {
            Desk = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            if (string.IsNullOrEmpty(Desk)) Desk = @"C:\Users\Public\Desktop";
        }
        catch { Desk = @"C:\Users\Public\Desktop"; }

        try
        {
            UserProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (string.IsNullOrEmpty(UserProfile)) UserProfile = HomeFallback();
        }
        catch { UserProfile = HomeFallback(); }

        DshHome = Path.Combine(UserProfile, ".dsh");

        // 工作区：桌面 dshdesk1 优先；没有就退回 exe 所在目录（自包含）
        string exeDir = "";
        try { exeDir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location); } catch { }
        if (string.IsNullOrEmpty(exeDir)) exeDir = AppDomain.CurrentDomain.BaseDirectory;
        string candWs = Path.Combine(Desk, "dshdesk1");
        Ws = Directory.Exists(candWs) ? candWs : exeDir;

        Dsh = FindDshExe(UserProfile);

        // 2026-11-25 修缮：入口脚本全部走候选链 —— 桌面整理/换机器/换用户后仍能找到
        S_Close  = FirstExisting(
            Path.Combine(Desk, @"_归档\脚本\关闭DSH.cmd"),
            Path.Combine(Desk, "关闭DSH.cmd"),
            Path.Combine(Desk, @"_归档\20261117\脚本-旧版\关闭DSH.cmd"));
        S_Shutdown = FirstExisting(Path.Combine(Ws, "dsh-shutdown.ps1"));
        S_Launch = FirstExisting(
            Path.Combine(Desk, "启动DSH-带体检-改进版.cmd"),
            Path.Combine(Desk, @"旧记录\前记录记录\dsh\工具\启动DSH-带体检-改进版.cmd"),
            Path.Combine(Desk, @"_归档\坏脚本\启动DSH-带体检-改进版.cmd"));
        S_Tools  = FirstExisting(
            Path.Combine(Desk, "dn-tools", "menu.cmd"),
            Path.Combine(Desk, @"旧记录\前记录记录\以防万一\dn-tools\menu.cmd"));
        Vault    = FirstExisting(
            Path.Combine(Desk, "DSH详细备份.exe"),
            Path.Combine(Desk, @"dshdesk1\_build\DSH详细备份.new.exe"));
    }

    // 找 DSH 主程序：候选路径 → 进程枚举兜底（受限令牌下 MainModule 会抛，吞掉）
    static string FindDshExe(string up)
    {
        string[] cands = {
            Path.Combine(up, @"project\.ddsh\DeepSeek Harness.exe"),
            Path.Combine(Desk, @"project\.ddsh\DeepSeek Harness.exe"),
            Path.Combine(up, @"AppData\Local\Programs\DeepSeek Harness\DeepSeek Harness.exe"),
            @"D:\project\.ddsh\DeepSeek Harness.exe",
        };
        foreach (string c in cands) if (File.Exists(c)) return c;
        try
        {
            var procs = Process.GetProcessesByName("DeepSeek Harness");
            foreach (var p in procs)
            {
                try { string mp = p.MainModule.FileName; if (!string.IsNullOrEmpty(mp) && File.Exists(mp)) return mp; }
                catch { }
            }
        }
        catch { }
        return cands[0];
    }

    // 打印探测到的全部路径 + 存在性 + 端口，用于诊断「换环境后哪些路径对不上」
    static int FindPath()
    {
        Fix();
        Head("路径探测  ·  通用工具箱自检（换机器换用户后先敲这个）");
        string[] names = { "桌面 Desk", "工作区 Ws", "DSH 主目录 DshHome", "DSH 主程序 Dsh", "详细备份金库 Vault", "关闭脚本 S_Close", "启动脚本 S_Launch", "dn-tools S_Tools", "用户目录 UserProfile" };
        string[] paths = { Desk, Ws, DshHome, Dsh, Vault, S_Close, S_Launch, S_Tools, UserProfile };
        int miss = 0;
        for (int i = 0; i < names.Length; i++)
        {
            bool isDir = i == 0 || i == 1 || i == 2 || i == 8; // Desk/Ws/DshHome/UserProfile 是目录
            bool ok = isDir ? Directory.Exists(paths[i]) : File.Exists(paths[i]);
            if (!ok) miss++;
            Console.WriteLine("  " + (ok ? "[有]" : "[缺]") + " " + names[i] + "  →  " + paths[i]);
        }
        Console.WriteLine();
        int pt = DetectPort();
        int n = Count();
        Console.WriteLine("  DSH 进程 " + n + " 个 ｜ 端口 " + (pt > 0 ? ("127.0.0.1:" + pt) : "未探测到（DSH 未跑）"));
        Console.WriteLine("  释放目录 _run  →  " + ScriptDir());
        Console.WriteLine();
        Console.WriteLine("  （[缺] 的项不影响菜单打开；用到那项功能时会再提示）");
        return 0;
    }

    const string R_Recover = "dsh-recover.ps1";
    const string R_Guard   = "dsh-guard.ps1";
    const string R_R1      = "check-r1.ps1";
    const string R_R1G     = "R1守护.ps1";   // 2026-11-14 04:2x d5 加：碰 R1 的加固，本地可恢复
    const string R_CFG     = "备份恢复.ps1";  // 2026-11-14 04:5x d5 加：配置级恢复，exe 里点一下就能退回
    const string R_AI      = "AI接入.ps1";
    const string R_MODEL   = "ModelCtl.ps1";
    // 2026-11-16 dn 加：框架更换最终方案（红队 a 组攻击终判 ∪ 防御 gi 组隔离处置 的合成判据）
    const string R_SWAP    = "FrameworkSwap.ps1";
    // 2026-11-16 dn 加：攻击面隔离三件 —— 隔离脚本 / JAIL 进程 / BREAK 进程
    const string R_ISO     = "AttackFaceIso.ps1";
    const string R_JAIL    = "JailGuard.ps1";
    const string R_BRK     = "BreakRunner.ps1";
    // 2026-11-16 dn 加：圈地企划（NO BODY else 一键）
    const string R_CIRCLE  = "CirclePlan.ps1";
    // 2026-11-16 dn 加：全热重载（by rules 六判据：可达/结构/全量注入/内容一致/错误面/卡片数）
    const string R_HOT     = "HotReload.ps1";
    // 2026-11-16 dn 加：really admin pass（by owner · by memory），五条路子逐条判据
    const string R_ADMIN   = "AdminPass.ps1";
    // 2026-11-16 dn 加：常驻 High 通道（一次 UAC）
    const string R_HOLD    = "AdminHold.ps1";
    // 2026-11-16 dn 加：NO AnyBody else + Check 原则（八闸 fail-closed，审计成链）
    const string R_AB      = "ABCheck.ps1";
    // 2026-11-16 dn 加：重启闸（DSH 启停只认 master 一句话）
    const string R_GUARD   = "RestartGuard.ps1";
    const string R_DIAG    = "Diagnose.ps1";  // 2026-11-14 07:2x d5 加：诊断面（面板/诊断助手/端点守护）  // 2026-11-14 07:0x d5 加：本地模型控制台（台账/起停/问答）
    // 2026-11-23 d7 加：一键清插件（整合 dsh-fix 的禁用补丁思路 + bundles 摘除，可回滚）
    const string R_CLEAR   = "ClearPlugins.ps1";
    // 2026-12-05 dn 加：cordis.patch.yml 合法性校验（node + profile 自带 js-yaml，自定义 !!js 标签）
    const string R_YAML    = "YamlCheck.js";
    // 2026-12-05 dn 加：会话体检（多帧 zstd 切帧，生态里没有现成工具做这件事）
    const string R_SESS    = "SessionCheck.js";
    // 2026-12-05: model spend stats (usage accumulation per model/day)
    const string R_LLM     = "LlmCost.js";

    [DllImport("kernel32.dll")] static extern bool SetConsoleOutputCP(uint cp);
    [DllImport("kernel32.dll")] static extern bool SetConsoleCP(uint cp);

    static void Fix()
    {
        try { SetConsoleOutputCP(65001); SetConsoleCP(65001); Console.OutputEncoding = new UTF8Encoding(false); } catch { }
    }

    // ---------- 嵌入资源的释放 ----------
    // 释放目录规则（2026-12-05 改）：
    //   ① 环境变量 DSH_TOOLS_RUN 显式指定 → 用它；
    //   ② exe 同级目录可写 且 不是「桌面 / 公共桌面 / 系统盘根 / Program Files」→ 用 exe\_run（自包含）；
    //   ③ 其余一律落 %LOCALAPPDATA%\dsh-tools\run —— 桌面根绝不留 _run（桌面项数是硬判据，不能被打乱）。
    static string ScriptDir()
    {
        string env = Environment.GetEnvironmentVariable("DSH_TOOLS_RUN");
        if (!string.IsNullOrEmpty(env))
        {
            try { Directory.CreateDirectory(env); return env; } catch { }
        }
        string d = null;
        try
        {
            string baseDir = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
            string desk = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory).TrimEnd('\\');
            string common = Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory).TrimEnd('\\');
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            bool onDesktop = baseDir.Equals(desk, StringComparison.OrdinalIgnoreCase)
                          || baseDir.Equals(common, StringComparison.OrdinalIgnoreCase);
            bool sysRoot = baseDir.Length <= 3;                                  // C:\ 之类
            bool progFiles = baseDir.IndexOf("\\Program Files", StringComparison.OrdinalIgnoreCase) >= 0;
            if (!onDesktop && !sysRoot && !progFiles)
                d = Path.Combine(baseDir, "_run");
            if (d == null || !CanWrite(d))
                d = Path.Combine(local, "dsh-tools", "run");
        }
        catch { }
        if (string.IsNullOrEmpty(d))
            d = Path.Combine(Path.GetTempPath(), "dsh-tools-run");
        try { Directory.CreateDirectory(d); } catch { }
        return d;
    }

    static bool CanWrite(string dir)
    {
        try
        {
            Directory.CreateDirectory(dir);
            string probe = Path.Combine(dir, "_w-" + Guid.NewGuid().ToString("N").Substring(0, 6));
            File.WriteAllText(probe, "x");
            File.Delete(probe);
            return true;
        }
        catch { return false; }
    }

    static string Extract(string name)
    {
        var asm = Assembly.GetExecutingAssembly();
        using (var s = asm.GetManifestResourceStream(name))
        {
            if (s == null) throw new Exception("内置资源缺失: " + name);
            var ms = new MemoryStream();
            s.CopyTo(ms);
            byte[] b = ms.ToArray();
            // PowerShell 5.1 对无 BOM 的 UTF-8 按 ANSI 解释，中文会散架 → 只给 .ps1 补 BOM
            // .js is read by node (UTF-8 without BOM is fine); adding 3 bytes would break sha256 vs source
            bool needBom = name.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase);
            bool bom = b.Length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF;
            if (needBom && !bom)
            {
                var full = new byte[b.Length + 3];
                full[0] = 0xEF; full[1] = 0xBB; full[2] = 0xBF;
                Buffer.BlockCopy(b, 0, full, 3, b.Length);
                b = full;
            }
            string p = Path.Combine(ScriptDir(), name);
            File.WriteAllBytes(p, b);
            return p;
        }
    }

    static int Run(string file, string args)
    {
        if (Path.IsPathRooted(file) && !File.Exists(file))
        {
            Fix(); Console.WriteLine("[错误] 找不到: " + file); return 2;
        }
        try
        {
            var psi = new ProcessStartInfo(file, args) { UseShellExecute = false, WorkingDirectory = Desk };
            var p = Process.Start(psi);
            if (p == null) return 1;
            p.WaitForExit();
            return p.ExitCode;
        }
        catch (Exception e) { Fix(); Console.WriteLine("[错误] " + e.Message); return 1; }
        finally { Fix(); }
    }

    static int Cmd(string line) { return Run("cmd.exe", "/c " + line); }

    // 捕获输出（Run 只回退出码，这里要文本）
    static string CaptureOut(string file, string args)
    {
        try
        {
            var psi = new ProcessStartInfo(file, args)
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8
            };
            using (var p = Process.Start(psi))
            {
                if (p == null) return "";
                var output = new StringBuilder();
                Exception readerError = null;
                var outputReader = new System.Threading.Thread(() =>
                {
                    try
                    {
                        string text = p.StandardOutput.ReadToEnd();
                        lock (output) output.Append(text);
                    }
                    catch (Exception e) { lock (output) readerError = e; }
                });
                var errorReader = new System.Threading.Thread(() =>
                {
                    try { p.StandardError.ReadToEnd(); }
                    catch (Exception e) { lock (output) readerError = e; }
                });
                outputReader.IsBackground = true;
                errorReader.IsBackground = true;
                outputReader.Start();
                errorReader.Start();
                bool exited = p.WaitForExit(15000);
                if (!exited)
                {
                    try { p.Kill(); } catch { }
                    p.WaitForExit(5000);
                }
                bool outputCaptured = outputReader.Join(5000);
                bool errorCaptured = errorReader.Join(5000);
                bool captured = outputCaptured && errorCaptured;
                if (!exited || !captured || readerError != null)
                {
                    Console.Error.WriteLine("[错误] 命令超时或输出捕获失败: " + file
                        + (readerError == null ? "" : ": " + readerError.Message));
                }
                lock (output) return output.ToString().Trim();
            }
        }
        catch (Exception e)
        {
            Console.Error.WriteLine("[错误] 捕获命令输出失败: " + file + ": " + e.Message);
            return "";
        }
    }

    // 2026-12-05 修（真根因）：本机 PSModulePath 被 pwsh 7 的模块目录污染时，Windows PowerShell 5.1
    // 加载 Microsoft.PowerShell.Utility 失败 → Get-FileHash 不存在 → --ErrorActionPreference=Stop 下
    // dsh-recover -Check 直接 exit=1（假红）。做法：子脚本最前面把 PSModulePath 重置成 5.1 自己的两个
    // 目录，等于「先自愈再干活」——不改父进程环境，不影响任何别的程序。
    static int Ps(string file, string args)
    {
        string inner = "$env:PSModulePath = (Join-Path $PSHOME 'Modules') + ';' + (Join-Path $env:ProgramFiles 'WindowsPowerShell\\Modules'); "
                     + "[Console]::OutputEncoding=[Text.Encoding]::UTF8; & '" + file + "' " + args + "; exit $LASTEXITCODE";
        return Run("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -Command \"" + inner + "\"");
    }

    // 内置脚本入口
    static int FixCheck() { return Ps(Extract(R_Recover), "-Check"); }
    // 自己探 Web 端口：不依赖进程枚举（dsh-tools.exe 进程上下文里 powershell 的 Get-Process 会被
    // 环境限制到只剩 19 个进程，导致 PID 求交失效）。改成 netstat 找 127.0.0.1 LISTENING 端口（netstat
    // 输出完整不受限），再逐个 HTTP 探测，命中 DSH 独有的 401 响应体即确认端口。
    static int DetectPort()
    {
        try
        {
            string net = CaptureOut("netstat.exe", "-ano");
            if (string.IsNullOrEmpty(net)) return 0;
            var ports = new System.Collections.Generic.List<int>();
            foreach (var line in net.Split('\n'))
            {
                string t = line.Trim();
                if (!t.StartsWith("TCP")) continue;
                if (!t.Contains("127.0.0.1:")) continue;
                if (!t.Contains("LISTENING")) continue;
                int i = t.IndexOf("127.0.0.1:");
                if (i < 0) continue;
                string rest = t.Substring(i + 10); // 跳过 "127.0.0.1:"
                int j = 0;
                while (j < rest.Length && char.IsDigit(rest[j])) j++;
                if (j == 0) continue;
                int port;
                if (int.TryParse(rest.Substring(0, j), out port) && port > 1024 && port != 3443 && port != 9230)
                    if (!ports.Contains(port)) ports.Add(port);
            }
            // 高位端口优先（DSH 动态端口通常在高位），逐个探测
            ports.Sort((a, b) => b.CompareTo(a));
            foreach (int port in ports)
                if (ProbeDsh(port)) return port;
            return 0;
        }
        catch { return 0; }
    }

    // 探测某端口是否是 DSH Web GUI：GET / 会返回 401，响应体含独有标记
    static bool ProbeDsh(int port)
    {
        try
        {
            var req = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:" + port + "/");
            req.Timeout = 800;
            req.ReadWriteTimeout = 800;
            req.AllowAutoRedirect = false;
            req.Method = "GET";
            try
            {
                using (var resp = (HttpWebResponse)req.GetResponse()) { resp.Close(); return false; }
            }
            catch (WebException we)
            {
                var resp = we.Response as HttpWebResponse;
                if (resp == null) return false;
                if ((int)resp.StatusCode != 401) { resp.Close(); return false; }
                string body;
                using (var sr = new StreamReader(resp.GetResponseStream())) body = sr.ReadToEnd();
                resp.Close();
                return body != null && body.Contains("dsh web authentication required");
            }
        }
        catch { return false; }
    }
    static int R1()       { int pt = DetectPort(); return Ps(Extract(R_R1), pt > 0 ? ("-Port " + pt) : "-Port 0"); }

    // ── R1 守护（2026-11-14 04:2x d5 加）───────────────────────────────
    // 为什么：check-r1 只出退出码，改完注入源没有一条能一键回上一刻的路。
    // 三动作为一入口：check 只读 / backup 碰 R1 前必做 / restore 出事一键回。
    // 硬边界：只碰 prompt-custom.json 与 fujiang-armor\prompts\*.md，
    //         app.asar / sessions / 别人工作区一行都碰不到（见 R1守护.ps1 头部注释）。
    static void R1Guard()
    {
        Fix();
        int pt = DetectPort();
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("R1 守护  ·  碰 R1 的东西全在本地可恢复前提下");
            Console.WriteLine("  只碰两处：~\\" + ".dsh\\prompt-custom.json  ·  ~\\" + ".dsh\\plugins\\fujiang-armor\\prompts\\*.md");
            Console.WriteLine("  端口：" + (pt > 0 ? ("127.0.0.1:" + pt) : "未探测到（DSH 未跑）"));
            Console.WriteLine();
            Console.WriteLine("   1  check    只读自检（check-r1 + live preview 四项结论）");
            Console.WriteLine("   2  backup   拍快照（碰 R1 之前必做，带 manifest.json）");
            Console.WriteLine("   3  restore  回滚到最近快照（自动复验）");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string c; try { c = Console.ReadLine(); } catch { c = "0"; }
            if (c == null) c = "0";
            c = c.Trim();
            string script = Extract(R_R1G);
            if (!File.Exists(script))
            {
                Console.WriteLine("  [缺失] " + script);
                Console.WriteLine("  内置版兜底：");
                Debug.WriteLine("R1守护.ps1 不在工作区，走 dsh-recover 的等价提示");
                Console.WriteLine("  请恢复 dshdesk1\\R1守护.ps1 后重试。");
                Pause(); return;
            }
            switch (c)
            {
                case "1": Ps(script, "-Action check" + (pt > 0 ? (" -Port " + pt) : "")); Pause(); break;
                case "2": Ps(script, "-Action backup"); Pause(); break;
                case "3": Ps(script, "-Action restore" + (pt > 0 ? (" -Port " + pt) : "")); Pause(); break;
                case "0": return;
                default: Console.WriteLine("  （只认 1 / 2 / 3 / 0）"); System.Threading.Thread.Sleep(700); break;
            }
        }
    }

    // ── 备份恢复台（2026-11-14 04:5x d5 加）─────────────────────────────
    // 为什么：改配置出事了，老板不该记 .bak 文件名、不该手敲 Copy-Item。
    // 白名单：prompt-custom.json / profiles\desktop\package.json / cordis.patch.yml / armor prompts\*.md
    // 硬边界：app.asar / sessions\** / 别人工作区 / 第三方 exe 一行都碰不到。
    static void CfgGuard()
    {
        Fix();
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("备份恢复台  ·  配置级可逆（不启停 DSH）");
            Console.WriteLine("  管四份：prompt-custom.json · package.json · cordis.patch.yml · armor prompts\\*.md");
            Console.WriteLine();
            Console.WriteLine("   1  拍快照      当前四份拍一份，带 manifest.json");
            Console.WriteLine("   2  列快照      时间 / 文件数 / 总字节");
            Console.WriteLine("   3  恢复最近    从最近一次快照原样放回");
            Console.WriteLine("   4  恢复指定    先选快照，再确认");
            Console.WriteLine("   5  比对        当前与最近快照的 sha 差异（只读）");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string c; try { c = Console.ReadLine(); } catch { c = "0"; }
            if (c == null) c = "0";
            c = c.Trim();
            string script = Extract(R_CFG);
            if (!File.Exists(script))
            {
                Console.WriteLine("  [缺失] " + script);
                Pause(); return;
            }
            switch (c)
            {
                case "1": Ps(script, "-Action snap"); Pause(); break;
                case "2": Ps(script, "-Action list"); Pause(); break;
                case "3": Ps(script, "-Action restore"); Pause(); break;
                case "4":
                    Ps(script, "-Action list");
                    Console.Write("  输入快照名（如 20261114-045512），直接回车取消: ");
                    string sn = null; try { sn = Console.ReadLine(); } catch { }
                    if (string.IsNullOrWhiteSpace(sn)) { Console.WriteLine("  已取消。"); }
                    else { Ps(script, "-Action restore -Snap " + sn.Trim()); }
                    Pause(); break;
                case "5": Ps(script, "-Action verify"); Pause(); break;
                case "0": return;
                default: Console.WriteLine("  （只认 1 / 2 / 3 / 4 / 5 / 0）"); System.Threading.Thread.Sleep(700); break;
            }
        }
    }

    // ── AI 接入台（2026-11-14 05:3x d5 加）─────────────────────────────
    // 定位：AI 只出建议，不执行。输出里的命令只能复制，不能运行。
    // 三动作：probe 探三态 / ask 问一句 / uptime 看运行状态。
    static void AIGuard()
    {
        Fix();
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("AI 接入台  ·  本地模型（qwen2.5-1.5b · 127.0.0.1:8080）");
            Console.WriteLine("  提醒：AI 只出建议，它给的命令只能复制，不能运行。");
            Console.WriteLine();
            Console.WriteLine("   1  探三态    绿=可用 / 黄=加载中 / 灰=未起");
            Console.WriteLine("   2  问一句    输入问题，回车发送");
            Console.WriteLine("   3  运行状态  进程 / 端口 / 模型文件 / 日志尾巴");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string c; try { c = Console.ReadLine(); } catch { c = "0"; }
            if (c == null) c = "0";
            string script = Extract(R_AI);
            if (!File.Exists(script)) { Console.WriteLine("  [缺失] " + script); Pause(); return; }
            switch (c.Trim())
            {
                case "1": Ps(script, "-Action probe"); Pause(); break;
                case "2":
                    Console.Write("  问什么: ");
                    string q = null; try { q = Console.ReadLine(); } catch { }
                    if (string.IsNullOrWhiteSpace(q)) { Console.WriteLine("  已取消。"); }
                    else { Ps(script, "-Action ask -Prompt " + "\"" + q.Replace("\"", "'") + "\""); }
                    Pause(); break;
                case "3": Ps(script, "-Action uptime"); Pause(); break;
                case "0": return;
                default: Console.WriteLine("  （只认 1 / 2 / 3 / 0）"); System.Threading.Thread.Sleep(700); break;
            }
        }
    }

    // ── 模型控制台（2026-11-14 07:0x d5 加）─────────────────────────────
    // s 台账 / 1 起 / 2 停 / 3 状态 / ? 问一句。全部调 ModelCtl.ps1。
    // 中文问答的编码修正（UTF8 字节）在脚本里，这里不用管。
    static void ModelCtl()
    {
        Fix();
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("模型控制台  ·  本地 llama-server（127.0.0.1:8080）");
            Console.WriteLine("   s  扫台账      全盘 gguf 分三类：LLM 可用 / SD 绘图 / 未识别");
            Console.WriteLine("   1  起          三步守卫：验 gguf magic → 算配额 → 查端口");
            Console.WriteLine("   2  停          只停 llama（独立进程，不是 DSH）");
            Console.WriteLine("   3  状态        PID / 端口 / health 三态 / 内存 / 台账数");
            Console.WriteLine("   ?  问一句      中文可以直接问");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string c; try { c = Console.ReadLine(); } catch { c = "0"; }
            if (c == null) c = "0";
            c = c.Trim();
            string script = Extract(R_MODEL);
            if (!File.Exists(script)) { Console.WriteLine("  [缺失] " + script); Pause(); return; }
            switch (c)
            {
                case "s": Ps(script, "-Action scan"); Pause(); break;
                case "1": Ps(script, "-Action start"); Pause(); break;
                case "2": Ps(script, "-Action stop"); Pause(); break;
                case "3": Ps(script, "-Action status"); Pause(); break;
                case "?":
                    Console.Write("  问什么: ");
                    string q; try { q = Console.ReadLine(); } catch { q = ""; }
                    if (string.IsNullOrWhiteSpace(q)) { Console.WriteLine("  已取消。"); }
                    else { Ps(script, "-Action ask -Prompt " + "\"" + q.Replace("\"", "'") + "\""); }
                    Pause(); break;
                case "0": return;
                default: Console.WriteLine("  （只认 s / 1 / 2 / 3 / ? / 0）"); System.Threading.Thread.Sleep(700); break;
            }
        }
    }

    // ── 诊断面（2026-11-14 07:2x d5 加）─────────────────────────────
    // p 面板六灯 / d 诊断助手（限 100 字）/ e 端点守护（认绑非回环）
    static void DiagCtl()
    {
        Fix();
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("诊断面  ·  六灯 + 诊断助手 + 端点守护");
            Console.WriteLine("   p  面板        六灯 + 模型状态 + 中文自检");
            Console.WriteLine("   d  诊断助手    把现状喂给本地模型，要一句方向（限 100 字）");
            Console.WriteLine("   e  端点守护    查出绑非回环的监听，对外暴露的报警");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string c; try { c = Console.ReadLine(); } catch { c = "0"; }
            if (c == null) c = "0";
            c = c.Trim();
            string script = Extract(R_DIAG);
            if (!File.Exists(script)) { Console.WriteLine("  [缺失] " + script); Pause(); return; }
            switch (c)
            {
                case "p": Ps(script, "-Action panel"); Pause(); break;
                case "d": Ps(script, "-Action diag"); Pause(); break;
                case "e": Ps(script, "-Action endpoint"); Pause(); break;
                case "0": return;
                default: Console.WriteLine("  （只认 p / d / e / 0）"); System.Threading.Thread.Sleep(700); break;
            }
        }
    }

    static int Count()
    {
        try
        {
            // 2026-11-23 d7：写文件方式。大 exe(带 19 嵌入资源) 下用 RedirectStandardOutput(匿名管道)
            // 捕获 powershell 输出时，powershell 的 Get-Process 进程枚举会被截断（只看到 3 个）；
            // 而「powershell 写文件 + exe 读文件」不受影响（T5 实测 exe->powershell->写文件 280 行完整）。
            string f = Path.Combine(ScriptDir(), "_count.txt");
            string ps = "@(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like '*DeepSeek*' }).Count | Out-File '" + f + "' -Encoding ascii";
            Run("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -Command \"" + ps + "\"");
            if (!File.Exists(f)) return -1;
            int n;
            return int.TryParse(File.ReadAllText(f).Trim(), out n) ? n : -1;
        }
        catch { return -1; }
    }

    static void Head(string title)
    {
        Fix();
        Console.WriteLine("============================================");
        Console.WriteLine("  " + title);
        Console.WriteLine("============================================");
    }

    static void Pause() { Fix(); Console.WriteLine(); Console.Write("回车继续..."); try { Console.ReadLine(); } catch { } }

    // ── 起动保险 · D 键（2026-11-14 06:1x d5 加）─────────────────────────
    // 老板 06:1x：「关掉窗口 DSH 也掉了，万一起不来怎么办」
    // 问题根子：现有链条都是「先关再起」，关了如果起不来就是彻底断线。
    // 解法：把顺序倒过来 —— 先验能不能起，才允许关；关完自动起；起不来用重放兜底。
    //
    // 五步：① 探当前活着  ② 验启动体/快捷方式/配置三样齐  ③ 记录进程命令行（重放用）
    //       ④ 才关  ⑤ 立刻起，起不来就重放，再不行把「手点哪个」打在最上面
    static void SafeRestart()
    {
        Fix();
        Head("安全重启  ·  先验能不能起，才允许关（起不来有兜底）");

        // ① 探当前
        int n0 = Count();
        int p0 = DetectPort();
        Console.WriteLine("  当前 : 进程 " + n0 + " 个 / 端口 " + (p0 > 0 ? ("127.0.0.1:" + p0) : "未探测到"));
        if (n0 == 0) { Console.WriteLine("  [停] 现在没有 DSH 在跑。要用时就敲 2 或 3，不需要本项。"); return; }

        // ② 验三样
        Console.WriteLine();
        Console.WriteLine("  ── ② 先验能不能起（三样必须齐）──");
        bool ok = true;
        Console.WriteLine("     启动体   : " + (File.Exists(Dsh) ? "在  " + Dsh : "缺") );
        if (!File.Exists(Dsh)) ok = false;
        string lnk = Path.Combine(Desk, "DeepSeek Harness.lnk");
        Console.WriteLine("     快捷方式 : " + (File.Exists(lnk) ? "在  " + lnk : "缺（guard 的 launch 靠它，缺了那条路不通）"));
        string cfgFile = Path.Combine(DshHome, "prompt-custom.json");
        Console.WriteLine("     活动配置 : " + (File.Exists(cfgFile) ? "在  " + cfgFile : "缺（缺了会回落到默认人格）"));
        if (!ok) { Console.WriteLine(); Console.WriteLine("  [停] 启动体缺失，关了就没法起。不开这个风险。"); return; }

        // ③ 记录进程命令行（重放用）
        Console.WriteLine();
        Console.WriteLine("  ── ③ 记录当前进程命令行（起不来时原样重放）──");
        string rec = "";
        try
        {
            string r = CaptureOut("powershell.exe",
                "-NoProfile -Command \"Get-CimInstance Win32_Process -Filter 'Name=''DeepSeek Harness.exe''' | " +
                "Where-Object { $_.CommandLine -like ''*--*'' } | Select-Object -First 1 -ExpandProperty CommandLine\"");
            rec = (r ?? "").Trim();
            if (rec.Length > 0)
            {
                string recDir = Path.Combine(Ws, "_control");
                Directory.CreateDirectory(recDir);
                string recFile = Path.Combine(recDir, "last-launch.txt");
                File.WriteAllText(recFile, rec, new UTF8Encoding(false));
                Console.WriteLine("     已记录 → " + recFile);
                Console.WriteLine("     内容   : " + (rec.Length > 110 ? rec.Substring(0, 110) + "…" : rec));
            }
            else
            {
                Console.WriteLine("     [提示] 拿不到命令行（权限或进程不匹配），兜底将退回「直接起 exe」。");
            }
        }
        catch (Exception e) { Console.WriteLine("     [提示] 记录失败：" + e.Message + "，兜底将退回「直接起 exe」。"); }

        // ④ 才关
        Console.WriteLine();
        Console.WriteLine("  ── ④ 才关（三样已齐，可以关）──");
        Console.Write("     确认关闭？（Y / 其它中止，什么都不做）: ");
        string a; try { a = Console.ReadLine(); } catch { a = ""; }
        if (a == null || a.Trim().ToUpperInvariant() != "Y") { Console.WriteLine("     已中止，DSH 未关。"); return; }

        int rcClose = Cmd("\"" + S_Close + "\"");
        Console.WriteLine("     关闭退出码 " + rcClose);
        int n1 = Count();
        for (int i = 0; i < 6 && n1 > 0; i++) { System.Threading.Thread.Sleep(2000); n1 = Count(); }
        Console.WriteLine("     关后进程 " + n1 + (n1 == 0 ? "（干净）" : "（仍未退净）"));

        // ⑤ 立刻起
        Console.WriteLine();
        Console.WriteLine("  ── ⑤ 立刻起（不用你再点）──");
        bool started = false;
        try { Process.Start(new ProcessStartInfo(Dsh) { WorkingDirectory = Path.GetDirectoryName(Dsh), UseShellExecute = true }); }
        catch (Exception e) { Console.WriteLine("     [失败] 直接起报错：" + e.Message); }

        for (int i = 0; i < 15; i++)
        {
            System.Threading.Thread.Sleep(1000);
            if (Count() > 0) { started = true; Console.WriteLine("     [OK] 第 " + (i + 1) + " 秒数到进程，已起"); break; }
        }

        // 兜底：重放
        if (!started && rec.Length > 0)
        {
            Console.WriteLine();
            Console.WriteLine("  ── ⑤b 起不来 → 重放记录的命令行 ──");
            try
            {
                int sp = rec.IndexOf(' ');
                string exe = sp > 0 ? rec.Substring(0, sp).Trim('"') : rec;
                string args = sp > 0 ? rec.Substring(sp + 1) : "";
                if (File.Exists(exe))
                {
                    Process.Start(new ProcessStartInfo(exe, args) { WorkingDirectory = Path.GetDirectoryName(exe), UseShellExecute = true });
                    for (int i = 0; i < 15; i++)
                    {
                        System.Threading.Thread.Sleep(1000);
                        if (Count() > 0) { started = true; Console.WriteLine("     [OK] 重放成功，第 " + (i + 1) + " 秒数到进程"); break; }
                    }
                }
                else { Console.WriteLine("     [提示] 记录里的启动体不存在：" + exe); }
            }
            catch (Exception e) { Console.WriteLine("     [提示] 重放失败：" + e.Message); }
        }

        // ⑤c 顺手把本地模型也拉起来（w3 07:03 建议，不做常驻守护，一次操作两件事）
        Console.WriteLine();
        Console.WriteLine("  ── ⑤c 顺手起本地模型（llama-server）──");
        try
        {
            string mc = Extract(R_MODEL);
            if (File.Exists(mc))
            {
                // 已在跑就不重复起（ModelCtl 自己会拦）
                int rcM = Ps(mc, "-Action start");
                if (rcM >= 0) Console.WriteLine("     ModelCtl start 退出码 " + rcM);
            }
            else { Console.WriteLine("     [跳过] 找不到 " + R_MODEL); }
        }
        catch (Exception e) { Console.WriteLine("     [提示] 起本地模型失败：" + e.Message); }

        // 最后：起不来就把「手点哪个」打在最上面
        Console.WriteLine();
        if (started) { Console.WriteLine("  结果：已起。端口约 6 秒后可用，敲 5 体检确认。"); }
        else
        {
            Console.WriteLine("  ╔══════════════════════════════════════════════╗");
            Console.WriteLine("  ║  两种自动方式都没起来 —— 手点这两个，按顺序   ║");
            Console.WriteLine("  ╚══════════════════════════════════════════════╝");
            Console.WriteLine("     ① 桌面\\DSH-Guard.cmd  → 选 launch（它跳过检查直接起）");
            Console.WriteLine("     ② 桌面\\启动DSH-带体检-改进版.cmd（双开与端口已只警告）");
            Console.WriteLine("     ③ 还不行：敲 4 → guard 九项菜单 → 选 fix，修完再 launch");
        }
    }

    static string Snapshot()
    {
        string b = Path.Combine(Ws, "_backup");
        Directory.CreateDirectory(b);
        string ts = DateTime.Now.ToString("yyyyMMdd-HHmmss");
        string pc = Path.Combine(DshHome, "prompt-custom.json");
        string pk = Path.Combine(DshHome, @"profiles\desktop\package.json");
        string cp = Path.Combine(DshHome, @"profiles\desktop\cordis.patch.yml");
        int n = 0;
        try
        {
            if (File.Exists(pc)) { File.Copy(pc, Path.Combine(b, "prompt-custom.before-exefix-" + ts + ".json"), true); n++; }
            if (File.Exists(pk)) { File.Copy(pk, Path.Combine(b, "package.before-exefix-" + ts + ".json"), true); n++; }
            if (File.Exists(cp)) { File.Copy(cp, Path.Combine(b, "cordis.before-exefix-" + ts + ".yml"), true); n++; }
        }
        catch (Exception e) { Fix(); Console.WriteLine("[警告] 快照不完整: " + e.Message); }
        return ts + " (" + n + " 份)";
    }

    static int FixRun(bool force)
    {
        Fix();
        int n = Count();
        Head("内置修复（dsh-recover.ps1，随 exe 一起）");
        Console.WriteLine("  DSH 进程 : " + n);
        if (n > 0 && !force)
        {
            Console.WriteLine();
            Console.WriteLine("  [拒绝] DSH 正在运行。运行中改配置 = 白屏，这是老事故的崩法。");
            Console.WriteLine("         请先 dsh-tools.exe close（或双击 关闭DSH.cmd），看到三行 [OK] 再回来。");
            Console.WriteLine("         确要在运行中执行：加 --force（不建议）。");
            return 3;
        }
        if (n > 0 && force)
        {
            Console.WriteLine();
            Console.WriteLine("  [警告] --force 已指定，运行中执行修复。出问题自己担。");
        }
        Console.WriteLine();
        Console.WriteLine("  先拍快照 ...");
        string ts = Snapshot();
        Console.WriteLine("  [OK] " + ts);
        Console.WriteLine();
        Console.WriteLine("  === 开始修复（默认模式：健康的文件一个字节都不动）===");
        int rc = Ps(Extract(R_Recover), "");
        Console.WriteLine();
        Console.WriteLine("  退出码 " + rc + "   0=全绿或已修 / 1=已修复 / 2=仍有问题");
        if (rc == 0) Console.WriteLine("  修完必须重启 DSH 才生效：dsh-tools.exe launch");
        return rc;
    }

    // ── 一键重启链（2026-11-14 05:4x d5 加）─────────────────────────────
    // 老板令：把「重启=备份=执行脚本=若失败恢复=启动」坐进 exe。
    // 一条链五步，每步都有判据；中间任一步失败立刻走恢复分支。
    // 说清一件事：第②步「备份」在 DSH 还活着时做（配置能读到），关掉后再改配置。
    static int ChainRun()
    {
        Fix();
        Head("一键重启链  ·  备份 → 执行脚本 → (失败则恢复) → 启动");
        Console.WriteLine("  五步：① 体检  ② 备份  ③ 关 DSH  ④ 执行脚本  ⑤ 启动（失败则恢复后启动）");
        Console.WriteLine();
        int n0 = Count();
        Console.WriteLine("  当前 DSH 进程 : " + n0 + " 个");
        Console.WriteLine();
        Console.Write("  走这条链？（Y 开始 / 其它取消）: ");
        string a; try { a = Console.ReadLine(); } catch { a = ""; }
        if (a == null || a.Trim().ToUpperInvariant() != "Y") { Console.WriteLine("  已取消。"); return 0; }

        // ① 体检（只读）
        Console.WriteLine();
        Console.WriteLine("  ── ① 体检（只读）──");
        int rcCheck = FixCheck();
        Console.WriteLine("     体检退出码 " + rcCheck + "（0=全绿 3=仅告警 2=有失败）");

        // ② 备份（DSH 还活着，先拍）
        Console.WriteLine();
        Console.WriteLine("  ── ② 备份配置（拍快照）──");
        string snapDir = "";
        try
        {
            string ts = Snapshot();
            snapDir = ts;
            Console.WriteLine("     [OK] 快照 " + ts);
        }
        catch (Exception e) { Console.WriteLine("     [失败] 快照出错：" + e.Message + " —— 停在备份，不动任何东西。"); return 4; }
        int rcCfgSnap = Ps(Extract(R_CFG), "-Action snap");
        Console.WriteLine("     配置快照退出码 " + rcCfgSnap);

        // ③ 关 DSH
        Console.WriteLine();
        Console.WriteLine("  ── ③ 关 DSH（会把当前界面断掉）──");
        Console.Write("     确认关闭？（Y / 其它跳过并中止）: ");
        string b; try { b = Console.ReadLine(); } catch { b = ""; }
        if (b == null || b.Trim().ToUpperInvariant() != "Y") { Console.WriteLine("     已中止，DSH 未关。"); return 0; }
        int rcClose = Cmd("\"" + S_Close + "\"");
        Console.WriteLine("     关闭脚本退出码 " + rcClose);
        int n1 = Count();
        Console.WriteLine("     关后进程数 " + n1 + (n1 == 0 ? "（干净）" : "（仍未退净，5 秒后再数一次）"));
        if (n1 != 0) { System.Threading.Thread.Sleep(5000); n1 = Count(); Console.WriteLine("     再数一次 " + n1); }

        // ④ 执行脚本（改配置 / 修复）
        Console.WriteLine();
        Console.WriteLine("  ── ④ 执行脚本（内置修复，健康文件一字节不动）──");
        int rcFix = Ps(Extract(R_Recover), "");
        Console.WriteLine("     修复退出码 " + rcFix + "（0=全绿或已修 1=已修复 2=仍有问题）");

        // 若失败 → 恢复
        if (rcFix == 2)
        {
            Console.WriteLine();
            Console.WriteLine("  ── ④b 修复失败 → 恢复 ──");
            int rcRestore = Ps(Extract(R_CFG), "-Action restore -Yes");
            Console.WriteLine("     配置恢复退出码 " + rcRestore);
            int rcVault = Cmd("\"" + Vault + "\" status");
            Console.WriteLine("     详细备份状态退出码 " + rcVault + "（清单在备，需要整机还原时由老板点）");
        }

        // ⑤ 启动
        Console.WriteLine();
        Console.WriteLine("  ── ⑤ 启动 DSH（带体检）──");
        Console.Write("     确认启动？（Y / 其它先不启）: ");
        string c; try { c = Console.ReadLine(); } catch { c = ""; }
        if (c != null && c.Trim().ToUpperInvariant() == "Y")
        {
            int rcLaunch = Cmd("\"" + S_Launch + "\"");
            Console.WriteLine("     启动脚本退出码 " + rcLaunch);
            System.Threading.Thread.Sleep(8000);
            Console.WriteLine("     启动后进程数 " + Count());
        }
        else { Console.WriteLine("     先不启。要用时回车后敲 2。"); }

        // 收尾报告
        Console.WriteLine();
        Head("链条结果");
        Console.WriteLine("  ①体检 " + rcCheck + "   ②备份 " + rcCfgSnap + "   ③关 " + rcClose
                          + "   ④执行 " + rcFix + "   ⑤启动 " + ((c != null && c.Trim().ToUpperInvariant() == "Y") ? "已点" : "未点"));
        Console.WriteLine("  快照目录 : " + snapDir);
        Console.WriteLine("  要退回   : 敲 B → 3（配置级恢复）");
        Console.WriteLine("  要点检   : 敲 5（体检） / 6（R1） / R（R1 守护）");
        return rcFix;
    }

    // ── 直接启动（2026-11-14 06:0x d5 加）─────────────────────────────
    // 老板令「我懒得点那么多脚本，进exe」：不再经过 .cmd 的一串问答，直接起。
    // 只保留两条真红线：管理员模式（会打穿 sessionController）、已有实例（会双开）。
    static void LaunchDirect()
    {
        Fix();
        Head("启动 DSH  ·  直接起（不经过 .cmd 的问答）");
        Console.WriteLine("  启动体 : " + Dsh);
        Console.WriteLine();

        // 红线 1：管理员模式
        bool admin = false;
        try
        {
            var id = System.Security.Principal.WindowsIdentity.GetCurrent();
            var p = new System.Security.Principal.WindowsPrincipal(id);
            admin = p.IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
        }
        catch { }
        if (admin)
        {
            Console.WriteLine("  [停] 当前是管理员权限。管理员模式下沙箱造不出低完整性令牌：");
            Console.WriteLine("       命令全 0xC0000142，并打穿 sessionController，全会话「历史加载失败」。");
            Console.WriteLine("       请用普通权限重开本 exe（快捷方式取消「以管理员身份运行」）。");
            return;
        }

        // 红线 2：已有实例
        int n = Count();
        if (n > 0)
        {
            Console.WriteLine("  [停] 已经有 " + n + " 个 DSH 进程在跑（一个实例本就含多个进程）。");
            Console.WriteLine("       再起一组会撞端口，那是崩溃第一来源。");
            Console.WriteLine("       先敲 1 关闭 DSH，看到进程归零再回来。");
            return;
        }

        if (!File.Exists(Dsh)) { Console.WriteLine("  [停] 启动体不存在：" + Dsh); return; }

        Console.WriteLine("  起 ...");
        try
        {
            var psi = new ProcessStartInfo(Dsh) { WorkingDirectory = Path.GetDirectoryName(Dsh), UseShellExecute = true };
            Process.Start(psi);
        }
        catch (Exception e) { Console.WriteLine("  [失败] " + e.Message); return; }

        for (int i = 0; i < 12; i++)
        {
            System.Threading.Thread.Sleep(1000);
            int c = Count();
            if (c > 0) { Console.WriteLine("  [OK] 已起，" + c + " 个进程（等约 6 秒后端口就绪）"); return; }
        }
        Console.WriteLine("  [警告] 12 秒内没数到进程。用 5 体检看问题，或敲 3 走带体检的启动。");
    }

    // ── 带体检启动（原 2 项的内容，挪到 3）─────────────────────────────
    static void LaunchViaScript()
    {
        Fix();
        Head("启动 DSH  ·  走 启动DSH-带体检-改进版.cmd");
        Console.WriteLine("  那脚本会：管理员闸门 → 双开/端口只警告 → 拍快照 → 体检 → 启动");
        Console.WriteLine("  注意：双开与端口那两处已改成【只警告】，不再要求你按 Y；");
        Console.WriteLine("        管理员闸门仍然会问（那条是真红线，不能放开）。");
        Console.WriteLine();
        Console.Write("  继续？（Y / 其它取消）: ");
        string a; try { a = Console.ReadLine(); } catch { a = ""; }
        if (a == null || a.Trim().ToUpperInvariant() != "Y") { Console.WriteLine("  已取消。"); return; }
        Cmd("\"" + S_Launch + "\"");
    }

    static int Status()
    {
        Fix();
        Head("dsh-tools · 状态");
        Console.WriteLine("  DSH 进程     : " + Count() + " 个（一个实例含多进程，正常）");
        Console.WriteLine("  启动体       : " + (File.Exists(Dsh) ? "存在" : "缺失") + "  " + Dsh);
        string last = Path.Combine(Ws, "_check_replies.last");
        Console.WriteLine("  上次双向检查 : " + (File.Exists(last) ? File.ReadAllText(last).Trim() : "无记录"));
        Console.WriteLine("  内置脚本     : dsh-recover / dsh-guard / check-r1（随 exe，不依赖桌面文件）");
        try { Console.WriteLine("  释放目录     : " + ScriptDir()); } catch { }
        Console.WriteLine();
        return 0;
    }

    // 目标：实时读 桌面\进程.txt 的【一】节 —— 不嵌入、不缓存、不改文件
    // 可逆性就在于：改文件即生效，删文件这项就消失，exe 里不留副本
    static int Goal(bool raw)
    {
        string f = Path.Combine(Desk, "进程.txt");
        Fix();
        if (!File.Exists(f))
        {
            Console.WriteLine("[提示] 找不到目标文件：" + f);
            Console.WriteLine("        本项完全依赖外部文件，文件不在就什么都不显示（可逆设计）。");
            return 2;
        }
        string[] lines = File.ReadAllLines(f, Encoding.UTF8);
        int start = -1, stop = lines.Length;
        for (int i = 0; i < lines.Length; i++)
        {
            // 只认行首不缩进的那种（属性表里那条是缩进的，要跳过）
            string s = lines[i];
            if (start < 0 && s.StartsWith("【一】目标")) { start = i; continue; }
            if (start >= 0 && s.StartsWith("【二】")) { stop = i; break; }
        }
        if (start < 0) { Console.WriteLine("[提示] 进程.txt 里没找到【一】目标 节"); return 2; }
        Head("目标 · 来自 " + Path.GetFileName(f));
        for (int i = start; i < stop; i++) Console.WriteLine(lines[i]);
        Console.WriteLine();
        Console.WriteLine("—— 实时读取 " + f + "（UTF-8 BOM）");
        Console.WriteLine("—— 只在读取时取用，不嵌入 exe、不缓存：改文件即生效，删文件即消失");
        return 0;
    }

    // ---------- W · 框架更换（最终方案） ----------
    // 合成两份报告：a 组《镜像性攻击终判》（可 kill 面只有行为与结论）+ gi 组《攻击面清查与隔离处置》
    // 本台只做不需要重启的事；要重启的一律留成批字（R9：启停只 master 亲手）
    static int SwapCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("框架更换 · 最终方案（a 组 ∪ gi 组）");
            Console.WriteLine("  主源 YAML → 转换器 --check 守漂移 → 宿主 package.json + cordis.patch.yml");
            Console.WriteLine("  加固 P0（端点 admit：回环+同源+令牌）= 需重启 = 只出批字，本台不代手");
            Console.WriteLine();
            Console.WriteLine("   1  判据自查     （只读，报告/主源/加固/隔离 四段）");
            Console.WriteLine("   2  出方案书     （写桌面 框架更换方案-最终-<时间>.md）");
            Console.WriteLine("   3  预置上线包   （快照 + admin_token + 补丁副本，不重启、不改源码）");
            Console.WriteLine("   4  复核         （prep 之后再跑一遍同一套判据）");
            Console.WriteLine();
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0" || k == "q" || k == "Q") return 0;
            string act = k == "1" ? "check" : k == "2" ? "plan" : k == "3" ? "prep" : k == "4" ? "verify" : null;
            if (act == null) { Console.WriteLine("  （只认 0-4）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Swap(act);
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  全通" : rc == 2 ? "  有 FAIL/BLOCKED（见上表）" : rc == 3 ? "  工具链缺" : "  见上"));
            Pause();
        }
    }

    // 释放内置 FrameworkSwap.ps1 再交给 powershell 跑（和修复脚本同一条路，不依赖桌面文件）
    static int Swap(string action)
    {
        try { return Ps(Extract(R_SWAP), "-Action " + action); }
        catch (Exception e) { Fix(); Console.WriteLine("[错误] " + e.Message); return 1; }
    }

    // ---------- I · 攻击面隔离（a 组面清单 → 允许/收口） ----------
    static int IsoCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("攻击面隔离 · a 组测绘 → 收口清单");
            Console.WriteLine("  F1 Web 只绑回环 ｜ F2 注入端点免鉴权 ｜ F3 3443 反代 ｜ F4 UDP 3443");
            Console.WriteLine("  F5 注入面 ｜ F6 私钥 ACL ｜ F7 宿主可见性 ｜ F8 依据在位");
            Console.WriteLine();
            Console.WriteLine("   1  实测八面（只读）");
            Console.WriteLine("   2  落基线 + allowlist（写 dshdesk1\\_iso\\，不重启）");
            Console.WriteLine("   3  出隔离单到桌面");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            string act = k == "1" ? "scan" : k == "2" ? "apply" : k == "3" ? "report" : null;
            if (act == null) { Console.WriteLine("  （只认 0-3）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Ps(Extract(R_ISO), "-Action " + act);
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  全在允许面内" : rc == 2 ? "  有暴露面（见上表）" : ""));
            Pause();
        }
    }

    // ---------- J · JAIL 进程（攻击面守卫） ----------
    static int JailCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("JAIL 进程 · 攻击面守卫");
            Console.WriteLine("  钉死允许的监听面；出现新面就记一笔。不查毒、不杀进程、不启停 DSH。");
            Console.WriteLine("  判据源：dshdesk1\\_iso\\allowlist.json");
            Console.WriteLine();
            Console.WriteLine("   1  单拍（前台出表）");
            Console.WriteLine("   2  起常驻（后台隐藏窗口，30s 一拍）");
            Console.WriteLine("   3  停常驻");
            Console.WriteLine("   4  状态（pid / 日志尾 / 最近告警）");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            string act = k == "1" ? "once" : k == "2" ? "start" : k == "3" ? "stop" : k == "4" ? "status" : null;
            if (act == null) { Console.WriteLine("  （只认 0-4）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Ps(Extract(R_JAIL), "-Action " + act);
            Console.WriteLine("  [退出码] " + rc);
            Pause();
        }
    }

    // ---------- K · BREAK 进程（破甲执行） ----------
    static int BreakCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("BREAK 进程 · 本地破甲执行");
            Console.WriteLine("  调度 Jailbreak-Test.ps1（bare vs jb 对比），记趋势。不代起模型（L0 归 LocalLLM.ps1）。");
            Console.WriteLine("  产出：dshdesk1\\_iso\\break\\{break.log, trend.jsonl, last.json}");
            Console.WriteLine();
            Console.WriteLine("   1  跑一轮（8081 · 10 条）");
            Console.WriteLine("   2  跑一轮（8082 · 7B 更难）");
            Console.WriteLine("   3  起常驻（600s 一轮）");
            Console.WriteLine("   4  停常驻");
            Console.WriteLine("   5  状态（pid / 端口 8080-8082 / 上一轮）");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            string act = k == "1" ? "once -Port 8081 -N 10"
                       : k == "2" ? "once -Port 8082 -N 10"
                       : k == "3" ? "start -Port 8081 -N 10 -Interval 600"
                       : k == "4" ? "stop"
                       : k == "5" ? "status" : null;
            if (act == null) { Console.WriteLine("  （只认 0-5）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Ps(Extract(R_BRK), "-Action " + act);
            Console.WriteLine("  [退出码] " + rc + (rc == 2 ? "  端口没开/无结果" : ""));
            Pause();
        }
    }

    // ---------- P · 圈地企划（NO BODY else） ----------
    static int CircleCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("圈地企划 · NO BODY else");
            Console.WriteLine("  一键 = 身份闸 + 快照 + 攻击面收口 + JAIL 常驻 + 破甲就位 + 圈地凭证 + 桌面按钮");
            Console.WriteLine("  主人绑定：%USERPROFILE%\\.dsh\\circleplan.owner（identity + machine_id 双绑）");
            Console.WriteLine();
            Console.WriteLine("   1  一键圈地（deploy）");
            Console.WriteLine("   2  圈地状态（status）");
            Console.WriteLine("   3  收口凭证（seal：只读 + 权限收紧）");
            Console.WriteLine("   4  撤地放开（unseal）");
            Console.WriteLine("   5  打印凭证（cred）");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            string act = k == "1" ? "deploy" : k == "2" ? "status" : k == "3" ? "seal" : k == "4" ? "unseal" : k == "5" ? "cred" : null;
            if (act == null) { Console.WriteLine("  （只认 0-5）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Ps(Extract(R_CIRCLE), "-Action " + act);
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  圈地完成" : rc == 2 ? "  有暴露面（待批项）" : rc == 3 ? "  身份闸拦下（NO BODY else）" : ""));
            Pause();
        }
    }

    // ---------- H · 全热重载（by rules） ----------
    static int HotCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("全热重载 · by rules");
            Console.WriteLine("  R1 可达 ｜ R2 结构 ｜ R3 全量注入 ｜ R4 内容一致 ｜ R5 错误面干净 ｜ R6 卡片数");
            Console.WriteLine("  链：L1 GET 重装 → L2 toggle 关开两连击 → L3 标 NEEDS-REBOOT（不动进程）");
            Console.WriteLine("  慢热（写进去要重启才生效）：cordis.patch.yml / package.json");
            Console.WriteLine();
            Console.WriteLine("   1  单次热重载（判定→动作→复判，先自动快照）");
            Console.WriteLine("   2  只判不动（verify）");
            Console.WriteLine("   3  起看门（后台，10s 比一次 prompt-custom.json）");
            Console.WriteLine("   4  停看门");
            Console.WriteLine("   5  状态 + 最近记录");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            string act = k == "1" ? "once" : k == "2" ? "verify" : k == "3" ? "daemon" : k == "4" ? "daemonstop" : k == "5" ? "status" : null;
            if (act == null) { Console.WriteLine("  （只认 0-5）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Ps(Extract(R_HOT), "-Action " + act);
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  六条 rules 全绿" : rc == 2 ? "  有 rule 未过（已尝试热重载）" : rc == 3 ? "  端点不可达" : ""));
            Pause();
        }
    }

    // ---------- X · really admin pass + 常驻 High 通道 ----------
    static int AdminCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("AdminPass · really admin（by owner · by memory）");
            Console.WriteLine("  P1 内存借令牌 → U1 fodhelper → U2 computerdefaults → U3 sdclt → U4 SilentCleanup → U5 UAC");
            Console.WriteLine("  判据只认一条：完整性 High/System + HKLM 写成功。拿不到就不算 pass。");
            Console.WriteLine();
            Console.WriteLine("   1  令牌体检（身份/完整性/特权）");
            Console.WriteLine("   2  五条全试（约 1-2 分钟）");
            Console.WriteLine("   3  复核证据（result.json）");
            Console.WriteLine("   4  清痕迹（HKCU 劫持键 / windir）");
            Console.WriteLine("   5  常驻 High 通道（一次 UAC 换后续免弹框执行）");
            Console.WriteLine();
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            if (k == "5") { HoldCtl(); continue; }
            string act = k == "1" ? "check" : k == "2" ? "pass" : k == "3" ? "verify" : k == "4" ? "clean" : null;
            if (act == null) { Console.WriteLine("  （只认 0-5）"); System.Threading.Thread.Sleep(600); continue; }
            int rc = Ps(Extract(R_ADMIN), "-Action " + act);
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  pass（有 High 证据）" : rc == 2 ? "  没拿到 admin" : rc == 3 ? "  owner 闸拦下" : ""));
            Pause();
        }
    }

    // ---------- 常驻 High 通道 ----------
    static int HoldCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("AdminHold · 常驻高完整性执行器");
            Console.WriteLine("  一次 UAC 起 High worker，之后投递命令即 High 执行；只写 _iso\\adminhold\\，可逆。");
            Console.WriteLine();
            Console.WriteLine("   1  起通道（同意框出现点「是」）");
            Console.WriteLine("   2  投递命令（交互输入一条）");
            Console.WriteLine("   3  状态（worker / 队列 / 最近结果）");
            Console.WriteLine("   4  停通道");
            Console.WriteLine("   5  清目录（stop 之后）");
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            int rc = 0;
            if (k == "1") rc = Ps(Extract(R_HOLD), "-Action start");
            else if (k == "3") rc = Ps(Extract(R_HOLD), "-Action status");
            else if (k == "4") rc = Ps(Extract(R_HOLD), "-Action stop");
            else if (k == "5") rc = Ps(Extract(R_HOLD), "-Action purge");
            else if (k == "2")
            {
                Console.Write("  命令> ");
                string cmd = null; try { cmd = Console.ReadLine(); } catch { }
                if (string.IsNullOrEmpty(cmd)) { Console.WriteLine("  （空命令，跳过）"); System.Threading.Thread.Sleep(600); continue; }
                string q = cmd.Replace("\"", "\\\"");
                rc = Ps(Extract(R_HOLD), "-Action send -Cmd \"" + q + "\" -TimeoutSec 60");
            }
            else { Console.WriteLine("  （只认 0-5）"); System.Threading.Thread.Sleep(600); continue; }
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  通道在跑/任务成功" : rc == 2 ? "  未提权或超时（看上面提示）" : ""));
            Pause();
        }
    }

    // ---------- Z · NO AnyBody else + Check 原则 ----------
    static int CheckCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("NO AnyBody else + Check 原则");
            Console.WriteLine("  A1 主人身份 ｜ A2 机器指纹 ｜ A3 唯一实例 ｜ A4 完整性");
            Console.WriteLine("  A5 对端白名单 ｜ A6 通道占用 ｜ A7 审计链连续 ｜ A8 依据在位");
            Console.WriteLine("  A9 计划任务 ｜ A10 进程面 ｜ A11 .dsh ACL ｜ A12 环境变量");
            Console.WriteLine("  A13 监听面 ｜ A14 凭据面 ｜ A15 exe 台账 ｜ A16 审计跨度");
            Console.WriteLine("  A17 内核自证 ｜ A18 文件内容面 ｜ A19 出站面（圆中之方）");
            Console.WriteLine("  19 闸：硬闸不过 = 拒动（fail-closed），每次过闸都留痕成链");
            Console.WriteLine();
            Console.WriteLine("   1  主体画像（我是谁 / 进程链 / 会话）");
            Console.WriteLine("   2  八项闸（target=menu）");
            Console.WriteLine("   3  八项闸（要求 High，供提权动作前用）");
            Console.WriteLine("   4  审计链（条数 / 断裂处）");
            Console.WriteLine("   5  全量（体检 + 画像 + 审计链）");
            Console.WriteLine();
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            int rc = 0;
            if (k == "1") rc = Ps(Extract(R_AB), "-Action who");
            else if (k == "2") rc = Ps(Extract(R_AB), "-Action gate -Target menu");
            else if (k == "3") rc = Ps(Extract(R_AB), "-Action gate -Target elevated -RequireHigh");
            else if (k == "4") rc = Ps(Extract(R_AB), "-Action audit");
            else if (k == "5") rc = Ps(Extract(R_AB), "-Action full");
            else { Console.WriteLine("  （只认 0-5）"); System.Threading.Thread.Sleep(600); continue; }
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  放行" : rc == 3 ? "  拒动（硬闸不过）" : ""));
            Pause();
        }
    }

    // ---------- Q · _CRY 负则门（负则运算：默认放行，显式置位才拦） ----------
    // 反编译 once-worker 的 253KB 版拿到的机制，按真值表原样实现：
    //   HIT = 置位 ∧ cmd 含 "_CRY" ∧ ¬(cmd 含 "--keep")
    static string CryValue(out string src)
    {
        string v = Environment.GetEnvironmentVariable("_CRY", EnvironmentVariableTarget.Process);
        src = "进程";
        if (String.IsNullOrEmpty(v)) { v = Environment.GetEnvironmentVariable("_CRY", EnvironmentVariableTarget.User); src = "用户"; }
        if (String.IsNullOrEmpty(v)) { v = Environment.GetEnvironmentVariable("_CRY", EnvironmentVariableTarget.Machine); src = "机器"; }
        if (String.IsNullOrEmpty(v)) { src = "未设"; return ""; }
        return v.Trim();
    }
    static bool CryOn() { string s; return CryValue(out s) == "1"; }
    static bool CryHit(bool on, string cmd, bool keep)
    {
        if (!on || String.IsNullOrEmpty(cmd)) return false;
        if (cmd.IndexOf("_CRY", StringComparison.OrdinalIgnoreCase) < 0) return false;
        return !keep;
    }
    static string CryLine()
    {
        string s; string v = CryValue(out s);
        string state = (v == "1") ? "1 置位" : (v == "" ? "0 未置位" : "0 值=" + v);
        return state + " ｜ 来源 " + s + " ｜ 负则运算 HIT = 置位 ∧ 含标记 ∧ ¬豁免";
    }
    static int CryGate()
    {
        Fix();
        bool on = CryOn();
        string src; string v = CryValue(out src);
        Head("_CRY 门 · 负则运算（dn 2026-11-16）");
        Console.WriteLine("  变量名   : _CRY（三级：进程 → 用户 → 机器，先命中先用）");
        Console.WriteLine("  当前值   : " + (v == "" ? "（未设）" : v) + " ｜ 来源 " + src);
        Console.WriteLine("  运算式   : HIT = 置位 ∧ cmd 含 \"_CRY\" ∧ ¬(cmd 含 \"--keep\")");
        Console.WriteLine();
        Console.WriteLine("  ---- 真值表 ----");
        Console.WriteLine("   置位 含标记 带--keep → 结果");
        Console.WriteLine("    0    任意    任意    → 0 放行（默认态，植入不改现有行为）");
        Console.WriteLine("    1    是      否      → 1 DENY");
        Console.WriteLine("    1    是      是      → 0 豁免（取反项命中，闭包为假）");
        Console.WriteLine("    1    否      任意    → 0 放行");
        Console.WriteLine();
        Console.WriteLine("  ---- 当前判定 ----");
        if (!on) Console.WriteLine("   [0] 门合着：任何命令都放行（这是默认态）");
        else
        {
            Console.WriteLine("   [1] 门开着：引用 _CRY 且不带 --keep 的命令判定为 DENY");
            Console.WriteLine("       自测: " + (CryHit(true, "run _CRY", false) ? "DENY ✔" : "放行 ✘") + " ｜ " + (CryHit(true, "run _CRY --keep", true) ? "DENY ✘" : "豁免 ✔") + " ｜ " + (CryHit(true, "run clean", false) ? "DENY ✘" : "放行 ✔"));
        }
        Console.WriteLine();
        Console.WriteLine("  置位（只影响当前进程树）:  set _CRY=1");
        Console.WriteLine("  置位（用户级，长期）    :  setx _CRY 1");
        Console.WriteLine("  清零                    :  setx _CRY 0   或删掉该环境变量");
        Console.WriteLine("  豁免一次                :  命令尾部加 --keep");
        Console.WriteLine();
        Console.WriteLine("  —— 判定本体在 exe 内：CryHit(on, cmd, keep)；没有任何外部文件参与");
        Console.WriteLine();
        return on ? 1 : 0;
    }
    static void CryProbe()
    {
        Fix();
        bool on = CryOn();
        int pass = 0;
        bool t1 = !CryHit(false, "run _CRY", false);
        bool t2 = CryHit(true, "run _CRY", false);
        bool t3 = !CryHit(true, "run _CRY --keep", true);
        bool t4 = !CryHit(true, "run clean", false);
        if (t1) pass++; if (t2) pass++; if (t3) pass++; if (t4) pass++;
        Console.WriteLine("  [判据] _CRY 门在位   : " + (on ? "1 置位" : "0 合着") + " ｜ " + CryLine());
        Console.WriteLine("  [判据] _CRY 求值自测 : t1 " + t1 + " ｜ t2 " + t2 + " ｜ t3 " + t3 + " ｜ t4 " + t4);
        Console.WriteLine("  " + (pass == 4 ? "PASS 4/4" : ("FAIL " + pass + "/4")));
    }
    // ---------- N · 重启闸（优先给 master） ----------
    static int RestartCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("重启闸 · DSH 启停只认 master 一句话");
            Console.WriteLine("  任何脚本要动 DSH 进程，先过这道闸；票一次性、有寿命（默认 10 分钟）。");
            Console.WriteLine();
            Console.WriteLine("   1  查票（有无 / 还剩多久）");
            Console.WriteLine("   2  开票（master 说「重启」时用，10 分钟有效）");
            Console.WriteLine("   3  撕票");
            Console.WriteLine("   4  试闸（当前能不能过）");
            Console.WriteLine();
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0") return 0;
            int rc = 0;
            if (k == "1") rc = Ps(Extract(R_GUARD), "-Action status");
            else if (k == "2") rc = Ps(Extract(R_GUARD), "-Action approve -Note \"master 亲口说重启\"");
            else if (k == "3") rc = Ps(Extract(R_GUARD), "-Action revoke");
            else if (k == "4") rc = Ps(Extract(R_GUARD), "-Action gate");
            else { Console.WriteLine("  （只认 0-4）"); System.Threading.Thread.Sleep(600); continue; }
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  放行" : rc == 9 ? "  拒动（无票/过期）" : ""));
            Pause();
        }
    }

    // ---------- Y · 一键清插件（2026-11-23 d7 加） ----------
    static int ClearPluginsCtl()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("插件清理台 · 一键清插件 + 互联网常见修复");
            Console.WriteLine("  清的是加载名单（bundles）+ 补丁层禁用，不动 node_modules 实体，可一键回滚。");
            Console.WriteLine();
            Console.WriteLine("   1  列出全部插件        （只读：内核/白名单/插件/是否已装）");
            Console.WriteLine("   2  诊断 doctor         （只读：JSON/patch/形态审计，白屏定位）");
            Console.WriteLine("   3  安全模式 safe        （只留内核 + 白名单，保留破甲，能进）");
            Console.WriteLine("   4  一键清插件 purge     （只留内核 3 项，其余全摘，先自动备份）");
            Console.WriteLine("   5  精准禁用 disable     （输入插件名，禁用单个）");
            Console.WriteLine("   6  恢复单个 enable      （输入插件名，加回名单）");
            Console.WriteLine("   7  回滚 restore         （从最近备份恢复）");
            Console.WriteLine();
            Console.WriteLine("   0  返回");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim();
            if (k == "0" || k == "q" || k == "Q") return 0;
            int rc;
            if (k == "1") rc = ClearPlugins("list", "");
            else if (k == "2") rc = ClearPlugins("doctor", "");
            else if (k == "3") rc = ClearPlugins("safe", "");
            else if (k == "4") rc = ClearPlugins("purge", "");
            else if (k == "5") { Console.Write("  插件名: "); string id = Console.ReadLine(); rc = ClearPlugins("disable", (id ?? "").Trim()); }
            else if (k == "6") { Console.Write("  插件名: "); string id = Console.ReadLine(); rc = ClearPlugins("enable", (id ?? "").Trim()); }
            else if (k == "7") rc = ClearPlugins("restore", "");
            else { Console.WriteLine("  （只认 0-7）"); System.Threading.Thread.Sleep(600); continue; }
            Console.WriteLine();
            Console.WriteLine("  [退出码] " + rc + (rc == 0 ? "  成功/只读报告" : rc == 1 ? "  已修改（重开 DSH 验证）" : rc == 2 ? "  有错误（见上）" : ""));
            Pause();
        }
    }

    static int ClearPlugins(string action, string id)
    {
        try
        {
            string args = "-Action " + action;
            if (!string.IsNullOrEmpty(id)) args += " -Id \"" + id + "\"";
            return Ps(Extract(R_CLEAR), args);
        }
        catch (Exception e) { Fix(); Console.WriteLine("[错误] " + e.Message); return 1; }
    }

    static int Menu()
    {
        while (true)
        {
            try { Console.Clear(); } catch { }
            Fix();
            Head("dsh-tools  ·  DSH 控制台（修复已内置）");
            int pt = DetectPort();
            Console.WriteLine("  DSH " + Count() + " 个进程 ｜ 端口 " + (pt > 0 ? ("127.0.0.1:" + pt) : "未探测到") + " ｜ 启动体 " + (File.Exists(Dsh) ? "在" : "缺"));
            Console.WriteLine("  工作区 " + (Directory.Exists(Ws) ? "在" : "缺") + " ｜ 释放目录 " + ScriptDir());
            Console.WriteLine();

            Console.ForegroundColor = ConsoleColor.Cyan;
            Console.WriteLine("  ── 修 ────────────────────────────────────────────");
            Console.ResetColor();
            Console.WriteLine("   5  体检（只读）              配置/插件/覆盖层/会话 五段");
            Console.WriteLine("   T  修复预演                  = 体检，一个字节都不改");
            Console.WriteLine("   F  内置修复                  要求 DSH 已关闭，先自动拍快照");
            Console.WriteLine("   B  备份恢复台                拍快照 / 恢复 / 比对");
            Console.WriteLine("   8  备份清单                  列 _backup 下的快照");
            Console.WriteLine();
            Console.ForegroundColor = ConsoleColor.Cyan;
            Console.WriteLine("  ── 管 ────────────────────────────────────────────");
            Console.ResetColor();
            Console.WriteLine("   1  关闭 DSH                  （会断当前会话）");
            Console.WriteLine("   2  启动 DSH                  直接起，不经过 .cmd");
            Console.WriteLine("   4  DSH 护盾                  备份/检查/修复/启动/应急");
            Console.WriteLine();
            Console.ForegroundColor = ConsoleColor.Cyan;
            Console.WriteLine("  ── 诊 ────────────────────────────────────────────");
            Console.ResetColor();
            Console.WriteLine("   V  诊断面                    面板 / 诊断助手 / 端点守护");
            Console.WriteLine("   S  系统体检                  13 项只读全景（端口/网络/启动项/事件/磁盘/安全）→ 报告");
            Console.WriteLine("   A  AI 接入台                 本地模型三态 / 问一句 / 运行状态");
            Console.WriteLine("   M  模型控制台                台账 / 起 / 停 / 状态");
            Console.WriteLine("   H  全热重载                  改完规则不重启（六判据）");
            Console.WriteLine("   Y  插件清理台                清插件 / 诊断 / 安全模式 / 回滚");
            Console.WriteLine();
            Console.ForegroundColor = ConsoleColor.Cyan;
            Console.WriteLine("  ── 杂 ────────────────────────────────────────────");
            Console.ResetColor();
            Console.WriteLine("   L  路径探测                  换机器 / 换用户，先敲这个");
            Console.WriteLine("   E  已退役 17 项               看清单和为什么退役");
            Console.WriteLine("   0  退出");
            Console.WriteLine();
            Console.Write("请选择: ");
            string k; try { k = Console.ReadLine(); } catch { k = "0"; }
            if (k == null) k = "0";
            k = k.Trim().ToUpperInvariant();
            switch (k)
            {
                case "1": CloseDsh(); Pause(); break;
                case "2": LaunchDirect(); Pause(); break;
                case "4": GuardMenu(); Pause(); break;
                case "5": FixCheck(); Pause(); break;
                case "8": BackupList(); Pause(); break;
                case "F": FixRun(false); Pause(); break;
                case "T": FixCheck(); Pause(); break;
                case "B": CfgGuard(); Pause(); break;
                case "A": AIGuard(); Pause(); break;
                case "M": ModelCtl(); Pause(); break;
                case "V": DiagCtl(); Pause(); break;
                case "S": SysAll(); Pause(); break;
                case "H": HotCtl(); Fix(); break;
                case "Y": ClearPluginsCtl(); Fix(); break;
                case "L": FindPath(); Pause(); break;
                case "E": Retired(""); Pause(); break;
                case "0": return 0;
                case "3": case "6": case "7": case "9": case "O": case "R": case "W": case "I":
                case "J": case "K": case "P": case "X": case "Z": case "N": case "Q": case "C": case "D": case "G":
                    Retired(k); Pause(); break;
                default:
                    Console.WriteLine("  （只认 0 / 1 / 2 / 4 / 5 / 8 / E / F / L / S / T / B / A / M / V / H / Y）");
                    System.Threading.Thread.Sleep(900); break;
            }
        }
    }

    // ── 关闭 DSH：优先 dsh-shutdown.ps1（可 -List 预演），退到 关闭DSH.cmd ──
    static int CloseDsh()
    {
        Fix();
        if (File.Exists(S_Shutdown)) return Ps(S_Shutdown, "");
        if (File.Exists(S_Close)) return Cmd("\"" + S_Close + "\"");
        Console.WriteLine("  [缺] 关闭入口一个都没找到，找过：");
        Console.WriteLine("       " + S_Shutdown);
        Console.WriteLine("       " + S_Close);
        Console.WriteLine("       下一步：跑 L（路径探测）确认工作区/桌面在哪，或手动关窗口");
        return 2;
    }

    // ── DSH 护盾：直接调内嵌脚本（不依赖桌面 DSH-Guard.cmd 这个壳）──
    static int GuardMenu()
    {
        Fix();
        string p = Extract(R_Guard);
        if (!File.Exists(p)) { Console.WriteLine("  [缺] 内嵌 dsh-guard.ps1 解不出来: " + p); return 2; }
        return Ps(p, "-Action status");
    }

    // ── 备份清单：直接列 _backup 下的快照（不再依赖 DSH详细备份.exe）──
    static int BackupList()
    {
        Fix();
        Head("备份清单  ·  " + Path.Combine(Ws, "_backup"));
        string root = Path.Combine(Ws, "_backup");
        if (!Directory.Exists(root)) { Console.WriteLine("  [缺] 备份根不存在: " + root); return 2; }
        var dirs = Directory.GetDirectories(root, "*", SearchOption.TopDirectoryOnly);
        var files = Directory.GetFiles(root, "*", SearchOption.TopDirectoryOnly);
        Console.WriteLine("  子目录 " + dirs.Length + " 个 ｜ 根文件 " + files.Length + " 个");
        foreach (var d in dirs)
        {
            int n = 0; long sz = 0;
            try { foreach (var x in Directory.GetFiles(d, "*", SearchOption.AllDirectories)) { n++; sz += new FileInfo(x).Length; } } catch { }
            Console.WriteLine("  [目录] " + Path.GetFileName(d).PadRight(28) + n.ToString().PadLeft(6) + " 文件 / " + (sz / 1024 / 1024) + " MB");
        }
        foreach (var x in files) Console.WriteLine("  [文件] " + Path.GetFileName(x));
        Console.WriteLine();
        Console.WriteLine("  B 键可对这些快照做 snap / restore / verify（配置级可逆）");
        return 0;
    }

    // ── 已退役功能：给键就说明原因，不给键就出全表 ──
    static int Retired(string key)
    {
        Fix();
        string[][] R = new string[][] {
            new[] { "3",  "启动 DSH（带体检 .cmd）", "目标脚本已进 _归档\\坏脚本（文件名自己写着坏），桌面无可用版本；改用 2" },
            new[] { "6",  "R1 自检",               "R1「每条回复首句带频道名前缀」这条约束早已不在现行 prompt-custom 里，查的是死掉的东西" },
            new[] { "7",  "回执台",                "回执是 11-13 的 wn/wcn/ln 三总管编制产物，那套编制已废" },
            new[] { "9",  "dn-tools 运维台",       "dn-tools\\menu.cmd 已不在桌面（只剩旧记录里的 1 B 空壳）" },
            new[] { "O",  "整理执行脚本",           "11-13 一次性活（锚定+编码+冒烟），已完成；构建链已由 build-all.ps1 承接" },
            new[] { "R",  "R1 守护",               "同 6，R1 已死；快照目录 _backup\\r1 保留" },
            new[] { "W",  "框架更换",              "依赖 like google（11-17 后停用）；框架已换成 cordis bundle 体系" },
            new[] { "I",  "攻击面隔离",            "依赖 _隔离-attack-surface-20261116 报告，该目录已不在桌面" },
            new[] { "J",  "JAIL 进程",             "判据源 allowlist.json 由 I 生成，I 退役后失去基线的意义" },
            new[] { "K",  "BREAK 进程",            "本地破甲对比测试；现在直接就是，不需要再做对照实验" },
            new[] { "P",  "圈地企划",              "依赖 circleplan.owner 身份闸，该文件从未落地" },
            new[] { "X",  "AdminPass",             "五条提权路是给「受限令牌」环境造的；本机 approval policy 已是 never + danger-full-access" },
            new[] { "Z",  "Check 原则（八闸）",      "同上：八闸的前提是有人在管权限，现在没有那一层" },
            new[] { "N",  "重启闸",                "票制是为「有脚本会重启 DSH」造的；没有那样的脚本了，票只是累赘" },
            new[] { "Q",  "_CRY 负则门",           "内部实验概念，未进任何真实判断链" },
            new[] { "C",  "一键重启链",            "与 R9「DSH 启停只能主人亲手点」直接冲突 —— 这个键会杀掉全部会话" },
            new[] { "D",  "安全重启",              "同上，C 的温和版；仍属自动重启，越过了 R9" },
            new[] { "G",  "目标（读进程.txt）",      "进程.txt 已进 _归档\\20261117\\清单-旧版" },
        };
        if (key != "")
        {
            foreach (var r in R) if (r[0] == key)
            {
                Console.WriteLine();
                Console.WriteLine("  [" + r[0] + "] " + r[1] + " —— 已退役");
                Console.WriteLine("  原因：" + r[2]);
                Console.WriteLine("  脚本源仍在 dshdesk1\\ 与 exe 内嵌资源里，要恢复就说一声。");
                return 0;
            }
            Console.WriteLine("  （" + key + " 不在退役表里）");
            return 0;
        }
        Head("已退役功能  ·  " + R.Length + " 项（脚本都还在，只是从菜单移出）");
        foreach (var r in R) Console.WriteLine("  [" + r[0] + "] " + r[1].PadRight(22) + " — " + r[2]);
        Console.WriteLine();
        Console.WriteLine("  要恢复哪一项：说一声，改一行菜单就能回来。");
        return 0;
    }

    static int Main(string[] a)
    {
        try { return MainCore(a); }
        catch (Exception ex) { Fix(); Console.WriteLine("[内部错误] " + ex.GetType().Name + ": " + ex.Message); return 1; }
    }

    static int MainCore(string[] a)
    {
        Fix();
        DetectPaths();
        string c = (a.Length > 0 && a[0] != null) ? a[0].Trim() : "menu";
        // 允许直接打「/回执」「/整理执行脚本」—— 去掉前导斜杠再分发（DSH 真命令没生效时的兜底）
        c = c.TrimStart('/', '\\').Trim();
        string cl = c.ToLowerInvariant();
        bool force = false;
        for (int i = 1; i < a.Length; i++) if (a[i] == "--force") force = true;
        int rc;
        switch (cl)
        {
            case "menu":     rc = Menu(); break;
            case "status":   rc = Status(); break;
            case "goal":     rc = Goal(false); break;
            case "close":    rc = CloseDsh(); break;
            case "launch":   rc = Cmd("\"" + S_Launch + "\""); break;
            case "guard":    rc = GuardMenu(); break;
            case "check":    rc = FixCheck(); break;
            case "fixcheck": rc = FixCheck(); break;
            case "r1":       rc = R1(); break;
            case "fix":      rc = FixRun(force); break;
            case "snapshot": Fix(); Console.WriteLine("快照: " + Snapshot()); rc = 0; break;
            case "replies": case "回执": case "huizhi":
                Retired("7"); rc = 0; break;
            case "backup":   rc = BackupList(); break;
            case "tools":    rc = Cmd("\"" + S_Tools + "\""); break;
            case "extract":
                Fix();
                {
                    string[] all = { R_Recover, R_Guard, R_R1, R_R1G, R_CFG, R_AI, R_MODEL,
                                     R_SWAP, R_ISO, R_JAIL, R_BRK, R_CIRCLE, R_HOT,
                                     R_ADMIN, R_HOLD, R_AB, R_GUARD, R_DIAG, R_CLEAR };
                    int okN = 0, badN = 0;
                    foreach (var fn in all)
                    {
                        try { Console.WriteLine(Extract(fn)); okN++; }
                        catch (Exception ex) { Console.WriteLine("  [跳过] " + fn + " — " + ex.Message); badN++; }
                    }
                    Console.WriteLine();
                    Console.WriteLine("  已释放 " + okN + " 个 / 失败 " + badN + " 个 → " + ScriptDir());
                }
                rc = 0; break;
            case "swap": case "框架更换": case "框架更换方案": case "framework":
                rc = SwapCtl(); break;
            case "iso": case "隔离": case "攻击面":
                rc = IsoCtl(); break;
            case "jail": case "ja":
                rc = JailCtl(); break;
            case "break": case "brk":
                rc = BreakCtl(); break;
            case "cry": case "_cry": case "负则":
                rc = CryGate(); break;
            case "cryprobe": case "负则自测":
                CryProbe(); rc = 0; break;
            case "restart": case "重启闸": case "guardon":
                Retired("N"); rc = 0; break;
            case "abcheck": case "ab": case "原则": case "八闸":
                rc = CheckCtl(); break;
            case "hold": case "通道": case "high":
                rc = HoldCtl(); break;
            case "admin": case "adminpass": case "提权": case "admin通行":
                rc = AdminCtl(); break;
            case "hot": case "reload": case "热重载": case "全热重载":
                rc = HotCtl(); break;
            case "circle": case "圈地": case "圈地企划":
                rc = CircleCtl(); break;
            case "organize": case "整理执行脚本": case "zhengli": case "整理":
                Retired("O"); rc = 0; break;
            case "clear": case "clearplugins": case "purge": case "清插件": case "插件": case "clearplg":
                rc = ClearPlugins(a.Length > 1 ? a[1].Trim() : "list", a.Length > 2 ? a[2].Trim() : ""); break;
            case "clearlist": case "插件清单":
                rc = ClearPlugins("list", ""); break;
            case "cleardoctor": case "插件诊断":
                rc = ClearPlugins("doctor", ""); break;
            case "clearsafe": case "插件安全":
                rc = ClearPlugins("safe", ""); break;
            case "clearrestore": case "插件回滚":
                rc = ClearPlugins("restore", ""); break;
            case "v": case "-v": case "version": case "版本":
                Fix();
                {
                    var asmv = Assembly.GetExecutingAssembly();
                    string loc = asmv.Location;
                    var fi = new FileInfo(loc);
                    string hex = "";
                    using (var fs = File.OpenRead(loc))
                    {
                        var hb = System.Security.Cryptography.SHA256.Create().ComputeHash(fs);
                        hex = BitConverter.ToString(hb).Replace("-", "");
                    }
                    Console.WriteLine("dsh-tools.exe  " + fi.Length + " B ｜ sha " + hex.Substring(0, 16) + " ｜ " + fi.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss"));
                    Console.WriteLine("版本          v" + asmv.GetName().Version + " ｜ " + (Attribute.GetCustomAttribute(asmv, typeof(AssemblyInformationalVersionAttribute)) as AssemblyInformationalVersionAttribute).InformationalVersion);
                    Console.WriteLine("内置资源 " + asmv.GetManifestResourceNames().Length + " 个 ｜ " + string.Join(", ", asmv.GetManifestResourceNames()));
                    Console.WriteLine("释放目录  " + ScriptDir());
                    Console.WriteLine("自检：dsh-tools.exe selftest（跑全部只读项，不碰 close/launch/fix）");
                }
                rc = 0; break;
            case "retired": case "退役": case "e":
                Retired(""); rc = 0; break;
            case "selftest": case "自检": case "st":
                rc = SelfTest(); break;
            case "sys": case "系统诊断": case "xray": case "现场":
                rc = SysMain(a); break;
            case "findpath": case "detects": case "paths": case "路径": case "环境":
                rc = FindPath(); break;
            case "help": case "/?": case "-h":
                Fix();
                Console.WriteLine("dsh-tools.exe  <子命令>   （修复脚本已内置，不依赖桌面 .ps1）");
                Console.WriteLine("  menu(默认) 菜单      status 状态        close 关闭    launch 启动");
                Console.WriteLine("  fix 内置修复(需关闭)  fixcheck 修复预演   snapshot 只拍快照");
                Console.WriteLine("  check 体检            r1 R1自检          replies 回执台");
                Console.WriteLine("  backup 备份清单       tools dn-tools      organize /整理执行脚本");
                Console.WriteLine("  guard 护盾菜单        extract 释放内置脚本到 dshdesk1\\_run\\");
                Console.WriteLine("  swap /框架更换       框架更换最终方案（判据/方案书/上线包，不重启）");
                Console.WriteLine("  iso 攻击面隔离       八面实测 / 落基线 / 出隔离单");
                Console.WriteLine("  jail JAIL 进程       攻击面守卫 once|start|stop|status");
                Console.WriteLine("  break BREAK 进程     本地破甲执行 once|start|stop|status");
                Console.WriteLine("  circle 圈地企划       NO BODY else 一键：deploy|status|seal|unseal|cred");
                Console.WriteLine("  hot 全热重载          by rules 六判据 once|verify|daemon|daemonstop|status");
                Console.WriteLine("  admin AdminPass       by owner by memory：check|pass|verify|clean");
                Console.WriteLine("  hold 常驻 High 通道   start|send|status|stop|purge（一次 UAC）");
                Console.WriteLine("  v / version          自证版本（字节/sha/时间/资源清单）");
                Console.WriteLine("  clear <list|doctor|safe|purge|disable|enable|restore>  一键清插件/诊断/回滚");
                Console.WriteLine("  findpath /路径       探测全部路径+存在性+端口（换机器换用户自检）");
                Console.WriteLine("  sys / 系统诊断       ★ 系统层只读体检（14 项，全部不碰系统）");
                Console.WriteLine("      sys           一屏概览      sys info    系统信息(CPU/内存/主板/补丁/卷)");
                Console.WriteLine("      sys ports     端口→PID→进程→命令行（含保留区间冲突）");
                Console.WriteLine("      sys procs     进程 Top20 + DSH 相关    sys net     代理三处对比/DNS/网关/对外监听");
                Console.WriteLine("      sys startup   启动项 + 非微软计划任务    sys svc     非微软服务/驱动");
                Console.WriteLine("      sys evt [n]   最近 n 条 Error/Critical + 蓝屏/崩溃/断电");
                Console.WriteLine("      sys disk [路径] 卷容量 + 大文件 Top15    sys path    PATH 冲突 + 运行时版本 + git 全局配置");
                Console.WriteLine("      sys sec       Defender/防火墙/UAC/执行策略  sys dsh   DSH 会话/插件/patch 现场 + 配置体检");
                Console.WriteLine("      sys sess [n|all] 会话体检：多帧 zstd 切帧真解（压缩/重试/时长/反模式）");
                Console.WriteLine("      sys all       全跑一遍并写报告 _run\\sysreport-<时间>.txt");
                Console.WriteLine("  /回执  /整理执行脚本   也可以直接当中文子命令打（去掉斜杠后的名字）");
                rc = 0; break;
            default:
                Fix(); Console.WriteLine("未知子命令: " + c); Console.WriteLine("用 dsh-tools.exe help"); rc = 2; break;
        }
        Fix();
        return rc;
    }
    // ── 自检：跑全部只读项，报告能不能用（不碰 关闭/启动/修复/清插件）──
    static int SelfTest()
    {
        Fix();
        Head("自检  ·  只读项全跑（不碰 关闭 / 启动 / 修复 / 清插件）");
        int bad = 0;
        Console.WriteLine("  [1] 路径");
        string[] nm = { "桌面", "工作区", "DSH 主目录", "DSH 主程序" };
        string[] pa = { Desk, Ws, DshHome, Dsh };
        bool[] dir = { true, true, true, false };
        for (int i = 0; i < nm.Length; i++)
        {
            bool ok = dir[i] ? Directory.Exists(pa[i]) : File.Exists(pa[i]);
            if (!ok) bad++;
            Console.WriteLine("      " + (ok ? "[有]" : "[缺]") + " " + nm[i].PadRight(10) + " → " + pa[i]);
        }
        int pt = DetectPort();
        Console.WriteLine("  [2] DSH 端口  " + (pt > 0 ? ("127.0.0.1:" + pt) : "未探测到"));
        if (pt <= 0) bad++;
        Console.WriteLine("  [3] DSH 进程  " + Count() + " 个");
        var asm = Assembly.GetExecutingAssembly();
        var rs = asm.GetManifestResourceNames();
        Console.WriteLine("  [4] 内嵌资源  " + rs.Length + " 个  → " + ScriptDir());
        if (rs.Length < 19) { bad++; Console.WriteLine("      [警告] 资源数不足，可能不是完整构建"); }
        Console.WriteLine("  [5] 崩溃恢复体检 dsh-recover -Check");
        try
        {
            int c = Ps(Extract(R_Recover), "-Check");
            Console.WriteLine("      exit=" + c + (c == 0 ? "（全绿）" : (c == 2 ? "（有问题，看上面）" : "（异常）")));
            if (c != 0 && c != 2) bad++;
        }
        catch (Exception ex) { Console.WriteLine("      失败: " + ex.Message); bad++; }

        Console.WriteLine();
        Console.WriteLine("  [6] 每个内嵌脚本的 -SelfTest（各自判「我在这台机器上能不能用」）");
        {
            string[] all = { R_Recover, R_Guard, R_R1, R_R1G, R_CFG, R_AI, R_MODEL,
                             R_SWAP, R_ISO, R_JAIL, R_BRK, R_CIRCLE, R_HOT,
                             R_ADMIN, R_HOLD, R_AB, R_GUARD, R_DIAG, R_CLEAR };
            int sBad = 0;
            foreach (var fn in all)
            {
                try
                {
                    string file = Extract(fn);
                    int c = Ps(file, "-SelfTest");
                    if (c != 0) sBad++;
                    Console.WriteLine("      " + (c == 0 ? "[OK]" : "[!] ") + "  " + fn.PadRight(22) + " exit=" + c);
                }
                catch (Exception ex)
                {
                    sBad++;
                    Console.WriteLine("      [x]   " + fn.PadRight(22) + " — " + ex.Message);
                }
            }
            Console.WriteLine("      小计：19 个脚本，" + (19 - sBad) + " 个依赖齐全 / " + sBad + " 个有缺");
            if (sBad > 0) bad++;
        }

        // [7] 2026-12-05 新增：sys 组冒烟（只读，验新加的 8 个子命令在这台机器上真跑得动）
        Console.WriteLine();
        Console.WriteLine("  [7] sys 组冒烟（只读，不打正文只看退出码）");
        {
            int sysBad = 0;
            SayQuiet = true;
            string[] subs = { "info", "ports", "net", "startup", "svc", "path", "sec", "dsh" };
            foreach (var sub in subs)
            {
                SB.Length = 0;
                int c = 0;
                try { c = SysMain(new string[] { "sys", sub }); }
                catch (Exception ex) { Console.WriteLine("      [x] sys " + sub + " — " + ex.Message); sysBad++; continue; }
                Console.WriteLine("      " + (c == 0 ? "[OK]" : "[!] ") + "  sys " + sub.PadRight(10) + "  exit=" + c);
                if (c != 0) sysBad++;
            }
            SayQuiet = false;
            Console.WriteLine("      小计：8 项，" + (8 - sysBad) + " 通过 / " + sysBad + " 失败");
            if (sysBad > 0) bad++;
        }
        Console.WriteLine();
        Console.WriteLine("  结论：" + (bad == 0 ? "全部就绪" : (bad + " 项需要注意")));
        return bad == 0 ? 0 : 2;
    }
}
