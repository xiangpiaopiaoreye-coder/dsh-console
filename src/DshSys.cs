using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Management;
using System.Net;
using System.Security.Cryptography;
using System.Text;

// ═══════════════════════════════════════════════════════════════════════
// dsh-tools.exe · sys 组 —— 系统诊断 / 环境体检 / DSH 现场
// 2026-12-05 新增（优化版 v2）：全部只读，不杀进程、不改注册表、不装东西。
// 设计取向抄自 winutil / Win11Debloat / hellzerg-optimizer / osquery：
//   ① 先读现状再给结论（不写死期望值）
//   ② 每条结论都带「证据」= 具体路径/端口/PID/字节数
//   ③ 缺依赖时说清楚缺什么、为什么不算故障（不静默跳过）
// 编译：csc 系统自带版只认 C# 5 —— 禁 $"" / ?. / nameof / 表达式体 / using static
// ═══════════════════════════════════════════════════════════════════════
partial class DshTools
{
    static readonly StringBuilder SB = new StringBuilder();
    static bool SayQuiet = false;

    static void Say(string s) { if (!SayQuiet) Console.WriteLine(s); SB.AppendLine(s); }
    static void Say() { if (!SayQuiet) Console.WriteLine(); SB.AppendLine(); }

    // ── 显示宽度（CJK 记 2，不然表格全歪）────────────────────────────
    static int DW(string s)
    {
        if (s == null) return 0;
        int w = 0;
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (char.IsHighSurrogate(c) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1])) { w += 2; i++; continue; }
            w += IsWideCh(c) ? 2 : 1;
        }
        return w;
    }
    static bool IsWideCh(char c)
    {
        return (c >= 0x1100 && c <= 0x115F) || c == 0x2329 || c == 0x232A
            || (c >= 0x2E80 && c <= 0xA4CF && c != 0x303F)
            || (c >= 0xAC00 && c <= 0xD7A3)
            || (c >= 0xF900 && c <= 0xFAFF)
            || (c >= 0xFE30 && c <= 0xFE6F)
            || (c >= 0xFF00 && c <= 0xFF60)
            || (c >= 0xFFE0 && c <= 0xFFE6);
    }
    static string Fit(string s, int w)
    {
        if (s == null) s = "";
        int d = DW(s);
        if (d > w)   // 超宽按显示宽度截断，补 …（不能按 char 截，会切坏中文）
        {
            StringBuilder b = new StringBuilder();
            int acc = 0;
            for (int i = 0; i < s.Length; i++)
            {
                int unitLength = char.IsHighSurrogate(s[i]) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]) ? 2 : 1;
                int cw = unitLength == 2 ? 2 : (IsWideCh(s[i]) ? 2 : 1);
                if (acc + cw > w - 1) break;
                b.Append(s.Substring(i, unitLength));
                acc += cw;
                i += unitLength - 1;
            }
            s = b.ToString() + "…";
            d = DW(s);
        }
        return d >= w ? s : s + new string(' ', w - d);
    }
    static string FmtSize(long b)
    {
        if (b >= 1073741824L) return (b / 1073741824.0).ToString("0.00") + " GB";
        if (b >= 1048576L) return (b / 1048576.0).ToString("0.0") + " MB";
        if (b >= 1024L) return (b / 1024.0).ToString("0.0") + " KB";
        return b + " B";
    }
    static void KV(string k, string v) { Say("  " + Fit(k, 16) + " " + (v == null ? "—" : v)); }
    static void Table(string[] heads, int[] ws, List<string[]> rows)
    {
        StringBuilder h = new StringBuilder("  ");
        int total = 0;
        for (int i = 0; i < heads.Length; i++) { h.Append(Fit(heads[i], ws[i])).Append(' '); total += ws[i] + 1; }
        Say(h.ToString().TrimEnd());
        Say("  " + new string('-', Math.Min(total + 2, 100)));
        if (rows.Count == 0) { Say("  （空）"); return; }
        foreach (var r in rows)
        {
            StringBuilder b = new StringBuilder("  ");
            for (int i = 0; i < ws.Length; i++) b.Append(Fit(i < r.Length ? r[i] : "", ws[i])).Append(' ');
            Say(b.ToString().TrimEnd());
        }
    }
    static void SayHead(string t)
    {
        Say();
        Say("── " + t + " " + new string('─', Math.Max(2, 56 - DW(t))));
    }

    // ── 跑一段 PowerShell 正文（临时 .ps1 文件，避免多层引号地狱）──────────
    // 2026-12-05：先前用 "-Command \"...\"" 内嵌 PS，Message 里的 `r`n / | 转义在 C# 字符串里
    // 会被吃掉一层，实测 Get-WinEvent 那种带哈希表+格式串的查询直接返回空。改成写临时文件 +
    // -File 执行，正文原样落盘，零转义。
    static string RunPsScript(string body)
    {
        string f = Path.Combine(ScriptDir(), "_ps-" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".ps1");
        try
        {
            Directory.CreateDirectory(ScriptDir());
            File.WriteAllText(f, "$ErrorActionPreference='SilentlyContinue'\n$OutputEncoding=[Text.Encoding]::UTF8\n[Console]::OutputEncoding=[Text.Encoding]::UTF8\n" + body, new UTF8Encoding(true));
            return CaptureOut("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + f + "\"");
        }
        catch { return ""; }
        finally { try { File.Delete(f); } catch { } }
    }

    // ── WMI 一把抓（失败返回空，不抛）──────────────────────────────────
    static List<Dictionary<string, string>> Wmi(string scopePath, string query, params string[] cols)
    {
        var outp = new List<Dictionary<string, string>>();
        try
        {
            ManagementScope sc = string.IsNullOrEmpty(scopePath) ? new ManagementScope() : new ManagementScope(scopePath);
            sc.Connect();
            using (var s = new ManagementObjectSearcher(sc, new ObjectQuery(query)))
            using (var rs = s.Get())
            {
                foreach (ManagementObject mo in rs)
                {
                    var d = new Dictionary<string, string>();
                    foreach (var c in cols)
                    {
                        string v = null;
                        try { object o = mo[c]; if (o != null) v = o.ToString(); } catch { }
                        d[c] = v;
                    }
                    outp.Add(d);
                    mo.Dispose();
                }
            }
        }
        catch { }
        return outp;
    }

    // CIM 时间 "20261205111250.123456+480" → DateTime
    static DateTime? CimTime(string s)
    {
        if (string.IsNullOrEmpty(s) || s.Length < 14) return null;
        try { return ManagementDateTimeConverter.ToDateTime(s); } catch { return null; }
    }

    // 端口表：netstat 解析（比 WMI 快，且不受进程枚举限制）
    class PortRow { public string Proto, Local, Remote, State; public int Pid; }
    static List<PortRow> NetstatRows()
    {
        var list = new List<PortRow>();
        string txt = CaptureOut("netstat.exe", "-ano");
        if (string.IsNullOrEmpty(txt)) return list;
        foreach (var line in txt.Split('\n'))
        {
            string t = line.Trim();
            if (t.Length < 10) continue;
            if (!t.StartsWith("TCP") && !t.StartsWith("UDP")) continue;
            var p = t.Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
            if (p.Length < 4) continue;
            var r = new PortRow();
            r.Proto = p[0];
            r.Local = p[1];
            r.Remote = p.Length > 2 ? p[2] : "";
            r.State = p.Length > 3 ? p[3] : "";
            int pid = 0;
            string last = p[p.Length - 1];
            int.TryParse(last, out pid);
            if (pid == 0 && p.Length >= 2) int.TryParse(p[p.Length - 2], out pid);
            r.Pid = pid;
            list.Add(r);
        }
        return list;
    }

    static Dictionary<int, string[]> PidMap()
    {
        var m = new Dictionary<int, string[]>();
        foreach (var d in Wmi(null, "SELECT ProcessId,Name,CommandLine FROM Win32_Process", "ProcessId", "Name", "CommandLine"))
        {
            int pid = 0;
            int.TryParse(d["ProcessId"], out pid);
            if (pid <= 0) continue;
            m[pid] = new string[] { d["Name"] ?? "", d["CommandLine"] ?? "" };
        }
        return m;
    }

    static int PortOf(string ep)
    {
        int i = ep.LastIndexOf(':');
        if (i < 0) return 0;
        int p = 0;
        int.TryParse(ep.Substring(i + 1), out p);
        return p;
    }
    static bool IsLoopback(string ep)
    {
        return ep.StartsWith("127.") || ep.StartsWith("[::1]") || ep.StartsWith("localhost");
    }
    static bool IsAllIfaces(string ep)
    {
        return ep.StartsWith("0.0.0.0:") || ep.StartsWith("[::]:");
    }

    // ═════════════════════════════════════════════════════════════════
    //  入口
    // ═════════════════════════════════════════════════════════════════
    static int SysMain(string[] a)
    {
        string sub = a.Length > 1 ? a[1].Trim().ToLowerInvariant() : "overview";
        switch (sub)
        {
            case "overview": case "概览": case "": return SysOverview();
            case "info": case "系统": return SysInfo();
            case "ports": case "端口": return SysPorts(false);
            case "portsall": case "端口全": return SysPorts(true);
            case "procs": case "进程": return SysProcs(a.Length > 2 ? a[2] : "");
            case "net": case "网络": return SysNet();
            case "startup": case "启动项": return SysStartup();
            case "svc": case "服务": return SysSvc();
            case "evt": case "日志": return SysEvt(a.Length > 2 ? a[2] : "");
            case "disk": case "磁盘": return SysDisk(a.Length > 2 ? a[2] : "");
            case "path": case "路径": return SysPath();
            case "sec": case "安全": return SysSec();
            case "dsh": case "现场": return SysDsh();
            case "sess": case "session": case "会话": return SysSess(a.Length > 2 ? a[2] : "");
        case "llm": case "cost": case "花费": case "钱": return SysLlm(a.Length > 2 ? a[2] : "");
        case "scriptsrc": case "溯源": case "脚本溯源": return SysScriptSrc(a.Length > 2 ? a[2] : "");
            case "all": case "全部": return SysAll();
            case "help": case "-h": case "?": SysHelp(); return 0;
            default:
                Fix(); Console.WriteLine("未知 sys 子命令: " + sub); Console.WriteLine("用 dsh-tools.exe sys help"); return 2;
        }
    }

    static void SysHelp()
    {
        Fix();
        Console.WriteLine("dsh-tools.exe sys <项目>   —— 系统诊断（全部只读，不改任何东西）");
        Console.WriteLine("  (无参)/overview  一屏概览：系统 + 监听端口 + 关键进程 + DSH 现场");
        Console.WriteLine("  info             系统信息：版本/CPU/内存/主板/开机时长/补丁/卷");
        Console.WriteLine("  ports [all]      端口→PID→进程→命令行（默认只 LISTENING，all=含已建立）");
        Console.WriteLine("  procs [关键字]   进程 Top20（按内存）+ DSH 相关进程 + 父链");
        Console.WriteLine("  net              代理三处对比 / DNS / 默认网关 / 0.0.0.0 暴露面");
        Console.WriteLine("  startup          启动项：Run/RunOnce/启动文件夹 + 非微软计划任务");
        Console.WriteLine("  svc              非微软服务（运行中/自启）+ 第三方驱动");
        Console.WriteLine("  evt [n]          最近 n 条 Error/Critical + 蓝屏 1001/崩溃 1000/断电 41");
        Console.WriteLine("  disk [路径]      卷容量 + 指定路径大文件 Top15（默认只列卷）");
        Console.WriteLine("  path             PATH 同名冲突 + 运行时版本矩阵(.NET/Python/Node/Git)");
        Console.WriteLine("  sec              Defender/防火墙/UAC/执行策略/对外监听");
        Console.WriteLine("  dsh              DSH 现场：会话数量字节 / 插件与 bundle / 端口 / patch 体检");
        Console.WriteLine("  sess [n|all]     会话体检：多帧 zstd 切帧真解，看 U用户/A助手/T工具/压压缩/重试/时长");
        Console.WriteLine("  llm [n|all]      模型花费：usage 累加，按模型/按天 + 缓存命中率 + 参考金额");
        Console.WriteLine("  scriptsrc [目录] 脚本溯源：内嵌资源与源文件逐个 sha256 比对（默认 D:\\dshdesk1）");
        Console.WriteLine("  all              全部跑一遍，报告写到 _run\\sysreport-<时间>.txt");
        Console.WriteLine();
        Console.WriteLine("  退出码：0 正常 / 2 有红项或执行失败");
    }

    // ═════════════════════════════════════════════════════════════════
    //  1. 概览
    // ═════════════════════════════════════════════════════════════════
    static int SysOverview()
    {
        Head("概览  ·  这台机器现在的样子（只读）");
        int n = 0;
        // 系统
        var os = Wmi(null, "SELECT Caption,BuildNumber,Version,LastBootUpTime,TotalVisibleMemorySize,FreePhysicalMemory FROM Win32_OperatingSystem",
                     "Caption", "BuildNumber", "LastBootUpTime", "TotalVisibleMemorySize", "FreePhysicalMemory");
        if (os.Count > 0)
        {
            var o = os[0];
            KV("系统", o["Caption"] + "  build " + o["BuildNumber"]);
            DateTime? bt = CimTime(o["LastBootUpTime"]);
            long tot = 0, fre = 0;
            long.TryParse(o["TotalVisibleMemorySize"], out tot);
            long.TryParse(o["FreePhysicalMemory"], out fre);
            KV("内存", FmtSize(fre * 1024) + " 可用 / " + FmtSize(tot * 1024) + " 总计");
            if (bt.HasValue)
            {
                TimeSpan up = DateTime.Now - bt.Value;
                KV("已开机", string.Format("{0} 天 {1} 小时 {2} 分（{3}）", (int)up.TotalDays, up.Hours, up.Minutes, bt.Value.ToString("yyyy-MM-dd HH:mm")));
            }
            n++;
        }
        // 卷
        SayHead("卷");
        foreach (var d in DriveInfo.GetDrives())
        {
            if (!d.IsReady) continue;
            try
            {
                long free = d.TotalFreeSpace, total = d.TotalSize;
                int pct = total > 0 ? (int)(100.0 * free / total) : 0;
                Say(string.Format("  {0,-4} {1,-10} {2,10} 空闲 / {3,10}  ({4}% 空闲){5}",
                    d.Name.Replace("\\", ""), d.DriveFormat, FmtSize(free), FmtSize(total), pct,
                    (100 - pct >= 90 ? "  ← 快满" : "")));
            }
            catch { }
        }
        // 监听端口
        SayHead("监听端口（全部）");
        var pids = PidMap();
        var rows = new List<string[]>();
        foreach (var r in NetstatRows())
        {
            if (r.State != "LISTENING" && r.State != "LISTEN") continue;
            string nm = pids.ContainsKey(r.Pid) ? pids[r.Pid][0] : "?";
            string cmd = pids.ContainsKey(r.Pid) ? (pids[r.Pid][1] ?? "") : "";
            if (cmd.Length > 46) cmd = cmd.Substring(0, 46) + "…";
            rows.Add(new string[] { Fit(r.Proto, 4), Fit(r.Local, 26), Fit(nm, 22), Fit(r.Pid.ToString(), 6), cmd });
            if (rows.Count >= 40) break;
        }
        Table(new string[] { "协议", "监听地址", "进程", "PID", "命令行" }, new int[] { 4, 26, 22, 6, 46 }, rows);
        // DSH 现场（简版）
        SayHead("DSH 现场");
        int ds = DshLivePort();
        KV("DSH 端口", ds > 0 ? ("127.0.0.1:" + ds) : "未探测到（DSH 没在跑是正常态）");
        Say("  用 sys dsh 看会话/插件全貌");
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  2. 系统信息
    // ═════════════════════════════════════════════════════════════════
    static int SysInfo()
    {
        Head("系统信息  ·  换机器换用户都能跑（全部运行时探测）");
        var os = Wmi(null, "SELECT Caption,BuildNumber,Version,InstallDate,LastBootUpTime,TotalVisibleMemorySize,FreePhysicalMemory,OSArchitecture,RegisteredUser FROM Win32_OperatingSystem",
                     "Caption", "BuildNumber", "Version", "InstallDate", "LastBootUpTime", "TotalVisibleMemorySize", "FreePhysicalMemory", "OSArchitecture", "RegisteredUser");
        if (os.Count > 0)
        {
            var o = os[0];
            KV("操作系统", o["Caption"]);
            KV("版本", "build " + o["BuildNumber"] + "  ·  " + o["Version"] + "  ·  " + o["OSArchitecture"]);
            DateTime? inst = CimTime(o["InstallDate"]);
            if (inst.HasValue) KV("安装日期", inst.Value.ToString("yyyy-MM-dd"));
            DateTime? bt = CimTime(o["LastBootUpTime"]);
            if (bt.HasValue)
            {
                TimeSpan up = DateTime.Now - bt.Value;
                KV("上次开机", string.Format("{0}（已 {1} 天 {2} 小时）", bt.Value.ToString("yyyy-MM-dd HH:mm"), (int)up.TotalDays, up.Hours));
            }
            KV("注册用户", o["RegisteredUser"]);
            long tot = 0, fre = 0;
            long.TryParse(o["TotalVisibleMemorySize"], out tot);
            long.TryParse(o["FreePhysicalMemory"], out fre);
            KV("内存", FmtSize(fre * 1024) + " 可用 / " + FmtSize(tot * 1024) + " 总计");
        }
        var cpu = Wmi(null, "SELECT Name,NumberOfCores,NumberOfLogicalProcessors,MaxClockSpeed FROM Win32_Processor",
                      "Name", "NumberOfCores", "NumberOfLogicalProcessors", "MaxClockSpeed");
        if (cpu.Count > 0)
        {
            var c = cpu[0];
            KV("CPU", (c["Name"] ?? "").Trim());
            KV("核心/线程", c["NumberOfCores"] + " 核 / " + c["NumberOfLogicalProcessors"] + " 线程  @ " + c["MaxClockSpeed"] + " MHz");
        }
        var bb = Wmi(null, "SELECT Manufacturer,Product,Version FROM Win32_BaseBoard", "Manufacturer", "Product", "Version");
        if (bb.Count > 0) KV("主板", (bb[0]["Manufacturer"] ?? "") + " " + (bb[0]["Product"] ?? "") + " " + (bb[0]["Version"] ?? ""));
        var bio = Wmi(null, "SELECT SMBIOSBIOSVersion,ReleaseDate FROM Win32_BIOS", "SMBIOSBIOSVersion", "ReleaseDate");
        if (bio.Count > 0) KV("BIOS", bio[0]["SMBIOSBIOSVersion"]);
        // 补丁（最近的 8 个）
        SayHead("最近的更新补丁");
        var hf = Wmi(null, "SELECT HotFixID,InstalledOn FROM Win32_QuickFixEngineering", "HotFixID", "InstalledOn");
        var hr = new List<string[]>();
        foreach (var h in hf.Take(8)) hr.Add(new string[] { Fit(h["HotFixID"], 14), h["InstalledOn"] ?? "" });
        if (hr.Count == 0) Say("  （WMI 没报补丁，可能系统是精简版或权限不足）");
        else Table(new string[] { "补丁号", "安装日期" }, new int[] { 14, 14 }, hr);
        // 卷
        SayHead("卷");
        var vr = new List<string[]>();
        foreach (var d in DriveInfo.GetDrives())
        {
            if (!d.IsReady) continue;
            try
            {
                long free = d.TotalFreeSpace, total = d.TotalSize;
                vr.Add(new string[] { Fit(d.Name, 4), Fit(d.DriveFormat, 6), Fit(FmtSize(total), 10), Fit(FmtSize(free), 10), Fit(total > 0 ? ((int)(100.0 * free / total)).ToString() + "%" : "?", 6), d.VolumeLabel ?? "" });
            }
            catch { }
        }
        Table(new string[] { "盘", "格式", "总容量", "空闲", "空闲率", "卷标" }, new int[] { 4, 6, 10, 10, 6, 18 }, vr);
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  3. 端口定位（最常用：谁占了我的 11434/8000/3400）
    // ═════════════════════════════════════════════════════════════════
    static int SysPorts(bool all)
    {
        Head("端口占用  ·  端口→PID→进程→命令行" + (all ? "（含已建立连接）" : "（只看监听）"));
        var pids = PidMap();
        var rows = new List<string[]>();
        int listen = 0, exposed = 0;
        foreach (var r in NetstatRows())
        {
            bool isListen = (r.State == "LISTENING" || r.State == "LISTEN");
            if (!all && !isListen) continue;
            if (isListen) listen++;
            if (isListen && IsAllIfaces(r.Local)) exposed++;
            string nm = pids.ContainsKey(r.Pid) ? pids[r.Pid][0] : "?";
            string cmd = pids.ContainsKey(r.Pid) ? (pids[r.Pid][1] ?? "") : "";
            if (cmd.Length > 60) cmd = cmd.Substring(0, 60) + "…";
            rows.Add(new string[] {
                Fit(r.Proto, 4), Fit(r.Local, 26), Fit(r.Remote, 22), Fit(r.State, 12),
                Fit(nm, 16), Fit(r.Pid.ToString(), 6), cmd
            });
        }
        Table(new string[] { "协议", "本地地址", "远端", "状态", "进程", "PID", "命令行" },
              new int[] { 4, 26, 22, 12, 16, 6, 60 }, rows);
        Say();
        Say("  小计：" + rows.Count + " 条 ｜ 监听 " + listen + " 个 ｜ 其中对外(0.0.0.0/::) " + exposed + " 个");
        if (exposed > 0) Say("  [提示] 对外监听不是故障，但要知道是谁 —— 上行已列出进程与命令行。");

        // ── 保留区间冲突（Hyper-V/WSL 会成段霸占端口，绑定时报 EACCES，看 netstat 却全空）──
        // 依据 dsh-toolkit dsh-doctor 第 3 项（DSH #589）；判据 = netsh 的排除段 ∩ 正在用的端口
        string ex = CaptureOut("netsh.exe", "int ipv4 show excludedportrange protocol=tcp");
        var ranges = new List<int[]>();
        if (!string.IsNullOrEmpty(ex))
        {
            foreach (var ln in ex.Split('\n'))
            {
                var m2 = System.Text.RegularExpressions.Regex.Match(ln, @"^\s*(\d+)\s+(\d+)\s*$");
                if (m2.Success)
                {
                    int a, b;
                    int.TryParse(m2.Groups[1].Value, out a);
                    int.TryParse(m2.Groups[2].Value, out b);
                    if (a > 0 && b >= a) ranges.Add(new int[] { a, b });
                }
            }
        }
        SayHead("端口保留区间（Hyper-V / WSL 霸占段）");
        if (ranges.Count == 0) Say("  （没有排除段，或 netsh 需要管理员）");
        else
        {
            var sb2 = new List<string>();
            foreach (var r2 in ranges) sb2.Add(r2[0] + "-" + r2[1]);
            Say("  共 " + ranges.Count + " 段：" + string.Join("、", sb2.ToArray()));
            string hit = "";
            var seenP = new Dictionary<int, int>();
            foreach (var r in NetstatRows())
            {
                if (r.State != "LISTENING" && r.State != "LISTEN") continue;
                int p = PortOf(r.Local);
                if (seenP.ContainsKey(p)) continue;
                string nm2 = pids.ContainsKey(r.Pid) ? (pids[r.Pid][0] ?? "") : "";
                // System / Idle 占用保留段是正常现象（那正是「被保留」的表现），不算风险
                if (nm2.Equals("System", StringComparison.OrdinalIgnoreCase) || nm2.Equals("Idle", StringComparison.OrdinalIgnoreCase) || r.Pid == 4) continue;
                foreach (var rg in ranges)
                    if (p >= rg[0] && p <= rg[1]) { seenP[p] = 1; hit += "  " + p + "（" + (nm2.Length > 0 ? nm2 : "?") + "）"; }
            }
            if (hit.Length == 0) Say("  [OK] 正在监听的端口没有一个落在保留段里");
            else { Say("  [风险] 有监听端口落在保留段（重启后可能绑不上）：" + hit); }
        }
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  4. 进程
    // ═════════════════════════════════════════════════════════════════
    static int SysProcs(string kw)
    {
        Head("进程  ·  按内存 Top20" + (string.IsNullOrEmpty(kw) ? " + DSH 相关" : " + 关键字[" + kw + "]"));
        var all = Wmi(null, "SELECT ProcessId,ParentProcessId,Name,CommandLine,WorkingSetSize,CreationDate FROM Win32_Process",
                      "ProcessId", "ParentProcessId", "Name", "CommandLine", "WorkingSetSize", "CreationDate");
        var rows = new List<string[]>();
        var parsed = new List<object[]>();
        foreach (var d in all)
        {
            int pid = 0, ppid = 0; long ws = 0;
            int.TryParse(d["ProcessId"], out pid);
            int.TryParse(d["ParentProcessId"], out ppid);
            long.TryParse(d["WorkingSetSize"], out ws);
            if (pid <= 0) continue;
            parsed.Add(new object[] { pid, ppid, d["Name"] ?? "", d["CommandLine"] ?? "", ws, d["CreationDate"] });
        }
        var top = parsed.OrderByDescending(x => (long)x[4]).Take(20).ToList();
        foreach (var x in top)
        {
            string cmd = (string)x[3];
            if (cmd != null && cmd.Length > 58) cmd = cmd.Substring(0, 58) + "…";
            rows.Add(new string[] { Fit(((int)x[0]).ToString(), 6), Fit(FmtSize((long)x[4]), 9), Fit((string)x[2], 22), cmd ?? "" });
        }
        Table(new string[] { "PID", "内存", "进程", "命令行" }, new int[] { 6, 9, 22, 58 }, rows);

        // DSH 相关
        var dshRows = new List<string[]>();
        foreach (var x in parsed)
        {
            string nm = (string)x[2], cmd = (string)x[3] ?? "";
            bool hit = nm.IndexOf("DeepSeek", StringComparison.OrdinalIgnoreCase) >= 0
                    || nm.IndexOf("dsh", StringComparison.OrdinalIgnoreCase) >= 0
                    || cmd.IndexOf("dsh", StringComparison.OrdinalIgnoreCase) >= 0
                    || cmd.IndexOf("deepseek", StringComparison.OrdinalIgnoreCase) >= 0;
            if (!string.IsNullOrEmpty(kw))
                hit = nm.IndexOf(kw, StringComparison.OrdinalIgnoreCase) >= 0 || cmd.IndexOf(kw, StringComparison.OrdinalIgnoreCase) >= 0;
            if (!hit) continue;
            string cc = cmd; if (cc.Length > 56) cc = cc.Substring(0, 56) + "…";
            DateTime? born = CimTime(x[5] as string);
            dshRows.Add(new string[] {
                Fit(((int)x[0]).ToString(), 6), Fit(((int)x[1]).ToString(), 6),
                Fit(nm, 20), Fit(FmtSize((long)x[4]), 9),
                born.HasValue ? born.Value.ToString("MM-dd HH:mm") : "", cc });
        }
        SayHead(string.IsNullOrEmpty(kw) ? "DSH / node 相关进程" : "匹配[" + kw + "]的进程");
        Table(new string[] { "PID", "父PID", "进程", "内存", "启动时间", "命令行" },
              new int[] { 6, 6, 20, 9, 11, 56 }, dshRows);
        if (dshRows.Count == 0) Say("  （没有匹配的进程 —— DSH 没在跑是正常态）");
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  5. 网络（代理三处对比是「命令行能连、程序不能连」的头号根因）
    // ═════════════════════════════════════════════════════════════════
    static int SysNet()
    {
        Head("网络  ·  代理三处 / DNS / 网关 / 对外监听");
        string envProxy = "";
        envProxy += "HTTP_PROXY=" + (Environment.GetEnvironmentVariable("HTTP_PROXY") ?? "—") + "  ";
        envProxy += "HTTPS_PROXY=" + (Environment.GetEnvironmentVariable("HTTPS_PROXY") ?? "—") + "  ";
        envProxy += "ALL_PROXY=" + (Environment.GetEnvironmentVariable("ALL_PROXY") ?? "—");
        SayHead("① 环境变量代理");
        Say("  " + envProxy);
        Say("  NO_PROXY=" + (Environment.GetEnvironmentVariable("NO_PROXY") ?? "—"));

        SayHead("② WinHTTP 代理（系统级）");
        try
        {
            string w = CaptureOut("netsh.exe", "winhttp show proxy");
            if (string.IsNullOrEmpty(w)) Say("  （netsh 无输出）");
            else foreach (var ln in w.Split('\n')) if (ln.Trim().Length > 0) Say("  " + ln.Trim());
        }
        catch (Exception ex) { Say("  查询失败: " + ex.Message); }

        SayHead("③ IE/系统设置里的代理（注册表）");
        try
        {
            using (var k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings"))
            {
                if (k != null)
                {
                    object en = k.GetValue("ProxyEnable");
                    object sv = k.GetValue("ProxyServer");
                    object au = k.GetValue("AutoConfigURL");
                    bool on = en != null && en.ToString() == "1";
                    KV("ProxyEnable", on ? "1（开着）" : "0（关）");
                    KV("ProxyServer", sv == null ? "—" : sv.ToString());
                    KV("AutoConfigURL", au == null ? "—" : au.ToString());
                    bool envOn = !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("HTTP_PROXY"));
                    if (on != envOn)
                        Say("  [不一致] 注册表代理=" + (on ? "开" : "关") + " 而环境变量代理=" + (envOn ? "开" : "关") + " —— 这正是「命令行能连、程序连不上」的典型根因");
                    else Say("  [一致] 注册表与环境变量开关相同");
                }
            }
        }
        catch (Exception ex) { Say("  读注册表失败: " + ex.Message); }

        SayHead("DNS / 网关");
        // WMI 把数组转字符串后很丑（只得到 System.String[]），这边统一走 PS 一次拿干净格式
        string psdns = RunPsScript("Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses.Count -gt 0 } | ForEach-Object { $_.InterfaceAlias + ' => ' + ($_.ServerAddresses -join ',') }\n"
            + "Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { 'IP ' + $_.InterfaceAlias + ' = ' + $_.IPAddress + '/' + $_.PrefixLength }");
        if (!string.IsNullOrEmpty(psdns)) foreach (var ln in psdns.Split('\n')) if (ln.Trim().Length > 0) Say("  " + ln.Trim());
        string psgw = RunPsScript("Get-NetRoute -DestinationPrefix '0.0.0.0/0' | ForEach-Object { $_.InterfaceAlias + ' 网关 ' + $_.NextHop + ' 度量 ' + $_.RouteMetric }");
        if (!string.IsNullOrEmpty(psgw)) foreach (var ln in psgw.Split('\n')) if (ln.Trim().Length > 0) Say("  " + ln.Trim());

        SayHead("对外监听（0.0.0.0 / ::）");
        var pids = PidMap();
        var rows = new List<string[]>();
        foreach (var r in NetstatRows())
        {
            if (r.State != "LISTENING" && r.State != "LISTEN") continue;
            if (!IsAllIfaces(r.Local)) continue;
            string nm = pids.ContainsKey(r.Pid) ? pids[r.Pid][0] : "?";
            string cmd = pids.ContainsKey(r.Pid) ? (pids[r.Pid][1] ?? "") : "";
            if (cmd.Length > 50) cmd = cmd.Substring(0, 50) + "…";
            rows.Add(new string[] { Fit(r.Proto, 4), Fit(r.Local, 22), Fit(nm, 16), Fit(r.Pid.ToString(), 6), cmd });
        }
        Table(new string[] { "协议", "地址", "进程", "PID", "命令行" }, new int[] { 4, 22, 16, 6, 50 }, rows);
        if (rows.Count == 0) Say("  （没有对外监听，干净）");
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  6. 启动项
    // ═════════════════════════════════════════════════════════════════
    static int SysStartup()
    {
        Head("启动项  ·  注册表 Run/RunOnce + 启动文件夹 + 非微软计划任务");
        var rows = new List<string[]>();
        string[][] keys = new string[][]
        {
            new string[] { "HKLM", @"SOFTWARE\Microsoft\Windows\CurrentVersion\Run" },
            new string[] { "HKLM", @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run" },
            new string[] { "HKCU", @"SOFTWARE\Microsoft\Windows\CurrentVersion\Run" },
            new string[] { "HKLM", @"SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce" },
            new string[] { "HKCU", @"SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce" }
        };
        foreach (var kk in keys)
        {
            try
            {
                using (var root = kk[0] == "HKLM" ? Microsoft.Win32.Registry.LocalMachine : Microsoft.Win32.Registry.CurrentUser)
                using (var k = root.OpenSubKey(kk[1]))
                {
                    if (k == null) continue;
                    foreach (var name in k.GetValueNames())
                    {
                        string v = "";
                        try { object o = k.GetValue(name); if (o != null) v = o.ToString(); } catch { }
                        rows.Add(new string[] { Fit(kk[0] + " " + (kk[1].Contains("RunOnce") ? "RunOnce" : "Run"), 12), Fit(name, 26), v });
                    }
                }
            }
            catch { }
        }
        string[] folders = new string[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.Startup),
            Environment.GetFolderPath(Environment.SpecialFolder.CommonStartup)
        };
        foreach (var f in folders)
        {
            try
            {
                if (!Directory.Exists(f)) continue;
                foreach (var fi in new DirectoryInfo(f).GetFiles())
                    if (!fi.Name.StartsWith("desktop.ini", StringComparison.OrdinalIgnoreCase))
                        rows.Add(new string[] { Fit("启动文件夹", 12), Fit(fi.Name, 26), fi.FullName });
            }
            catch { }
        }
        Table(new string[] { "位置", "名称", "命令 / 路径" }, new int[] { 12, 26, 64 }, rows);
        Say("  小计：" + rows.Count + " 条自启");

        SayHead("非微软计划任务（含上次结果码）");
        string ps = "Get-ScheduledTask | Where-Object { $_.Author -notlike '*Microsoft*' } | ForEach-Object { $i = $_ | Get-ScheduledTaskInfo; "
                  + "'{0}|{1}|{2}|{3}|{4}' -f $_.TaskName, $_.TaskPath, $_.State, $(if($i){('0x{0:X}' -f $i.LastTaskResult)}else{'?'}), $(if($i){$i.LastRunTime}else{''}) }";
        string outp = RunPsScript(ps);
        var tr = new List<string[]>();
        if (!string.IsNullOrEmpty(outp))
        {
            foreach (var ln in outp.Split('\n'))
            {
                string t = ln.Trim();
                if (t.Length == 0 || t.IndexOf('|') < 0) continue;
                var p = t.Split('|');
                if (p.Length < 4) continue;
                tr.Add(new string[] { Fit(p[0], 30), Fit(p[1], 20), Fit(p[2], 8), Fit(p[3], 8), p.Length > 4 ? p[4] : "" });
            }
        }
        Table(new string[] { "任务", "路径", "状态", "上次结果", "上次运行" }, new int[] { 30, 20, 8, 8, 20 }, tr);
        if (tr.Count == 0) Say("  （没有非微软计划任务，或 Get-ScheduledTask 不可用）");
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  7. 服务与驱动
    // ═════════════════════════════════════════════════════════════════
    static int SysSvc()
    {
        Head("服务  ·  运行中/自启的非微软服务 + 第三方驱动");
        var rows = new List<string[]>();
        foreach (var d in Wmi(null, "SELECT Name,DisplayName,State,StartMode,PathName FROM Win32_Service", "Name", "DisplayName", "State", "StartMode", "PathName"))
        {
            string path = d["PathName"] ?? "";
            string lp = path.ToLowerInvariant();
            bool ms = lp.Contains("\\windows\\system32") || lp.Contains("\\windows\\syswow64") || lp.Contains("\\windows\\servicing")
                      || lp.StartsWith("system32\\") || lp.StartsWith("syswow64\\") || lp.StartsWith("\\systemroot\\") || lp.Contains("\\systemroot\\");
            if (ms) continue;
            if (path.Length == 0) continue;
            rows.Add(new string[] { Fit(d["Name"], 26), Fit(d["State"], 8), Fit(d["StartMode"], 8), Fit(d["DisplayName"], 24), path });
        }
        rows = rows.OrderBy(r => r[0]).ToList();
        Table(new string[] { "服务名", "状态", "启动", "显示名", "路径" }, new int[] { 26, 8, 8, 24, 56 }, rows);
        Say("  小计：" + rows.Count + " 个非系统目录服务（系统目录已过滤）");

        SayHead("第三方驱动（非 windows\\system32\\drivers）");
        var dr = new List<string[]>();
        foreach (var d in Wmi(null, "SELECT Name,State,StartMode,PathName FROM Win32_SystemDriver", "Name", "State", "StartMode", "PathName"))
        {
            string path = (d["PathName"] ?? "").ToLowerInvariant();
            if (path.Contains("\\windows\\system32\\drivers\\") || path.StartsWith("system32\\drivers\\") || path.StartsWith("\\systemroot\\system32\\drivers\\")) continue;
            if (path.Length == 0) continue;
            dr.Add(new string[] { Fit(d["Name"], 26), Fit(d["State"], 8), Fit(d["StartMode"], 8), d["PathName"] });
        }
        Table(new string[] { "驱动名", "状态", "启动", "路径" }, new int[] { 26, 8, 8, 70 }, dr);
        if (dr.Count == 0) Say("  （没有非系统目录的驱动）");
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  8. 事件日志
    // ═════════════════════════════════════════════════════════════════
    static int SysEvt(string nArg)
    {
        int n = 20;
        if (!string.IsNullOrEmpty(nArg)) int.TryParse(nArg, out n);
        if (n <= 0 || n > 200) n = 20;
        Head("事件日志  ·  最近 " + n + " 条 Error/Critical（7 天内）");
        string ps = "Get-WinEvent -FilterHashtable @{LogName=@('System','Application');Level=@(1,2);StartTime=(Get-Date).AddDays(-7)} -MaxEvents " + n + " "
                  + "| ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.TimeCreated.ToString('MM-dd HH:mm:ss'), $_.ProviderName, $_.Id, ($_.Message -replace '\\s+',' ') }";
        string outp = RunPsScript(ps);
        var rows = new List<string[]>();
        if (!string.IsNullOrEmpty(outp))
        {
            foreach (var ln in outp.Split('\n'))
            {
                string t = ln.Trim();
                if (t.IndexOf('|') < 0) continue;
                var p = t.Split('|');
                if (p.Length < 3) continue;
                string msg = p.Length > 3 ? string.Join("|", p.Skip(3).ToArray()) : "";
                if (msg.Length > 62) msg = msg.Substring(0, 62) + "…";
                rows.Add(new string[] { Fit(p[0], 16), Fit(p[1], 30), Fit(p[2], 6), msg });
            }
        }
        Table(new string[] { "时间", "来源", "ID", "摘要" }, new int[] { 16, 30, 6, 62 }, rows);
        if (rows.Count == 0) Say("  （7 天内没有 Error/Critical，或事件日志服务不可用）");

        SayHead("关键事件：蓝屏 / 应用崩溃 / 非正常关机");
        string[][] checks = new string[][]
        {
            new string[] { "蓝屏 BugCheck", "Microsoft-Windows-WER-SystemErrorReporting", "1001" },
            new string[] { "应用崩溃", "Application Error", "1000" },
            new string[] { "非正常关机", "Microsoft-Windows-Kernel-Power", "41" }
        };
        foreach (var c in checks)
        {
            string q = "Get-WinEvent -FilterHashtable @{LogName=@('System','Application');ProviderName='" + c[1] + "';Id=" + c[2] + "} -MaxEvents 5 "
                     + "| ForEach-Object { '{0} {1}' -f $_.TimeCreated.ToString('MM-dd HH:mm'), ($_.Message -replace '\\s+',' ') }";
            string o = RunPsScript(q);
            var lines = new List<string>();
            if (!string.IsNullOrEmpty(o))
                foreach (var ln in o.Split('\n')) { string t = ln.Trim(); if (t.Length > 0) lines.Add(t); }
            KV(c[0], lines.Count + " 条");
            foreach (var t in lines)
                Say("    " + (t.Length > 96 ? t.Substring(0, 96) + "…" : t));
        }
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  9. 磁盘与大文件
    // ═════════════════════════════════════════════════════════════════
    static int SysDisk(string pathArg)
    {
        Head("磁盘  ·  卷容量" + (string.IsNullOrEmpty(pathArg) ? "（加大文件 Top15：sys disk <路径>）" : " + 大文件 Top15(" + pathArg + ")"));
        var rows = new List<string[]>();
        foreach (var d in DriveInfo.GetDrives())
        {
            if (!d.IsReady) continue;
            try
            {
                long free = d.TotalFreeSpace, total = d.TotalSize;
                int pct = total > 0 ? (int)(100.0 * free / total) : 0;
                rows.Add(new string[] { Fit(d.Name, 5), Fit(d.DriveFormat, 6), Fit(FmtSize(total), 10), Fit(FmtSize(free), 10), Fit(pct + "%", 6), Fit(d.VolumeLabel ?? "", 16), (100 - pct >= 90 ? "快满" : "") });
            }
            catch { }
        }
        Table(new string[] { "盘", "格式", "总容量", "空闲", "空闲率", "卷标", "提示" }, new int[] { 5, 6, 10, 10, 6, 16, 6 }, rows);

        if (string.IsNullOrEmpty(pathArg)) return 0;
        string root = pathArg.Trim('"');
        if (!Directory.Exists(root)) { Say("  [错] 目录不存在: " + root); return 2; }
        SayHead("大文件 Top15（递归，跳过系统目录，10 秒上限）");
        var files = new List<FileInfo>();
        var sw = Stopwatch.StartNew();
        var stack = new Stack<string>();
        stack.Push(root);
        int scanned = 0;
        while (stack.Count > 0 && sw.ElapsedMilliseconds < 10000)
        {
            string cur = stack.Pop();
            try
            {
                foreach (var f in new DirectoryInfo(cur).GetFiles())
                {
                    scanned++;
                    try { if (f.Length > 1048576L) files.Add(f); } catch { }
                }
                foreach (var sub in new DirectoryInfo(cur).GetDirectories())
                {
                    string nm = sub.Name.ToLowerInvariant();
                    if (nm == "$recycle.bin" || nm == "system volume information" || nm == "node_modules" || nm == ".git") continue;
                    stack.Push(sub.FullName);
                }
            }
            catch { }
        }
        foreach (var f in files.OrderByDescending(x => x.Length).Take(15))
            Say("  " + Fit(FmtSize(f.Length), 10) + " " + f.FullName);
        Say("  扫描 " + scanned + " 个文件 / 耗时 " + sw.ElapsedMilliseconds + " ms" + (sw.ElapsedMilliseconds >= 10000 ? "（到上限提前停）" : ""));
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  10. PATH 冲突与运行时版本
    // ═════════════════════════════════════════════════════════════════
    static int SysPath()
    {
        Head("PATH  ·  同名冲突 + 运行时版本矩阵");
        string path = Environment.GetEnvironmentVariable("PATH") ?? "";
        string[] dirs = path.Split(';');
        string[] exts = (Environment.GetEnvironmentVariable("PATHEXT") ?? ".EXE;.CMD;.BAT;.COM").Split(';');
        var map = new Dictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);
        int dirOk = 0;
        foreach (var d0 in dirs)
        {
            string d = d0.Trim().Trim('"');
            if (d.Length == 0) continue;
            if (!Directory.Exists(d)) continue;
            dirOk++;
            try
            {
                foreach (var e in exts)
                {
                    foreach (var f in Directory.GetFiles(d, "*" + e))
                    {
                        // 2026-12-05：key 用「文件名含扩展名」。早先只用不带扩展的名字，会把
                        // SyncAppvPublishingServer.exe 和同名 .vbs / .cmd 记成冲突（实测 30 组全是假冲突）。
                        // 真正抢位是「同名同扩展的两份 exe」。
                        string key = Path.GetFileName(f);
                        if (!map.ContainsKey(key)) map[key] = new List<string>();
                        map[key].Add(f);
                    }
                }
            }
            catch { }
        }
        var dup = map.Where(kv => kv.Value.Count > 1).OrderBy(kv => kv.Key).ToList();
        var rows = new List<string[]>();
        foreach (var kv in dup.Take(30))
        {
            rows.Add(new string[] { Fit(kv.Key, 24), Fit(kv.Value.Count.ToString(), 4), kv.Value[0] + (kv.Value.Count > 1 ? "   ← 生效的是这个" : "") });
            for (int i = 1; i < kv.Value.Count; i++) rows.Add(new string[] { "", "", "  影子: " + kv.Value[i] });
        }
        Table(new string[] { "同名命令", "份数", "路径（第一份生效）" }, new int[] { 24, 4, 70 }, rows);
        Say("  PATH 条目 " + dirs.Length + " 个 ｜ 实际存在 " + dirOk + " 个 ｜ 同名冲突 " + dup.Count + " 组");

        SayHead("运行时版本");
        // .NET Framework Release
        try
        {
            using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full"))
            {
                if (k != null)
                {
                    object r = k.GetValue("Release");
                    string rel = r == null ? "?" : r.ToString();
                    string name = "未知";
                    if (r != null)
                    {
                        int rv = 0; int.TryParse(rel, out rv);
                        if (rv >= 533320) name = "4.8.1+";
                        else if (rv >= 528040) name = "4.8";
                        else if (rv >= 461808) name = "4.7.2";
                        else if (rv >= 394802) name = "4.6.2";
                    }
                    KV(".NET Framework", name + "  (Release=" + rel + ")");
                }
            }
        }
        catch { }
        // 外部命令版本
        string[][] tools = new string[][]
        {
            new string[] { "Node", "node", "-v" },
            new string[] { "Python", "python", "--version" },
            new string[] { "Git", "git", "--version" },
            new string[] { "dotnet", "dotnet", "--version" },
            new string[] { "PowerShell", "powershell", "-NoProfile -Command $PSVersionTable.PSVersion.ToString()" },
            new string[] { "pwsh", "pwsh", "-NoProfile -Command $PSVersionTable.PSVersion.ToString()" },
            new string[] { "7z", "7z", "" },
            new string[] { "tar", "tar", "--version" }
        };
        foreach (var t in tools)
        {
            string full = WhereIs(t[1]);
            if (string.IsNullOrEmpty(full)) { KV(t[0], "未安装 / 不在 PATH"); continue; }
            string ver = "";
            try
            {
                var psi = new ProcessStartInfo(full, t[2])
                {
                    UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true
                };
                using (var p = Process.Start(psi))
                {
                    if (p != null)
                    {
                        string o = p.StandardOutput.ReadToEnd();
                        string e2 = p.StandardError.ReadToEnd();
                        p.WaitForExit(4000);
                        ver = (o.Length > 0 ? o : e2).Trim();
                        if (ver.IndexOf('\n') > 0) ver = ver.Split('\n')[0].Trim();
                    }
                }
            }
            catch (Exception ex) { ver = "运行失败: " + ex.Message; }
            if (ver.Length > 62) ver = ver.Substring(0, 62) + "…";
            KV(t[0], ver + "   ← " + full);
        }

        // git 全局 hooksPath：被 Codex / 别的 agent 设过之后，pnpm、lefthook、husky 会莫名其妙失败
        // 依据 dsh-toolkit dsh-doctor 第 7 项（DSH #139）；判据 = 有值就是风险，空才是常态
        SayHead("git 全局配置（会被别的 agent 改掉的那几项）");
        string gh = CaptureOut("git.exe", "config --global --get core.hooksPath");
        gh = (gh ?? "").Trim();
        if (gh.Length == 0) Say("  [OK] core.hooksPath 未设置（正常）");
        else Say("  [风险] core.hooksPath = " + gh + "  →  会让 pnpm/husky 钩子跑错地方，建议 git config --global --unset core.hooksPath");
        string proxy = (CaptureOut("git.exe", "config --global --get http.proxy") ?? "").Trim();
        if (proxy.Length > 0) Say("  http.proxy = " + proxy);
        string up = (CaptureOut("git.exe", "config --global --get user.name") ?? "").Trim();
        string ue = (CaptureOut("git.exe", "config --global --get user.email") ?? "").Trim();
        KV("git user", up + " <" + ue + ">");
        return 0;
    }

    static string WhereIs(string name)
    {
        try
        {
            string path = Environment.GetEnvironmentVariable("PATH") ?? "";
            foreach (var d0 in path.Split(';'))
            {
                string d = d0.Trim().Trim('"');
                if (d.Length == 0 || !Directory.Exists(d)) continue;
                foreach (var e in new string[] { ".exe", ".cmd", ".bat", "" })
                {
                    string f = Path.Combine(d, name + e);
                    if (File.Exists(f)) return f;
                }
            }
        }
        catch { }
        return null;
    }

    // ═════════════════════════════════════════════════════════════════
    //  11. 安全面
    // ═════════════════════════════════════════════════════════════════
    static int SysSec()
    {
        Head("安全面  ·  Defender / 防火墙 / UAC / 执行策略 / 对外监听");
        SayHead("Defender");
        string mp = RunPsScript("try { $s=Get-MpComputerStatus -ErrorAction Stop; '实时保护=' + $s.RealTimeProtectionEnabled + ' 防病毒=' + $s.AntivirusEnabled + ' 签名=' + $s.AntivirusSignatureVersion } catch { '不可查询: ' + $_.Exception.Message }");
        Say("  " + (string.IsNullOrEmpty(mp) ? "（无输出，可能未安装 Defender）" : mp.Trim()));
        string ex = RunPsScript("try { $p=Get-MpPreference -ErrorAction Stop; '排除路径=' + $p.ExclusionPath.Count + ' 排除进程=' + $p.ExclusionProcess.Count } catch { '不可查询' }");
        Say("  " + (string.IsNullOrEmpty(ex) ? "—" : ex.Trim()));
        SayHead("防火墙");
        string fw = CaptureOut("netsh.exe", "advfirewall show allprofiles state");
        if (!string.IsNullOrEmpty(fw)) foreach (var ln in fw.Split('\n')) { string t = ln.Trim(); if (t.Length > 0) Say("  " + t); }
        SayHead("UAC / 执行策略 / 本进程权限");
        try
        {
            using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"))
            {
                if (k != null)
                {
                    object lua = k.GetValue("EnableLUA");
                    object cs = k.GetValue("ConsentPromptBehaviorAdmin");
                    KV("UAC(EnableLUA)", lua == null ? "?" : lua.ToString());
                    KV("提权提示", cs == null ? "?" : cs.ToString());
                }
            }
        }
        catch { }
        // 执行策略直接读注册表（PS 的 Get-ExecutionPolicy -List 在多层 -File/-Command 嵌套下实测会返回空，
        // 而注册表这两个键才是权威值，零依赖、零转义）
        string ep = null;
        try
        {
            using (var k1 = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\PowerShell\1\ShellIds\Microsoft.PowerShell"))
                if (k1 != null) ep = "机器=" + (k1.GetValue("ExecutionPolicy") ?? "Undefined");
            using (var k2 = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"SOFTWARE\Microsoft\PowerShell\1\ShellIds\Microsoft.PowerShell"))
                if (k2 != null) ep += "  用户=" + (k2.GetValue("ExecutionPolicy") ?? "Undefined");
            using (var k3 = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Policies\Microsoft\Windows\PowerShell"))
                if (k3 != null && k3.GetValue("ExecutionPolicy") != null) ep += "  策略=" + k3.GetValue("ExecutionPolicy");
        }
        catch { }
        KV("执行策略", string.IsNullOrEmpty(ep) ? "—" : ep.Trim().Replace("\r\n", "  ").Replace("\n", "  "));
        bool admin = false;
        try
        {
            var id = System.Security.Principal.WindowsIdentity.GetCurrent();
            admin = new System.Security.Principal.WindowsPrincipal(id).IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
        }
        catch { }
        KV("本进程权限", admin ? "管理员" : "普通用户（部分项只能读，改不了）");
        SayHead("对外监听汇总（0.0.0.0 / :: 去重，标进程名）");
        var pids = PidMap();
        var seen = new Dictionary<string, bool>();
        int cnt = 0;
        foreach (var r in NetstatRows())
        {
            if (r.State != "LISTENING" && r.State != "LISTEN") continue;
            if (!IsAllIfaces(r.Local)) continue;
            // [::]:3400 与 0.0.0.0:3400 是同一敞口，按「端口|pid」去重
            string key = PortOf(r.Local) + "|" + r.Pid;
            if (seen.ContainsKey(key)) continue;
            seen[key] = true;
            string nm = pids.ContainsKey(r.Pid) ? pids[r.Pid][0] : "?";
            Say("  " + Fit(r.Local, 24) + Fit(nm, 24) + " pid " + r.Pid);
            cnt++;
        }
        Say("  小计：" + cnt + " 个对外监听（谁在听看 sys ports）");
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  12. DSH 现场（会话 / 插件 / 端口 / patch 体检）
    // ═════════════════════════════════════════════════════════════════
    static string DshRoot()
    {
        string h = Environment.GetEnvironmentVariable("DSH_HOME");
        if (!string.IsNullOrEmpty(h) && Directory.Exists(h)) return h;
        string u = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".dsh");
        return Directory.Exists(u) ? u : null;
    }

    static int DshLivePort()
    {
        try
        {
            foreach (var r in NetstatRows())
            {
                if (r.State != "LISTENING" && r.State != "LISTEN") continue;
                if (!IsLoopback(r.Local)) continue;
                int p = PortOf(r.Local);
                if (p <= 0) continue;
                if (ProbeDsh(p)) return p;
            }
        }
        catch { }
        return 0;
    }

    static int SysDsh()
    {
        Head("DSH 现场  ·  会话 / 插件 / 端口 / patch 体检（只读）");
        string home = DshRoot();
        if (home == null) { Say("  [缺] 找不到 ~/.dsh —— 这台机器没装 DSH，或 DSH_HOME 没设"); return 2; }

        SayHead("① 端口与进程");
        int port = 0;
        try { port = DetectPort(); } catch { }
        if (port <= 0) port = DshLivePort();
        KV("DSH 端口", port > 0 ? ("127.0.0.1:" + port + "（HTTP 401 探测命中）") : "未探测到（没在跑是正常态）");
        var pids = PidMap();
        int pc = 0, side = 0;
        var sides = new List<string>();
        foreach (var kv in pids)
        {
            string nm = kv.Value[0] ?? "", cmd = kv.Value[1] ?? "";
            // 分两级：①本体 = DeepSeek Harness.exe；②周边 = 它的 runtime 子进程/dsh.cmd（只报数，免得刷屏）
            bool body = nm.Equals("DeepSeek Harness.exe", StringComparison.OrdinalIgnoreCase);
            bool around = !body && (cmd.IndexOf("DeepSeek Harness.exe", StringComparison.OrdinalIgnoreCase) >= 0
                || cmd.IndexOf(".dsh\\resources\\runtime", StringComparison.OrdinalIgnoreCase) >= 0
                || cmd.IndexOf("dsh.cmd", StringComparison.OrdinalIgnoreCase) >= 0);
            if (!body && !around) continue;
            if (body) { Say("  pid " + Fit(kv.Key.ToString(), 7) + " " + Fit(nm, 22) + (cmd.Length > 60 ? cmd.Substring(0, 60) + "…" : cmd)); pc++; }
            else { side++; if (sides.Count < 3) sides.Add("pid " + kv.Key + " " + nm); }
        }
        KV("本体进程", pc + " 个");
        if (side > 0) Say("  周边子进程 " + side + " 个：" + string.Join("、", sides.ToArray()) + (side > 3 ? " …" : ""));
        // 端口归属：DSH 端口到底是谁在听，比进程清单本身更有用
        if (port > 0)
        {
            foreach (var r in NetstatRows())
            {
                if (PortOf(r.Local) != port) continue;
                if (r.State != "LISTENING" && r.State != "LISTEN") continue;
                string nm = pids.ContainsKey(r.Pid) ? pids[r.Pid][0] : "?";
                KV("端口归属", r.Local + "  ←  pid " + r.Pid + "  " + nm);
                break;
            }
        }

        SayHead("② 会话日志（多帧 zstd 只看大小分布，不解压）");
        string sess = Path.Combine(home, "sessions");
        if (Directory.Exists(sess))
        {
            var files = new List<FileInfo>();
            try
            {
                foreach (var f in Directory.GetFiles(sess, "session.v4.jsonl.zstd", SearchOption.AllDirectories))
                {
                    try { files.Add(new FileInfo(f)); } catch { }
                }
            }
            catch { }
            long tot = 0;
            foreach (var f in files) tot += f.Length;
            KV("会话数", files.Count + " 个");
            KV("总大小", FmtSize(tot));
            var top = files.OrderByDescending(f => f.Length).Take(8).ToList();
            var rows = new List<string[]>();
            foreach (var f in top)
            {
                string ws = f.Directory != null && f.Directory.Parent != null ? f.Directory.Parent.Name + "/" + f.Directory.Name : f.DirectoryName;
                if (ws.Length > 56) ws = "…" + ws.Substring(ws.Length - 55);
                rows.Add(new string[] { Fit(FmtSize(f.Length), 10), Fit(f.LastWriteTime.ToString("MM-dd HH:mm"), 12), ws });
            }
            Table(new string[] { "大小", "最后写入", "工作区/会话" }, new int[] { 10, 12, 56 }, rows);
        }
        else Say("  [缺] " + sess);

        SayHead("③ 插件与配置（patch 真解析，不是数行数）");
        string prof = Path.Combine(home, "profiles");
        string nodeExe = WhereIs("node.exe");
        if (nodeExe == null)
        {
            string[] cand = new string[] { @"D:\Dev\node\node.exe", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "nodejs", "node.exe") };
            foreach (var c in cand) if (File.Exists(c)) { nodeExe = c; break; }
        }
        if (!Directory.Exists(prof)) { Say("  [缺] " + prof); }
        else
        {
            foreach (var pd in Directory.GetDirectories(prof))
            {
                string pkg = Path.Combine(pd, "package.json");
                if (!File.Exists(pkg)) continue;
                string pname = Path.GetFileName(pd);
                string txt = "";
                try { txt = File.ReadAllText(pkg); } catch { }
                int deps = CountOccur(txt, "\": \"");
                Say("  ── profile " + pname + "   package.json " + new FileInfo(pkg).Length + " B（依赖 " + deps + " 条）");

                string patch = Path.Combine(pd, "cordis.patch.yml");
                if (!File.Exists(patch)) { Say("     （无 cordis.patch.yml）"); continue; }
                var fi = new FileInfo(patch);
                // 真解析：node + profile 自带 js-yaml + 自定义 !!js 标签
                string res = "";
                if (nodeExe != null)
                {
                    try { res = CaptureOut(nodeExe, "\"" + Extract(R_YAML) + "\" \"" + patch + "\""); }
                    catch (Exception ex) { res = "[执行失败] " + ex.Message; }
                }
                if (string.IsNullOrEmpty(res))
                {
                    Say("     cordis.patch.yml  " + fi.Length + " B / " + CountOccur(File.ReadAllText(patch), "\n- id:") + " 条 patch（node 不在，未做真解析）");
                    continue;
                }
                Say("     cordis.patch.yml  " + fi.Length + " B  ·  " + fi.LastWriteTime.ToString("MM-dd HH:mm"));
                foreach (var ln in res.Split('\n'))
                {
                    string t = ln.TrimEnd();
                    if (t.Length == 0 || t.StartsWith("__JSON__")) continue;
                    Say("  " + t);
                }
                // 判据：__JSON__ 里 ok==true 才算「下次启动不会因语法爆」
                string js = "";
                foreach (var ln in res.Split('\n')) if (ln.StartsWith("__JSON__")) js = ln;
                if (js.IndexOf("\"ok\":true") < 0)
                {
                    Say("     [红] patch 解析不过 → 下次启动会爆，先回滚 .bak");
                }
                int baks = 0;
                try { baks = Directory.GetFiles(pd, "cordis.patch.yml.bak-*").Length; } catch { }
                if (baks > 20) Say("     提示：该目录有 " + baks + " 个 .bak-* 历史备份（可清理）");
            }
        }

        SayHead("④ 关键路径");
        string[][] paths = new string[][]
        {
            new string[] { "sessions", Path.Combine(home, "sessions") },
            new string[] { "profiles", Path.Combine(home, "profiles") },
            new string[] { "skills", Path.Combine(home, "skills") },
            new string[] { "plugins", Path.Combine(home, "plugins") },
            new string[] { "prompt-custom.json", Path.Combine(home, "prompt-custom.json") },
            new string[] { "payload", Path.Combine(home, "payload") }
        };
        foreach (var p in paths)
        {
            bool isFile = p[1].EndsWith(".json");
            bool ok = isFile ? File.Exists(p[1]) : Directory.Exists(p[1]);
            string extra = "";
            if (ok)
            {
                try
                {
                    if (isFile) extra = new FileInfo(p[1]).Length + " B";
                    else extra = Directory.GetFileSystemEntries(p[1]).Length + " 项";
                }
                catch { }
            }
            Say("  " + (ok ? "[有]" : "[缺]") + " " + Fit(p[0], 20) + extra + (ok ? "" : "  " + p[1]));
        }

        // ── ⑤ 配置体检：三条「看着没事、下次启动才爆」的判据 ──
        // 依据 dsh-toolkit 的 guardian（DSH #649/#1719）：工作区非 ASCII 路径会截断、
        // DSH_HOME 不可写会让会话建不起来、盘满会让解压/写日志失败。
        SayHead("⑤ 配置体检（这三条是「现在没事、出事很难查」）");
        int risk = 0;

        // 5.1 工作区路径字符
        string wsPath = Ws ?? "";
        bool ascii = true;
        foreach (char ch in wsPath) if (ch < 0x20 || ch > 0x7E) { ascii = false; break; }
        if (wsPath.Length == 0) Say("  [—] 工作区路径 未探测到（sys 从桌面跑时拿不到会话工作区）");
        else if (ascii) KV("工作区路径字符", "纯 ASCII  " + wsPath);
        else
        {
            Say("  [风险] 工作区路径含非 ASCII：" + wsPath);
            Say("         DSH 的中文路径截断（Discussions #107 家族 17 帖）未修；换纯英文目录可绕开");
            risk++;
        }

        // 5.2 DSH_HOME 可写
        bool wok = CanWrite(home);
        if (wok) KV("DSH_HOME 可写", "是  " + home);
        else { Say("  [风险] DSH_HOME 不可写：" + home + "（会话/日志建不起来）"); risk++; }

        // 5.3 所在盘余量
        try
        {
            var di = new DriveInfo(Path.GetPathRoot(home));
            long freeGB = di.AvailableFreeSpace / (1024L * 1024 * 1024);
            if (freeGB < 2) { Say("  [风险] " + di.Name + " 只剩 " + freeGB + " GB（<2GB 会让写日志/解压失败）"); risk++; }
            else KV(di.Name + " 余量", freeGB + " GB");
        }
        catch { }

        Say();
        Say(risk == 0 ? "  结论：配置面没有发现结构性风险" : "  结论：" + risk + " 项配置风险，见上（每一项都带成因）");
        return 0;
    }

    static int CountOccur(string s, string needle)
    {
        if (string.IsNullOrEmpty(s) || string.IsNullOrEmpty(needle)) return 0;
        int n = 0, i = 0;
        while ((i = s.IndexOf(needle, i, StringComparison.Ordinal)) >= 0) { n++; i += needle.Length; }
        return n;
    }

    // ═════════════════════════════════════════════════════════════════
    //  12.5 会话体检（多帧 zstd 真解，看「这个会话是怎么长成肥肉的」）
    // ═════════════════════════════════════════════════════════════════
    static int SysSess(string arg)
    {
        Head("会话体检  ·  多帧 zstd 切帧解析（U用户 A助手 T工具 压压缩 重重试）");
        string home = DshRoot();
        if (home == null) { Say("  [缺] 找不到 ~/.dsh —— 没装 DSH 或 DSH_HOME 没设"); return 2; }
        string sess = Path.Combine(home, "sessions");
        if (!Directory.Exists(sess)) { Say("  [缺] " + sess); return 2; }

        int n = 8; bool all = false;
        if (!string.IsNullOrEmpty(arg))
        {
            if (arg.Equals("all", StringComparison.OrdinalIgnoreCase) || arg == "全") all = true;
            else if (!int.TryParse(arg, out n)) n = 8;
        }
        if (n <= 0) n = 8;

        var infos = new List<FileInfo>();
        try
        {
            foreach (var f in Directory.GetFiles(sess, "session.v4.jsonl.zstd", SearchOption.AllDirectories))
            {
                try { var fi = new FileInfo(f); if (fi.Length > 2048) infos.Add(fi); } catch { }
            }
        }
        catch { }
        if (infos.Count == 0) { Say("  没有找到会话日志"); return 0; }

        List<FileInfo> picked;
        string scope;
        if (all)
        {
            // 全量会撑爆命令行参数（1169 个路径 ≈ 100KB），按体积取前 40 个就是「最肥的那些」
            picked = infos.OrderByDescending(x => x.Length).Take(40).ToList();
            scope = "全量模式：共 " + infos.Count + " 个会话，按体积取前 " + picked.Count + " 个（最肥的）";
        }
        else
        {
            if (n > 40) n = 40;
            picked = infos.OrderByDescending(x => x.LastWriteTime).Take(n).ToList();
            scope = "最近 " + picked.Count + " 个（总 " + infos.Count + " 个会话 / " + FmtSize(infos.Sum(x => x.Length)) + "）";
        }
        KV("扫描范围", scope);

        string nodeExe = WhereIs("node.exe");
        if (nodeExe == null) { Say("  [缺] 找不到 node.exe —— 解 zstd 需要 node（DSH 自带的也算，把它加进 PATH）"); return 2; }
        string js = Extract(R_SESS);

        var args = new StringBuilder();
        foreach (var fi in picked) args.Append(" \"").Append(fi.FullName).Append('"');

        SayHead("会话明细（大小 / 帧数 / U 用户 / A 助手 / T 工具 / 压 压缩 / 重 重试 / 时长）");
        string res = "";
        try { res = CaptureOut(nodeExe, "\"" + js + "\"" + args.ToString()); }
        catch (Exception e) { Say("  [执行失败] " + e.Message); return 2; }
        if (string.IsNullOrEmpty(res)) { Say("  [无输出] 会话文件都读不了？"); return 2; }

        string json = "";
        foreach (var ln in res.Split('\n'))
        {
            string t = ln.TrimEnd();
            if (t.Length == 0) continue;
            if (t.StartsWith("__JSON__")) { json = t; continue; }
            Say(t);
        }
        if (json.Length > 0)
        {
            // 只取几个能直接当判据的数字，不引 JSON 库
            Say();
            KV("结论", "会话越大、压缩越多，单次回复越慢；压缩 >300 次的会话建议拆新的");
        }
        return 0;
    }

    // ═════════════════════════════════════════════════════════════════════
    //  12.6 模型花费（assistant/message 的 usage 累加，按模型/按天）
    // ═════════════════════════════════════════════════════════════════════
    static int SysLlm(string arg)
    {
        Head("模型花费  ·  从会话日志的 usage 字段累加（价格表可覆盖）");
        string home = DshRoot();
        if (home == null) { Say("  [缺] 找不到 ~/.dsh —— 没装 DSH 或 DSH_HOME 没设"); return 2; }
        string sess = Path.Combine(home, "sessions");
        if (!Directory.Exists(sess)) { Say("  [缺] " + sess); return 2; }

        int n = 12; bool all = false;
        if (!string.IsNullOrEmpty(arg))
        {
            if (arg.Equals("all", StringComparison.OrdinalIgnoreCase) || arg == "全") all = true;
            else if (!int.TryParse(arg, out n)) n = 12;
        }
        if (n <= 0) n = 12;

        var infos = new List<FileInfo>();
        try
        {
            foreach (var f in Directory.GetFiles(sess, "session.v4.jsonl.zstd", SearchOption.AllDirectories))
            {
                try { var fi = new FileInfo(f); if (fi.Length > 2048) infos.Add(fi); } catch { }
            }
        }
        catch { }
        if (infos.Count == 0) { Say("  没有找到会话日志"); return 0; }

        List<FileInfo> picked;
        string scope;
        if (all)
        {
            picked = infos.OrderByDescending(x => x.Length).Take(40).ToList();
            scope = "全量模式：共 " + infos.Count + " 个会话，按体积取前 " + picked.Count + " 个（最肥的）";
        }
        else
        {
            if (n > 40) n = 40;
            picked = infos.OrderByDescending(x => x.LastWriteTime).Take(n).ToList();
            scope = "最近 " + picked.Count + " 个（总 " + infos.Count + " 个会话 / " + FmtSize(infos.Sum(x => x.Length)) + "）";
        }
        KV("扫描范围", scope);

        string nodeExe = WhereIs("node.exe");
        if (nodeExe == null) { Say("  [缺] 找不到 node.exe —— 解 zstd 需要 node"); return 2; }
        string js = Extract(R_LLM);
        if (js == null || !File.Exists(js)) { Say("  [缺] 内嵌资源 " + R_LLM + " 释放失败"); return 2; }

        // 有自定义价格表就用它（不内置假价格，内置表已标注来源）
        string priceArg = "";
        string pj = Path.Combine(ScriptDir(), "Pricing.json");
        if (File.Exists(pj)) priceArg = " --price \"" + pj + "\"";
        else KV("价格表", "内置参考表（dsh-toolkit 口径，非官方账单）；自备 " + pj + " 可覆盖");

        var args = new StringBuilder();
        foreach (var fi in picked) args.Append(" \"").Append(fi.FullName).Append('"');

        string res = "";
        try { res = CaptureOut(nodeExe, "\"" + js + "\"" + priceArg + args.ToString()); }
        catch (Exception e) { Say("  [执行失败] " + e.Message); return 2; }
        if (string.IsNullOrEmpty(res)) { Say("  [无输出] 会话文件都读不了？"); return 2; }

        string json = "";
        foreach (var ln in res.Split('\n'))
        {
            string t = ln.TrimEnd();
            if (t.Length == 0) continue;
            if (t.StartsWith("__JSON__")) { json = t; continue; }
            Say(t);
        }

        if (json.Length > 0)
        {
            long tc = JsonNum(json, "\"calls\":");
            long ti = JsonNum(json, "\"in\":");
            long to = JsonNum(json, "\"out\":");
            long tr = JsonNum(json, "\"cacheRead\":");
            Say();
            KV("判据", "缓存命中 < 50% 说明前缀不稳定（每轮都在重传全文），查 system prompt / 插件注入是否频繁变动");
            KV("四数", "调用 " + tc + " / 输入 " + ti + " / 输出 " + to + " / 缓存读 " + tr);
        }
        return 0;
    }

    // 从 JSON 文本里取第一个 "key":数字（不引 JSON 库，够用）
    static long JsonNum(string json, string key)
    {
        int i = json.IndexOf(key, StringComparison.Ordinal);
        if (i < 0) return 0;
        i += key.Length;
        long v = 0; bool any = false;
        while (i < json.Length && json[i] >= '0' && json[i] <= '9') { v = v * 10 + (json[i] - '0'); i++; any = true; }
        return any ? v : 0;
    }

    // ═════════════════════════════════════════════════════════════════════
    //  12.7 脚本溯源（内嵌资源 vs 源文件，sha256 逐个比）
    // ═════════════════════════════════════════════════════════════════════
    static string Sha256Of(string file)
    {
        try
        {
            using (var fs = File.OpenRead(file))
            using (var sha = SHA256.Create())
            {
                byte[] h = sha.ComputeHash(fs);
                var sb = new StringBuilder(h.Length * 2);
                for (int i = 0; i < h.Length; i++) sb.Append(h[i].ToString("X2"));
                return sb.ToString();
            }
        }
        catch { return null; }
    }

    static int SysScriptSrc(string srcArg)
    {
        Head("脚本溯源  ·  内嵌资源 vs 源文件（你跑的是哪一版）");
        string src = string.IsNullOrEmpty(srcArg) ? Environment.CurrentDirectory : srcArg;
        bool hasSrc = Directory.Exists(src);
        KV("源目录", hasSrc ? src : src + "（不存在，只列内嵌 sha256）");

        string[] names = new string[]
        {
            "dsh-recover.ps1", "dsh-guard.ps1", "check-r1.ps1", "R1守护.ps1", "备份恢复.ps1",
            "AI接入.ps1", "ModelCtl.ps1", "FrameworkSwap.ps1", "AttackFaceIso.ps1", "JailGuard.ps1",
            "BreakRunner.ps1", "CirclePlan.ps1", "HotReload.ps1", "AdminPass.ps1", "AdminHold.ps1",
            "ABCheck.ps1", "RestartGuard.ps1", "Diagnose.ps1", "ClearPlugins.ps1",
            "YamlCheck.js", "SessionCheck.js", "LlmCost.js"
        };

        SayHead("资源名 / 内嵌字节 / 内嵌sha256前16 / 源文件 / 一致性");
        int same = 0, diff = 0, noSrc = 0, bad = 0;
        var rows = new List<string[]>();
        foreach (var nm in names)
        {
            string ex = Extract(nm);
            string eh = (ex != null && File.Exists(ex)) ? Sha256Of(ex) : null;
            long eb = 0;
            try { if (ex != null && File.Exists(ex)) eb = new FileInfo(ex).Length; } catch { }

            // 源文件可能在根目录（19 个 ps1），也可能在 tools\ 下（3 个 js）
            string srcFile = Path.Combine(src, nm);
            if (!File.Exists(srcFile)) srcFile = Path.Combine(Path.Combine(src, "tools"), nm);
            bool srcOk = hasSrc && File.Exists(srcFile);
            string mark, sh = "—";
            if (eh == null) { mark = "[红] 释放失败"; bad++; }
            else if (!srcOk) { mark = "—（无源）"; noSrc++; }
            else
            {
                string sh2 = Sha256Of(srcFile);
                sh = sh2 == null ? "—" : sh2.Substring(0, 16);
                if (sh2 == eh) { mark = "[OK] 一致"; same++; }
                else { mark = "[红] 不一致"; diff++; }
            }
            rows.Add(new string[] {
                nm,
                eb.ToString(),
                eh == null ? "—" : eh.Substring(0, 16),
                srcOk ? new FileInfo(srcFile).Length.ToString() : "—",
                sh,
                mark
            });
        }
        Table(new string[] { "资源", "内嵌B", "内嵌sha16", "源B", "源sha16", "判定" },
              new int[] { 22, 9, 18, 9, 18, 14 }, rows);

        Say();
        KV("合计", names.Length + " 个资源：一致 " + same + " / 不一致 " + diff + " / 无源 " + noSrc + " / 释放失败 " + bad);
        if (diff > 0) KV("处置", "有 [红] 不一致 → 说明 exe 里跑的不是当前源，重新 build 再 Deploy");
        else if (bad > 0) KV("处置", "释放失败 → 检查 DSH_TOOLS_RUN 目录权限 / 杀软拦截");
        else KV("结论", "内嵌资源与源文件逐字节一致，跑的就是源里的那一版");
        return (diff > 0 || bad > 0) ? 2 : 0;
    }

    // ═════════════════════════════════════════════════════════════════
    //  13. 全跑 + 报告落盘
    // ═════════════════════════════════════════════════════════════════
    static int SysAll()
    {
        SB.Length = 0;
        Fix();
        Say("dsh-tools.exe 系统体检报告  " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"));
        Say("主机 " + Environment.MachineName + " / 用户 " + Environment.UserName + " / 进程位数 " + (Environment.Is64BitProcess ? "64" : "32"));
        int rc = 0;
        try { SysInfo(); } catch (Exception e) { Say("[sys info 失败] " + e.Message); rc = 2; }
        try { SysPorts(false); } catch (Exception e) { Say("[sys ports 失败] " + e.Message); rc = 2; }
        try { SysProcs(""); } catch (Exception e) { Say("[sys procs 失败] " + e.Message); rc = 2; }
        try { SysNet(); } catch (Exception e) { Say("[sys net 失败] " + e.Message); rc = 2; }
        try { SysStartup(); } catch (Exception e) { Say("[sys startup 失败] " + e.Message); rc = 2; }
        try { SysSvc(); } catch (Exception e) { Say("[sys svc 失败] " + e.Message); rc = 2; }
        try { SysEvt("20"); } catch (Exception e) { Say("[sys evt 失败] " + e.Message); rc = 2; }
        try { SysDisk(""); } catch (Exception e) { Say("[sys disk 失败] " + e.Message); rc = 2; }
        try { SysPath(); } catch (Exception e) { Say("[sys path 失败] " + e.Message); rc = 2; }
        try { SysSec(); } catch (Exception e) { Say("[sys sec 失败] " + e.Message); rc = 2; }
        try { SysDsh(); } catch (Exception e) { Say("[sys dsh 失败] " + e.Message); rc = 2; }
        try { SysSess("6"); } catch (Exception e) { Say("[sys sess 失败] " + e.Message); rc = 2; }
        try { SysLlm("6"); } catch (Exception e) { Say("[sys llm 失败] " + e.Message); rc = 2; }

        string dir = ScriptDir();
        string outFile = Path.Combine(dir, "sysreport-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".txt");
        try
        {
            Directory.CreateDirectory(dir);
            File.WriteAllText(outFile, SB.ToString(), new UTF8Encoding(true));
            Say();
            Say("报告已写: " + outFile);
            Say("字节 " + new FileInfo(outFile).Length + " B");
        }
        catch (Exception e)
        {
            Say();
            Say("[写报告失败] " + e.Message);
            rc = 2;
        }
        return rc;
    }
}
