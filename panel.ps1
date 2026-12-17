#requires -version 5.1
<#
    ToolsPanel —— 零常驻的磁贴式工具启动器
    纯 PowerShell + WPF，不安装任何依赖，关掉即释放全部资源。

    配置：同目录 config.json（首次运行自动生成）
    启动：launch.vbs（无窗口）或直接 powershell -File panel.ps1
    参数：-ClearCache  清空图标缓存（换了快捷方式图标后跑一次）

    注意：本文件必须保存为「UTF-8 带 BOM」。Windows PowerShell 5.1 会把
    无 BOM 的 .ps1 当 GBK 读，中文字符串会整片乱码、语法直接报错。
#>

param(
    [switch]$ClearCache
)

Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase,System.Drawing

$ErrorActionPreference = 'Stop'

$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
# 打包成 exe 后脚本被解到临时运行目录，配置必须留在 exe 旁边：
# 设了 TOOLSPANEL_HOME 就以它为准；直接跑脚本时该变量为空，行为与原来一致。
$configRoot = if ($env:TOOLSPANEL_HOME) { $env:TOOLSPANEL_HOME } else { $here }
$cfgPath = Join-Path $configRoot 'config.json'
$script:version = '1.14.0'
# 脚本自己的路径：提权重启时要按原样再拉一遍（exe 里跑时 $PSCommandPath 指向释放出来的 runtime\panel.ps1）
$script:selfPath = $PSCommandPath
# 保存后自动重启时置 true，避免关窗回调把「正在退出」误当成用户拖过窗口
$script:restarting = $false

# 单实例：双击两次不该并排两个胶囊。抢不到锁说明已经有一份在跑，
# 这一份直接退场；真正要看界面就点托盘图标或按热键。
$script:single = New-Object System.Threading.Mutex($false, 'Local\ToolsPanelSingleInstance')
if (-not $script:single.WaitOne(0)) {
    exit
}

# ---------------------------------------------------------------- 默认配置

function New-DefaultConfig {
    return [ordered]@{
        title       = '工具面板'
        toolsRoot   = '%USERPROFILE%\Desktop\Tools'
        hint        = '搜索…'
        footer      = '输入筛选 · 单击启动 · Esc 关闭'
        extensions  = @('.lnk', '.url', '.ps1', '.exe')
        hideEmpty   = $true
        # 图标磁盘缓存。实测在本机（SSD 缓存目录）收益只有几十毫秒，却让首次启动
        # 多出近一秒的写盘时间，所以默认关闭。工具特别多、盘又慢时可以打开试试。
        iconCache   = $false
        # left/top 留空＝每次居中；拖动过窗口后会把位置记进来，下次原样打开。
        window      = [ordered]@{ width = 880; height = 646; cornerRadius = 18; maxScreenRatio = 0.92; left = $null; top = $null }
        # 启动一个工具后是否顺手收掉面板。磁贴启动器的常规做法是收起，但连开几个时可以留 false。
        closeOnLaunch = $false
        # 直接丢在工具根目录下（没进任何子文件夹）的工具，归到这一组显示
        ungrouped   = '未分组'
        # 功能开关。每一项都能单独关掉，关掉就等于这个功能不存在：
        # 只留工具面板本体、其余全关，它就只是一个普通的磁贴启动器。
        features    = [ordered]@{
            autohide  = $true    # 屏幕边缘自动隐藏：鼠标离开后沉到屏幕外，只留一条边
            clock     = $true    # 收起态在胶囊上显示时间
            hotkey    = $true    # 全局热键
            autostart = $false   # 开机自启（写 HKCU\...\Run）
            winkey    = $true    # Win 键伴生：按一下 Win，面板贴到开始菜单右边一起出现
            monitor   = $true    # 胶囊上显示 CPU / 内存占用
            sysswitch = $true    # 系统切换：整套桌面外观在 Win11/10/8.1/7/XP 之间换，换前留底
            boost     = $true    # 电脑加速：内存压过阈值时回收各进程工作集，不用手动点
        }
        # 电脑加速：只有内存真的高了才动手，动完留一段冷却，避免在两三 G 之间来回抖。
        # threshold 是百分比，cooldownSec 是两次加速之间的最短间隔。
        boost       = [ordered]@{ threshold = 85; cooldownSec = 300 }
        # 自动清理：在「电脑加速」之上补两层——定时触发，以及清理档位。
        # enabled 默认开、且继承原来的"过 85% 就清一次"行为，升级后手感不变。
        # intervalMin 到点就清（0 = 不定时，默认）；threshold 是内存百分比（0 = 只按时间）。
        # 两个都填就是「到点也清、过线也清」，谁先到算谁。
        # level 三档：light 只回收工作集（免管理权）；medium 再清低优先待机列表；
        # heavy 再加已修改页与文件缓存。后两档要管理员，普通账户自动降级成 light。
        # logKeep 是清理历史保留条数，写进同目录的 memclean.json。
        autoclean   = [ordered]@{ enabled = $true; intervalMin = 0; threshold = 85; cooldownSec = 300; level = 'light'; logKeep = 200 }
        # 胶囊停哪儿。mode = float 是可拖的悬浮条（默认）；taskbar 贴任务栏内侧。
        # anchor 只在 taskbar 模式生效：center 居中、right 靠右（时钟那边）。
        # offset 是和任务栏之间留的空隙。
        dock        = [ordered]@{ mode = 'float'; anchor = 'center'; offset = 8 }
        # 阈值提醒：某项压过阈值时胶囊转红并亮一个感叹号，回落到阈值以下 5 个点才复位
        # （滞回，不然在阈值上下来回抖会闪个不停）。netKB 填 0 表示不提醒网速。
        warn        = [ordered]@{ cpu = 90; mem = 90; temp = 85; netKB = 0; cooldownSec = 300 }
        # Win 键伴生：开始菜单宽度、和面板之间留的缝、开始菜单之外再给面板留多少边
        winmode     = [ordered]@{ menuWidth = 640; gap = 16; margin = 24 }
        # 系统监视的采样间隔（毫秒）。太快没意义，太慢跳动明显。
        monitor     = [ordered]@{ interval = 3000 }
        # 自动隐藏的细项：探出后停留多久开始下沉、沉下去露多宽、顶部多高算"碰到边"
        peek        = [ordered]@{ delay = 900; reveal = 6; hotzone = 10 }
        tile        = [ordered]@{ width = 96; height = 104; icon = 34; radius = 11 }
        theme       = [ordered]@{
            background  = '#131317'
            border      = '#2A2A36'
            card        = '#1B1B22'
            cardHover   = '#262631'
            cardBorder  = '#212129'
            cardBorderHover = '#34344A'
            text        = '#DDDDE6'
            muted       = '#7B7B8A'
            faint       = '#43434F'
            input       = '#1C1C23'
            scrollbar   = '#3A3A46'
            accent      = '#4C8DFF'
            danger      = '#FF5C5C'
        }
        groups      = @(
            [ordered]@{ name = 'System';   color = '#4C8DFF' }
            [ordered]@{ name = 'Dev';      color = '#8C6BFF' }
            [ordered]@{ name = 'Media';    color = '#FF8A3D' }
            [ordered]@{ name = 'Network';  color = '#2FD4A0' }
            [ordered]@{ name = 'AI';       color = '#FF5C8A' }
        )
        # 显示名与组内顺序的自定义结果，由面板内的「自定义」页写回
        names       = @{}
        order       = @{}
    }
}

if (-not (Test-Path -LiteralPath $cfgPath)) {
    $json = (New-DefaultConfig) | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($cfgPath, $json, (New-Object Text.UTF8Encoding $false))
}

try {
    $cfg = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
} catch {
    # 配置文件写坏了不能让程序一声不响地退出，必须告诉用户是哪一行的问题。
    $msg = "config.json 无法解析。`n`n" + $_.Exception.Message + "`n`n文件位置：`n$cfgPath"
    [void][System.Windows.MessageBox]::Show($msg, '工具面板', 'OK', 'Error')
    exit 1
}

# ---------------------------------------------------------------- 诊断日志
# 设置环境变量 TP_DEBUG=1 后运行，会在同目录生成 panel.log，记录各阶段耗时。
$script:logPath = Join-Path $configRoot 'panel.log'
$script:sw = [Diagnostics.Stopwatch]::StartNew()
function Write-Trace([string]$msg) {
    if ($env:TP_DEBUG) {
        Add-Content -LiteralPath $script:logPath -Value ('{0,6}ms  {1}' -f $script:sw.ElapsedMilliseconds, $msg) -Encoding UTF8
    }
}
if ($env:TP_DEBUG -and (Test-Path -LiteralPath $script:logPath)) {
    Remove-Item -LiteralPath $script:logPath -Force
}
Write-Trace 'config loaded'

# 兼容旧配置：递归补齐缺失字段（顶层 + window/tile/theme 等嵌套对象）
$def = New-DefaultConfig
function Complete-Config($target, $default) {
    foreach ($k in $default.Keys) {
        $dv = $default[$k]
        $tv = $target.$k
        if ($null -eq $tv) {
            $target | Add-Member -NotePropertyName $k -NotePropertyValue $dv -Force
        } elseif ($dv -is [System.Collections.IDictionary] -and $tv -is [System.Management.Automation.PSCustomObject]) {
            Complete-Config $tv $dv
        }
    }
}
Complete-Config $cfg $def

# ---------------------------------------------------------------- 环境准备

$root = [Environment]::ExpandEnvironmentVariables([string]$cfg.toolsRoot)
$exts = @($cfg.extensions)
$theme = $cfg.theme
$tileCfg = $cfg.tile
$winCfg = $cfg.window

# 功能开关。老配置里没有 features 段时按默认值走，不会因为缺字段就少一块功能。
function Get-Feat([string]$name, [bool]$fallback = $true) {
    if ($null -eq $cfg.features) { return $fallback }
    $prop = $cfg.features.PSObject.Properties[$name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $fallback }
    return [bool]$prop.Value
}
$script:featAutohide  = Get-Feat 'autohide'  $true
$script:featClock     = Get-Feat 'clock'     $true
$script:featHotkey    = Get-Feat 'hotkey'    $true
$script:featAutostart = Get-Feat 'autostart' $false
$script:featWinkey    = Get-Feat 'winkey'    $true
$script:featMonitor   = Get-Feat 'monitor'   $true
$script:featSysswitch = Get-Feat 'sysswitch' $true
$script:featBoost     = Get-Feat 'boost'     $true
# 网速是独立一档：只想要 CPU/内存的人不该被迫看两个一直在跳的数字
$script:featNet       = Get-Feat 'net'       $true
# 温度也是独立一档：有人只要占用率，不想看到一个跟着 CPU 负载乱跳的度数
$script:featTherm     = Get-Feat 'therm'     $true

$winmCfg = $cfg.winmode
if ($null -eq $winmCfg) { $winmCfg = [pscustomobject]@{ menuWidth = 640; gap = 16; margin = 24 } }
$script:menuWidth  = [int]$winmCfg.menuWidth
$script:menuGap    = [int]$winmCfg.gap
$script:menuMargin = [int]$winmCfg.margin

$monCfg = $cfg.monitor
if ($null -eq $monCfg) { $monCfg = [pscustomobject]@{ interval = 3000 } }
$script:monInterval = [int]$monCfg.interval

$boostCfg = $cfg.boost
if ($null -eq $boostCfg) { $boostCfg = [pscustomobject]@{ threshold = 85; cooldownSec = 300 } }
$script:boostThreshold = [Math]::Max(50, [Math]::Min(98, [int]$boostCfg.threshold))
$script:boostCooldown  = [Math]::Max(30, [int]$boostCfg.cooldownSec)

# ---- 自动清理策略 ----
# 旧配置没有 autoclean 段时 Complete-Config 会补默认值，所以这里只做 clamp。
$autoCfg = $cfg.autoclean
if ($null -eq $autoCfg) { $autoCfg = [pscustomobject]@{ enabled = $true; intervalMin = 0; threshold = 85; cooldownSec = 300; level = 'light'; logKeep = 200 } }
$script:autoEnabled    = [bool]$autoCfg.enabled
# 间隔 0 表示不定时；给个下限 1 分钟，免得填 0.5 之类被取整成 0 后行为不明
$script:autoIntervalMin = [Math]::Max(0, [Math]::Min(1440, [int]$autoCfg.intervalMin))
# 阈值 0 表示只按时间；非 0 时夹到 50-98，跟手动加速同一套区间
$script:autoThreshold  = if ([int]$autoCfg.threshold -le 0) { 0 } else { [Math]::Max(50, [Math]::Min(98, [int]$autoCfg.threshold)) }
$script:autoCooldown   = [Math]::Max(30, [int]$autoCfg.cooldownSec)
$script:autoLevel      = [string]$autoCfg.level
if (@('light', 'medium', 'heavy') -notcontains $script:autoLevel) { $script:autoLevel = 'light' }
$script:autoLogKeep    = [Math]::Max(20, [Math]::Min(2000, [int]$autoCfg.logKeep))
# 上次自动清理的时间。初值取启动时刻：否则一开机内存本来就高，会立刻清一次，
# 而那时系统正在预读，清了马上又被填满，纯属白折腾。
$script:autoLast       = Get-Date
$script:autoWhy        = ''

# ---- 胶囊停靠 ----
$dockCfg = $cfg.dock
if ($null -eq $dockCfg) { $dockCfg = [pscustomobject]@{ mode = 'float'; anchor = 'center'; offset = 8 } }
$script:dockMode   = [string]$dockCfg.mode
if (@('float', 'taskbar') -notcontains $script:dockMode) { $script:dockMode = 'float' }
$script:dockAnchor = [string]$dockCfg.anchor
if (@('center', 'right') -notcontains $script:dockAnchor) { $script:dockAnchor = 'center' }
$script:dockOffset = [Math]::Max(0, [Math]::Min(64, [int]$dockCfg.offset))

$warnCfg = $cfg.warn
if ($null -eq $warnCfg) { $warnCfg = [pscustomobject]@{ cpu = 90; mem = 90; temp = 85; netKB = 0; cooldownSec = 300 } }
$script:warnCpu      = [Math]::Max(50, [Math]::Min(100, [int]$warnCfg.cpu))
$script:warnMem      = [Math]::Max(50, [Math]::Min(100, [int]$warnCfg.mem))
$script:warnTemp     = [Math]::Max(40, [Math]::Min(110, [int]$warnCfg.temp))
$script:warnNetKB    = [int64]$warnCfg.netKB
$script:warnCooldown = [Math]::Max(30, [int]$warnCfg.cooldownSec)
# 当前处于告警态的指标；$warnAt 记上次触发时间用来做冷却
$script:warnHot = @{}
$script:warnAt  = @{}

$peekCfg = $cfg.peek
if ($null -eq $peekCfg) { $peekCfg = [pscustomobject]@{ delay = 900; reveal = 6; hotzone = 10 } }
$script:peekDelay   = [int]$peekCfg.delay
$script:peekReveal  = [int]$peekCfg.reveal
$script:peekHotzone = [int]$peekCfg.hotzone

function New-Brush([string]$hex) {
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
    $b.Freeze()
    return $b
}

$wshell = New-Object -ComObject WScript.Shell

# ---------------------------------------------------------------- 系统接口
# Win 键监视、前台窗口判定、CPU / 内存采样都走这一个类型。
# 每次 Add-Type 都要现场编译一遍（150~250ms），拆成几个类型就是几次启动开销，所以合并成一个。
#
# Watch 为什么必须是独立线程：轮询放在 DispatcherTimer 里，界面一忙（启动时铺图标）
# 就会被挤到队列后面，一次 100ms 的 Win 单击直接漏掉。放到后台线程只读计数，
# UI 侧慢一点读也没关系——计数是累加的，晚到不会丢。
$script:nativeOk = $false
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;

namespace TP2 {
    public static class Sys {
        [StructLayout(LayoutKind.Sequential)]
        public class MEMSTAT {
            public uint  dwLength;
            public uint  dwMemoryLoad;
            public ulong ullTotalPhys;
            public ulong ullAvailPhys;
            public ulong ullTotalPageFile;
            public ulong ullAvailPageFile;
            public ulong ullTotalVirtual;
            public ulong ullAvailVirtual;
            public ulong ullAvailExtendedVirtual;
            public MEMSTAT() { dwLength = (uint)Marshal.SizeOf(typeof(MEMSTAT)); }
        }
        [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vk);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
        [DllImport("kernel32.dll")] public static extern bool GetSystemTimes(out ulong idle, out ulong kernel, out ulong user);
        [DllImport("kernel32.dll")] public static extern bool GlobalMemoryStatusEx([In, Out] MEMSTAT buf);
        // 电脑加速：只对工作集下手，把物理页交还系统，进程下次用到再缺页调回来。
        [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(int access, bool inherit, int pid);
        [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
        [DllImport("psapi.dll")] public static extern bool EmptyWorkingSet(IntPtr h);

        // 内存三段：物理 / 提交(页面文件) / 内核工作集。GetPerformanceInfo 一次给全，
        // 单位都是"页"，要乘 PageSize 才是字节。
        [StructLayout(LayoutKind.Sequential)]
        public class PERFINFO {
            public uint   cb;
            public IntPtr CommitTotal;
            public IntPtr CommitLimit;
            public IntPtr CommitPeak;
            public IntPtr PhysicalTotal;
            public IntPtr PhysicalAvailable;
            public IntPtr SystemCache;
            public IntPtr KernelTotal;
            public IntPtr KernelPaged;
            public IntPtr KernelNonpaged;
            public IntPtr PageSize;
            public IntPtr HandleCount;
            public IntPtr ProcessCount;
            public IntPtr ThreadCount;
            public PERFINFO() { cb = (uint)Marshal.SizeOf(typeof(PERFINFO)); }
        }
        [DllImport("psapi.dll", SetLastError = true)]
        public static extern bool GetPerformanceInfo([In, Out] PERFINFO p, uint cb);

        // 深度清理要提权：待机列表、文件缓存都不开放给普通账户
        [DllImport("advapi32.dll", SetLastError = true)]
        public static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern bool LookupPrivilegeValue(string sys, string name, ref LUID luid);
        [DllImport("advapi32.dll", SetLastError = true)]
        public static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TOKEN_PRIV newState, int len, IntPtr prev, IntPtr retLen);
        [DllImport("ntdll.dll")]
        public static extern int NtSetSystemInformation(int cls, ref int info, int len);
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetSystemFileCacheSize(IntPtr min, IntPtr max, uint flags);

        [StructLayout(LayoutKind.Sequential)]
        public struct LUID { public uint Low; public int High; }
        [StructLayout(LayoutKind.Sequential)]
        public struct TOKEN_PRIV {
            public uint Count;
            public LUID Luid;
            public uint Attr;
        }
    }

    public static class Watch {
        // 累计的"Win 被单击且开始菜单确实开了"的次数。UI 侧比对这个数变大就展开。
        public static int TapCount = 0;
        public static IntPtr Tray = IntPtr.Zero;
        static Thread th;
        static volatile bool run;

        public static void Start(IntPtr tray) {
            Tray = tray;
            if (run) return;
            run = true;
            th = new Thread(Loop);
            th.IsBackground = true;
            th.Priority = ThreadPriority.AboveNormal;
            th.Start();
        }
        public static void Stop() { run = false; }

        static void Loop() {
            bool was = false;
            int downAt = 0;
            int tapAt = 0;
            while (run) {
                short st = Sys.GetAsyncKeyState(0x5B);
                bool d = (st & 0x8000) != 0;
                if (d && !was) {
                    was = true; downAt = Environment.TickCount;
                } else if (!d && was) {
                    was = false;
                    int held = Environment.TickCount - downAt;
                    // 按住不放是 Win+某键 的组合动作，只有短促单击才算叫出开始菜单
                    if (held > 0 && held <= 400) tapAt = Environment.TickCount;
                }
                // 等 150ms 再看前台：这一下之后开始菜单才会把前台拿到任务栏
                if (tapAt != 0 && Environment.TickCount - tapAt >= 150) {
                    tapAt = 0;
                    try {
                        IntPtr fg = Sys.GetForegroundWindow();
                        if (Tray != IntPtr.Zero && fg == Tray) {
                            Interlocked.Increment(ref TapCount);
                        }
                    } catch { }
                }
                Thread.Sleep(40);
            }
        }
    }

    // 电脑加速。放 C# 里跑有两个原因：一是 PowerShell 逐进程循环要 400ms 以上，
    // 放在 UI 线程会把胶囊冻住；二是这里全是静态方法，后台线程不碰 runspace。
    // 只做 EmptyWorkingSet，不杀进程、不清系统文件缓存（那要提权）。
    public static class Boost {
        public static volatile bool Running = false;
        public static int LastFreed = -1;
        public static int LastHit = 0;
        public static int LastTicks = 0;
        // 这一档实际执行到了哪一层：0=只回收工作集 1=+低优先待机 2=+已修改页 3=+文件缓存
        // 拿不到管理员时停在 0，界面据此说明"降级跑了"，而不是假装清了。
        public static int DeepStep = 0;
        public static int LastMs = 0;
        public static volatile string Level = "light";

        static readonly string[] Skip = new string[] {
            "idle", "system", "registry", "memory compression", "memcompression",
            "csrss", "wininit", "services", "lsass", "smss", "winlogon",
            "svchost", "fontdrvhost", "dwm", "msmpeng", "securityhealthservice",
            "wudfhost", "audiodg"
        };

        public static void RunAsync() {
            if (Running) return;
            Running = true;
            LastFreed = -1;
            Thread th = new Thread(Core);
            th.IsBackground = true;
            th.Priority = ThreadPriority.BelowNormal;
            th.Start();
        }

        static bool IsSkip(string n) {
            for (int i = 0; i < Skip.Length; i++) {
                if (Skip[i] == n) return true;
            }
            return false;
        }

        static long AvailMB() {
            Sys.MEMSTAT m = new Sys.MEMSTAT();
            if (!Sys.GlobalMemoryStatusEx(m)) return -1;
            return (long)(m.ullAvailPhys / (1024L * 1024L));
        }

        static void Core() {
            int hit = 0;
            int t0 = Environment.TickCount;
            try {
                long before = AvailMB();
                System.Diagnostics.Process[] all = System.Diagnostics.Process.GetProcesses();
                foreach (System.Diagnostics.Process p in all) {
                    IntPtr h = IntPtr.Zero;
                    try {
                        int pid = p.Id;
                        // pid 0-4 是 Idle/System/csrss 这类，工作集动了会把整机拖死
                        if (pid <= 4) continue;
                        if (IsSkip(p.ProcessName.ToLower())) continue;
                        h = Sys.OpenProcess(0x1100, false, pid);  // SET_QUOTA | QUERY_LIMITED
                        if (h == IntPtr.Zero) continue;
                        if (Sys.EmptyWorkingSet(h)) hit++;
                    } catch {
                    } finally {
                        if (h != IntPtr.Zero) { try { Sys.CloseHandle(h); } catch { } }
                        try { p.Dispose(); } catch { }
                    }
                }
                long after = AvailMB();
                if (before > 0 && after > 0) LastFreed = (int)(after - before);

                // 分级：工作集回收完之后，管理员账户可以继续往下清。
                // 顺序有讲究——先丢"低优先待机"这类最不急的干净页，代价最小；
                // 再动已修改页（要先落盘，会抖一下）；最后才是文件缓存（接下来几秒读盘变慢）。
                DeepStep = 0;
                string lv = Level;
                if (lv != "light" && Deep.IsAdmin()) {
                    if (Deep.PurgeLowPriority()) DeepStep = 1;
                    if (lv == "heavy") {
                        if (Deep.PurgeModified()) DeepStep = 2;
                        if (Deep.FlushFileCache()) DeepStep = 3;
                    }
                    // 深清之后可用的物理内存还会再涨一截，重新量一次覆盖前面的读数
                    long after2 = AvailMB();
                    if (before > 0 && after2 > 0) LastFreed = (int)(after2 - before);
                }
            } catch {
            }
            LastHit = hit;
            LastTicks = Environment.TickCount;
            LastMs = LastTicks - t0;
            Running = false;
        }
    }

    // 实时网速。取所有 Up 状态的非回环接口的累计字节，两次采样相减。
    // 不用 WMI / 性能计数器：那两条路一次要几十毫秒，1 秒一采就白烧 CPU。
    public static class Net {
        public static double KBIn = 0;
        public static double KBOut = 0;
        public static long TotalIn = 0;
        public static long TotalOut = 0;
        // 本拍增量（字节）。历史流量账本靠它累加：TotalIn 只在进程生命周期内有效，
        // 关了面板就归零，要跨重启记账就得自己攒。
        public static long DeltaIn = 0;
        public static long DeltaOut = 0;
        public static bool Ready = false;

        // 待入账的增量。用 TakeDelta 取走并清零，而不是让调用方读 DeltaIn：
        // 系统状态窗自己也会 Sample，两边都读的话同一段流量会被记两遍。
        static long pendIn = 0;
        static long pendOut = 0;

        static long lastIn = -1;
        static long lastOut = -1;
        static int lastTick = 0;

        public static void Sample() {
            long inb = 0, outb = 0;
            try {
                System.Net.NetworkInformation.NetworkInterface[] all =
                    System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces();
                foreach (System.Net.NetworkInformation.NetworkInterface ni in all) {
                    if (ni.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType == System.Net.NetworkInformation.NetworkInterfaceType.Loopback) continue;
                    System.Net.NetworkInformation.IPv4InterfaceStatistics st = ni.GetIPv4Statistics();
                    inb += st.BytesReceived;
                    outb += st.BytesSent;
                }
            } catch { return; }

            int now = Environment.TickCount;
            if (lastIn >= 0) {
                double sec = (now - lastTick) / 1000.0;
                if (sec <= 0) sec = 1;
                long di = inb - lastIn;
                long doo = outb - lastOut;
                // 接口掉线重连时累计值会归零，差值变负，这一拍按 0 算而不是负速度
                if (di < 0) di = 0;
                if (doo < 0) doo = 0;
                KBIn = di / 1024.0 / sec;
                KBOut = doo / 1024.0 / sec;
                TotalIn += di;
                TotalOut += doo;
                DeltaIn = di;
                DeltaOut = doo;
                pendIn += di;
                pendOut += doo;
                Ready = true;
            }
            lastIn = inb; lastOut = outb; lastTick = now;
        }

        public static void TakeDelta(out long i, out long o) {
            i = pendIn;
            o = pendOut;
            pendIn = 0;
            pendOut = 0;
        }
    }

    // 温度 / 频率 / 磁盘。这三样 TrafficMonitor 靠 LibreHardwareMonitor + 内核驱动，
    // 要管理员；实测 Windows 自己的性能计数器在普通账户下就能读，单次 0.25ms。
    // 注意必须用 PerformanceCounter 常驻实例，不能用 Get-Counter：后者一次 1 秒多。
    public static class Perf {
        static System.Diagnostics.PerformanceCounter temp0 = null;
        static System.Diagnostics.PerformanceCounter temp1 = null;
        static System.Diagnostics.PerformanceCounter freqPct = null;
        static System.Diagnostics.PerformanceCounter baseMhz = null;
        static System.Diagnostics.PerformanceCounter diskR = null;
        static System.Diagnostics.PerformanceCounter diskW = null;
        static bool inited = false;

        public static double TempC = -1;
        public static double TempC2 = -1;
        public static double FreqMhz = -1;
        public static double DiskReadKb = -1;
        public static double DiskWriteKb = -1;
        public static string TempErr = "";

        static System.Diagnostics.PerformanceCounter Make(string cat, string name, string inst) {
            try {
                System.Diagnostics.PerformanceCounter pc;
                if (inst == null || inst.Length == 0)
                    pc = new System.Diagnostics.PerformanceCounter(cat, name);
                else
                    pc = new System.Diagnostics.PerformanceCounter(cat, name, inst);
                pc.NextValue();   // 第一拍只是建立基线，返回值没有意义
                return pc;
            } catch { return null; }
        }

        public static void Init() {
            if (inited) return;
            inited = true;
            try {
                // 热区实例名各机器不同（_tz.tzs0 常见），先枚举再挑
                string[] zones = null;
                try {
                    System.Diagnostics.PerformanceCounterCategory cat =
                        new System.Diagnostics.PerformanceCounterCategory("Thermal Zone Information");
                    zones = cat.GetInstanceNames();
                } catch (Exception e) { TempErr = "no thermal category: " + e.Message; }

                if (zones != null && zones.Length > 0) {
                    string z0 = null, z1 = null;
                    for (int i = 0; i < zones.Length; i++) {
                        // 实例名大写：\_TZ.TZS0，不能按小写去比
                        string lo = zones[i].ToLowerInvariant();
                        if (lo.IndexOf("tzs0") >= 0) z0 = zones[i];
                        else if (lo.IndexOf("tzs1") >= 0) z1 = zones[i];
                    }
                    if (z0 == null) z0 = zones[0];
                    if (z1 == null && zones.Length > 1) z1 = zones[1];
                    temp0 = Make("Thermal Zone Information", "Temperature", z0);
                    if (z1 != null) temp1 = Make("Thermal Zone Information", "Temperature", z1);
                    if (temp0 == null) TempErr = "thermal instance open failed";
                }

                freqPct  = Make("Processor Information", "% Processor Performance", "_Total");
                baseMhz  = Make("Processor Information", "Processor Frequency", "_Total");
                diskR    = Make("PhysicalDisk", "Disk Read Bytes/sec", "_Total");
                diskW    = Make("PhysicalDisk", "Disk Write Bytes/sec", "_Total");
            } catch (Exception e) { TempErr = e.Message; }
        }

        static double Next(System.Diagnostics.PerformanceCounter pc) {
            if (pc == null) return -1;
            try { return pc.NextValue(); } catch { return -1; }
        }

        public static void Sample() {
            Init();
            // 计数器给的是 0.1°C 为单位的整数：337 就是 33.7°C。
            // 别按开尔文×10 去算，那会算出 -239。
            double t = Next(temp0);
            if (t > 0) TempC = t / 10.0;
            double t2 = Next(temp1);
            if (t2 > 0) TempC2 = t2 / 10.0;

            // % Processor Performance 是相对基准频率的百分比，乘标称频率才是当前 MHz
            double pct = Next(freqPct);
            double bmhz = Next(baseMhz);
            if (pct > 0 && bmhz > 0) FreqMhz = bmhz * pct / 100.0;

            double dr = Next(diskR);
            double dw = Next(diskW);
            if (dr >= 0) DiskReadKb = dr / 1024.0;
            if (dw >= 0) DiskWriteKb = dw / 1024.0;
        }

        public static string Describe() {
            string s = "";
            if (TempC > 0) s += "temp " + TempC.ToString("0.0") + "C";
            if (FreqMhz > 0) s += (s.Length > 0 ? "  " : "") + "freq " + FreqMhz.ToString("0") + "MHz";
            if (s.Length == 0) s = "none" + (TempErr.Length > 0 ? " (" + TempErr + ")" : "");
            return s;
        }
    }

    // 深度清理。普通账户能做的只有回收工作集（Boost）；下面这几档都要先拿到特权，
    // 拿不到就明确返回 false，让界面说"需要管理员"，而不是假装清过了。
    public static class Deep {
        const uint TOKEN_ADJUST_PRIVILEGES = 0x0020;
        const uint TOKEN_QUERY = 0x0008;
        const uint SE_PRIVILEGE_ENABLED = 0x0002;

        public static bool IsAdmin() {
            try {
                System.Security.Principal.WindowsIdentity id =
                    System.Security.Principal.WindowsIdentity.GetCurrent();
                System.Security.Principal.WindowsPrincipal p =
                    new System.Security.Principal.WindowsPrincipal(id);
                return p.IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
            } catch { return false; }
        }

        static bool Enable(string name) {
            IntPtr tok = IntPtr.Zero;
            try {
                if (!Sys.OpenProcessToken(Sys.GetCurrentProcess(),
                        TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, out tok)) return false;
                Sys.LUID luid = new Sys.LUID();
                if (!Sys.LookupPrivilegeValue(null, name, ref luid)) return false;
                Sys.TOKEN_PRIV tp = new Sys.TOKEN_PRIV();
                tp.Count = 1;
                tp.Luid = luid;
                tp.Attr = SE_PRIVILEGE_ENABLED;
                if (!Sys.AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) return false;
                // 权限名对但没分到（非管理员）时 API 仍返回成功，必须再看 LastError
                return Marshal.GetLastWin32Error() == 0;
            } catch { return false; } finally {
                if (tok != IntPtr.Zero) { try { Sys.CloseHandle(tok); } catch { } }
            }
        }

        // NtSetSystemInformation 的 SystemMemoryListInformation(0x50) 命令字：
        //   3 = 清"已修改页列表"，4 = 清全部待机列表，5 = 只清低优先级待机列表
        // 低优先级那档更温和：系统认为最不急的干净页先丢，恢复访问时缺页代价最小。
        static bool PurgeMode(int mode) {
            if (!Enable("SeProfileSingleProcessPrivilege")) return false;
            int cmd = mode;
            return Sys.NtSetSystemInformation(0x50, ref cmd, 4) == 0;
        }

        // 4 = MemoryPurgeStandbyList。把待机列表里的干净页直接丢掉，
        // 这些页本来就只是缓存，丢了不影响任何进程。
        public static bool PurgeStandby() { return PurgeMode(4); }

        // 5 = MemoryPurgeLowPriorityStandbyList，只丢低优先级部分，比上面那档温和
        public static bool PurgeLowPriority() { return PurgeMode(5); }

        // 3 = MemoryPurgeModifiedPageList。已修改但还没落盘的页，清它需要先写回，
        // 所以耗时比另外两档长，界面里单独标出来
        public static bool PurgeModified() { return PurgeMode(3); }

        // 把系统文件缓存压到最小再放开。(0,0) 是"立刻清空"，(-1,-1) 是恢复自动管理。
        // 副作用是接下来几秒读盘会变慢，所以界面上单独一个按钮，不塞进一键清理。
        public static bool FlushFileCache() {
            if (!Enable("SeIncreaseQuotaPrivilege")) return false;
            try {
                bool ok = Sys.SetSystemFileCacheSize(IntPtr.Zero, IntPtr.Zero, 0);
                Sys.SetSystemFileCacheSize(new IntPtr(-1), new IntPtr(-1), 0);
                return ok;
            } catch { return false; }
        }
    }
}
'@
    $script:nativeOk = $true
    Write-Trace 'native add-type ok'
} catch {
    Write-Trace ('native add-type failed: ' + $_.Exception.Message)
    if ($_.Exception.InnerException) { Write-Trace ('  inner: ' + $_.Exception.InnerException.Message) }
}

# 光标位置用 WinForms 的 Cursor.Position 取，比自己 P/Invoke GetCursorPos 少一层 out 参数处理
try { Add-Type -AssemblyName System.Windows.Forms } catch { }

# ---------------------------------------------------------------- 图标缓存
# 提取图标是启动耗时的大头：每个 .lnk 都要走一次 COM 拿目标路径，再解一次图标。
# 结果按「路径 + 修改时间」存成 PNG，下次直接读文件，几十毫秒就能铺满一屏。
# 源文件改动或改名后 mtime 变化，key 随之变化，自然失效，不会拿到旧图标。

$cacheDir = Join-Path $env:LOCALAPPDATA 'ToolsPanel\icons'
$useCache = [bool]$cfg.iconCache
if ($useCache) {
    try {
        if ($ClearCache -and (Test-Path -LiteralPath $cacheDir)) {
            Remove-Item -LiteralPath $cacheDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (-not (Test-Path -LiteralPath $cacheDir)) {
            New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
        }
    } catch { $useCache = $false }
}

function Get-IconCacheKey([string]$path) {
    # 只用路径做键，不查文件修改时间。桌面在机械盘上，每多一次 stat 就是一次寻道，
    # 三十多个工具累积起来要一秒。代价是换了图标不会自动更新，跑一次 -ClearCache 即可。
    $md5 = [Security.Cryptography.MD5]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($path.ToLowerInvariant())
        return ([BitConverter]::ToString($md5.ComputeHash($bytes)) -replace '-', '').Substring(0, 16).ToLower()
    } finally { $md5.Dispose() }
}

function Load-IconFromCache([string]$file) {
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.UriSource = New-Object Uri($file, [UriKind]::Absolute)
        $bmp.EndInit()
        $bmp.Freeze()
        return $bmp
    } catch { return $null }
}

function Save-IconToCache($src, [string]$file) {
    try {
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($src))
        $fs = [IO.File]::Open($file, [IO.FileMode]::Create, [IO.FileAccess]::Write)
        try { $enc.Save($fs) } finally { $fs.Dispose() }
    } catch { }
}

function Extract-Icon([string]$filePath) {
    $cands = @()
    if ([IO.Path]::GetExtension($filePath) -eq '.lnk') {
        try {
            $sc = $wshell.CreateShortcut($filePath)
            if ($sc.TargetPath) { $cands += $sc.TargetPath }
            if ($sc.IconLocation) {
                $ip = ($sc.IconLocation -split ',')[0]
                if ($ip -and [IO.File]::Exists($ip)) { $cands += $ip }
            }
        } catch { }
    }
    $cands += $filePath

    foreach ($t in $cands) {
        if (-not $t) { continue }
        try {
            if (-not [IO.File]::Exists($t)) { continue }
            $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($t)
            if (-not $ico) { continue }
            try {
                $big = New-Object System.Drawing.Icon($ico, 48, 48)
                $ico.Dispose()
                $ico = $big
            } catch { }
            $src = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
                $ico.Handle,
                [System.Windows.Int32Rect]::Empty,
                [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
            $src.Freeze()
            $ico.Dispose()
            return $src
        } catch { }
    }
    return $null
}

$script:iconHits = 0
$script:iconMiss = 0

function Get-TileIcon([string]$filePath) {
    if ($useCache) {
        $cf = Join-Path $cacheDir ((Get-IconCacheKey $filePath) + '.png')
        if ([IO.File]::Exists($cf)) {
            $hit = Load-IconFromCache $cf
            if ($hit) { $script:iconHits++; return $hit }
        }
        $src = Extract-Icon $filePath
        if ($src) { Save-IconToCache $src $cf }
        $script:iconMiss++
        return $src
    }
    return Extract-Icon $filePath
}

function Get-DisplayName([string]$fileName) {
    $n = [IO.Path]::GetFileNameWithoutExtension($fileName)
    $n = $n -replace '\s*-\s*快捷方式\s*$', ''
    $n = $n -replace '\s*-\s*Shortcut\s*$', ''
    $n = $n -replace '\s*[\(（][^\)）]*[\)）]\s*$', ''
    $n = $n.Trim()
    if (-not $n) { $n = [IO.Path]::GetFileNameWithoutExtension($fileName) }
    return $n
}

# ---------------------------------------------------------------- 界面骨架

$xamlTemplate = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="@@W@@" Height="@@H@@" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ShowInTaskbar="False" ResizeMode="NoResize"
        WindowStartupLocation="Manual" Title="@@TITLE@@" SnapsToDevicePixels="True">
  <Window.Resources>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="9"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent" Margin="2,0,0,0">
              <Track x:Name="PART_Track" Orientation="Vertical" IsDirectionReversed="True">
                <Track.DecreaseRepeatButton>
                  <RepeatButton Command="ScrollBar.PageUpCommand" Opacity="0" Focusable="False"/>
                </Track.DecreaseRepeatButton>
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Border Background="@@SB@@" CornerRadius="4"/>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
                <Track.IncreaseRepeatButton>
                  <RepeatButton Command="ScrollBar.PageDownCommand" Opacity="0" Focusable="False"/>
                </Track.IncreaseRepeatButton>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- 自定义页用到的按钮与列表样式 -->
    <Style x:Key="PBtn" TargetType="Button">
      <Setter Property="Background" Value="@@CARD@@"/>
      <Setter Property="Foreground" Value="@@FG@@"/>
      <Setter Property="BorderBrush" Value="@@BD@@"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="11,5"/>
      <Setter Property="FontFamily" Value="Microsoft YaHei UI"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="@@HOVER@@"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="b" Property="Opacity" Value="0.75"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- 主操作按钮：保存这类"按下去就生效"的动作用实心主色，和一堆次要按钮区分开 -->
    <Style x:Key="PBtnPrimary" TargetType="Button">
      <Setter Property="Background" Value="@@ACC@@"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="BorderBrush" Value="@@ACC@@"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="11,5"/>
      <Setter Property="FontFamily" Value="Microsoft YaHei UI"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Opacity" Value="0.88"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="b" Property="Opacity" Value="0.72"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ListBox">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Foreground" Value="@@FG@@"/>
      <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/>
    </Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Foreground" Value="@@FG@@"/>
      <Setter Property="FontFamily" Value="Microsoft YaHei UI"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Padding" Value="9,6"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="b" Background="Transparent" CornerRadius="6" Padding="{TemplateBinding Padding}" Margin="0,1">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="@@HOVER@@"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="b" Property="Background" Value="@@HOVER@@"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    </Window.Resources>

  <Grid x:Name="Root" ClipToBounds="True">
    <!-- 收起态：顶部居中的胶囊。面板内容整块 Collapsed，不参与布局，首帧只画这一条。 -->
    <Border x:Name="IslandBar" Width="@@IW@@" Height="@@IH@@" CornerRadius="@@IR@@"
            Background="@@BG@@" BorderBrush="@@BD@@" BorderThickness="1"
            HorizontalAlignment="Center" VerticalAlignment="Top" Cursor="Hand"
            ToolTip="单击展开 · 右键更多">
      <Grid Margin="14,0,12,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Grid Grid.Column="0" Width="18" Height="18" VerticalAlignment="Center">
          <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Border Grid.Row="0" Grid.Column="0" Background="@@G1@@" CornerRadius="1.5" Margin="0,0,2,2"/>
          <Border Grid.Row="0" Grid.Column="1" Background="@@G2@@" CornerRadius="1.5" Margin="0,0,0,2"/>
          <Border Grid.Row="1" Grid.Column="0" Background="@@G3@@" CornerRadius="1.5" Margin="0,2,2,0"/>
          <Border Grid.Row="1" Grid.Column="1" Background="@@G4@@" CornerRadius="1.5" Margin="0,2,0,0"/>
        </Grid>
        <TextBlock Grid.Column="1" Text="@@TITLE@@" FontFamily="Microsoft YaHei UI" FontSize="13"
                   FontWeight="SemiBold" Foreground="@@FG@@" Margin="9,0,0,0" VerticalAlignment="Center"/>
        <TextBlock x:Name="IslandCount" Grid.Column="2" FontFamily="Microsoft YaHei UI" FontSize="11"
                   Foreground="@@MUTED@@" Margin="8,1,0,0" VerticalAlignment="Center"/>
        <TextBlock x:Name="IslandClock" Grid.Column="5" FontFamily="Consolas" FontSize="12"
                   Foreground="@@MUTED@@" Margin="0,1,12,0" VerticalAlignment="Center"
                   Visibility="Collapsed"/>
        <!-- 系统监视：CPU / 内存两个数字，关掉整块 Collapsed，不留空位 -->
        <StackPanel x:Name="IslandStat" Grid.Column="4" Orientation="Horizontal" VerticalAlignment="Center"
                    Margin="0,1,14,0" Visibility="Collapsed">
          <TextBlock x:Name="StatWarn" Text="!" FontFamily="Consolas" FontSize="11" FontWeight="Bold"
                     VerticalAlignment="Center" Margin="0,0,6,0" Visibility="Collapsed"/>
          <Border x:Name="StatCpuDot" Width="4" Height="4" CornerRadius="2" Background="@@G4@@"
                  VerticalAlignment="Center" Margin="0,1,5,0"/>
          <TextBlock x:Name="StatCpu" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     VerticalAlignment="Center" Text="--"/>
          <!-- 温度：普通账户就能读（Windows 自己的 ACPI 热区计数器），不需要管理员也不要驱动 -->
          <TextBlock x:Name="StatTemp" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     Margin="5,0,0,0" VerticalAlignment="Center" Text="--°" Visibility="Collapsed"/>
          <TextBlock x:Name="StatCpuSep" Text="·" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     Margin="5,0" VerticalAlignment="Center"/>
          <Border x:Name="StatMemDot" Width="4" Height="4" CornerRadius="2" Background="@@G2@@"
                  VerticalAlignment="Center" Margin="0,1,5,0"/>
          <TextBlock x:Name="StatMem" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     VerticalAlignment="Center" Text="--"/>
          <!-- 网速：跟着 CPU/内存后面，两块都是可选，各自关掉只影响自己 -->
          <TextBlock x:Name="StatNetDot" Text="·" FontFamily="Consolas" FontSize="10.5"
                     Foreground="@@FAINT@@" Margin="5,0" VerticalAlignment="Center" Visibility="Collapsed"/>
          <TextBlock x:Name="StatNetDown" FontFamily="Consolas" FontSize="10.5" Foreground="@@MUTED@@"
                     VerticalAlignment="Center" Text="↓--" Visibility="Collapsed"/>
          <TextBlock x:Name="StatNetUp" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     Margin="7,0,0,0" VerticalAlignment="Center" Text="↑--" Visibility="Collapsed"/>
        </StackPanel>
        <TextBlock x:Name="IslandHint" Grid.Column="6" Text="展开 ⌄" FontFamily="Microsoft YaHei UI" FontSize="11"
                   Foreground="@@FAINT@@" VerticalAlignment="Center"/>
      </Grid>
    </Border>

    <Border x:Name="PanelBox" Width="@@PW@@" Height="@@PH@@" CornerRadius="@@R@@"
            Background="@@BG@@" BorderBrush="@@BD@@" BorderThickness="1"
            HorizontalAlignment="Center" VerticalAlignment="Top" Visibility="Collapsed">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <Grid x:Name="Header" Grid.Row="0" Margin="26,18,16,12">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
          <Border Width="4" Height="20" CornerRadius="2" Background="@@ACC@@" VerticalAlignment="Center"/>
          <TextBlock Text="@@TITLE@@" FontFamily="Microsoft YaHei UI" FontSize="17" FontWeight="SemiBold"
                     Foreground="@@FG@@" Margin="10,0,0,0" VerticalAlignment="Center"/>
          <TextBlock x:Name="CountText" FontFamily="Microsoft YaHei UI" FontSize="11.5" Foreground="@@MUTED@@"
                     Margin="9,3,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <Border Grid.Column="1" Background="@@INPUT@@" CornerRadius="10" Margin="24,0,14,0" Height="34"
                VerticalAlignment="Center" BorderBrush="@@BD@@" BorderThickness="1">
          <Grid>
            <TextBlock x:Name="Hint" Text="@@HINT@@" FontFamily="Microsoft YaHei UI" FontSize="12.5"
                       Foreground="@@MUTED@@" Margin="13,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            <TextBox x:Name="Search" Background="Transparent" BorderThickness="0" Foreground="@@FG@@" CaretBrush="@@ACC@@"
                     FontFamily="Microsoft YaHei UI" FontSize="12.5" Margin="11,0,8,0" VerticalContentAlignment="Center"/>
          </Grid>
        </Border>
        <Border x:Name="EditBtn" Grid.Column="2" Width="28" Height="28" CornerRadius="7" Background="Transparent"
                VerticalAlignment="Center" Margin="0,0,4,0" Cursor="Hand" ToolTip="自定义">
          <TextBlock x:Name="EditGlyph" Text="⚙" FontSize="14" Foreground="@@MUTED@@"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <Border x:Name="CloseBtn" Grid.Column="3" Width="28" Height="28" CornerRadius="7" Background="Transparent"
                VerticalAlignment="Center" Cursor="Hand">
          <TextBlock x:Name="CloseGlyph" Text="✕" FontSize="13" Foreground="@@MUTED@@"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
      </Grid>

      <Grid Grid.Row="1">
        <ScrollViewer x:Name="MainScroll" VerticalScrollBarVisibility="Auto" Margin="26,0,12,0" Padding="0,0,10,0">
          <StackPanel x:Name="Body"/>
        </ScrollViewer>

        <Grid x:Name="SettingsRoot" Visibility="Collapsed" Margin="26,0,14,8">
          <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>

          <Grid Grid.Row="0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="170"/>
              <ColumnDefinition Width="14"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <Border Grid.Column="0" Background="@@INPUT@@" BorderBrush="@@BD@@" BorderThickness="1" CornerRadius="10" Padding="8">
              <DockPanel>
                <TextBlock DockPanel.Dock="Top" Text="分组" FontFamily="Microsoft YaHei UI" FontSize="11.5"
                           Foreground="@@MUTED@@" Margin="4,2,0,7"/>
                <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,9,0,0">
                  <Button x:Name="AddGroupBtn" Content="新建" Style="{StaticResource PBtn}" Width="58"/>
                  <Button x:Name="DelGroupBtn" Content="删除" Style="{StaticResource PBtn}" Width="58" Margin="8,0,0,0"/>
                </StackPanel>
                <ListBox x:Name="GroupList"/>
              </DockPanel>
            </Border>

            <Border Grid.Column="2" Background="@@INPUT@@" BorderBrush="@@BD@@" BorderThickness="1" CornerRadius="10" Padding="8">
              <DockPanel>
                <TextBlock x:Name="ToolsTitle" DockPanel.Dock="Top" Text="工具" FontFamily="Microsoft YaHei UI"
                           FontSize="11.5" Foreground="@@MUTED@@" Margin="4,2,0,7"/>
                <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,9,0,0">
                  <Button x:Name="AddToolBtn" Content="添加工具" Style="{StaticResource PBtn}"/>
                  <Button x:Name="RenameBtn" Content="重命名" Style="{StaticResource PBtn}" Margin="8,0,0,0"/>
                  <Button x:Name="UpBtn" Content="上移" Style="{StaticResource PBtn}" Margin="8,0,0,0"/>
                  <Button x:Name="DownBtn" Content="下移" Style="{StaticResource PBtn}" Margin="8,0,0,0"/>
                  <Button x:Name="DelToolBtn" Content="移除" Style="{StaticResource PBtn}" Margin="8,0,0,0"/>
                </StackPanel>
                <ListBox x:Name="ToolList"/>
              </DockPanel>
            </Border>
          </Grid>

          <Grid Grid.Row="1" Margin="0,12,0,0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock Text="主题" FontFamily="Microsoft YaHei UI" FontSize="12" Foreground="@@MUTED@@"
                         VerticalAlignment="Center" Margin="2,0,9,0"/>
              <StackPanel x:Name="ThemeDots" Orientation="Horizontal" VerticalAlignment="Center"/>
              <TextBlock Text="磁贴" FontFamily="Microsoft YaHei UI" FontSize="12" Foreground="@@MUTED@@"
                         VerticalAlignment="Center" Margin="22,0,9,0"/>
              <StackPanel x:Name="SizeDots" Orientation="Horizontal" VerticalAlignment="Center"/>
            </StackPanel>
            <Button x:Name="CancelEditBtn" Grid.Column="2" Content="取消" Style="{StaticResource PBtn}" Width="76"/>
            <Button x:Name="SaveBtn" Grid.Column="3" Content="保存并应用" Style="{StaticResource PBtnPrimary}" Width="104" Margin="8,0,0,0"/>
          </Grid>
        </Grid>
      </Grid>

      <TextBlock Grid.Row="2" Text="@@FOOT@@" FontFamily="Microsoft YaHei UI"
                 FontSize="10.5" Foreground="@@FAINT@@" Margin="28,8,0,14"/>
    </Grid>
    </Border>
  </Grid>
</Window>
'@

# 灵动岛的两种形态：收起态是屏幕顶部一条胶囊，展开态才是完整面板。
# 尺寸必须先算好——XAML 里两个视图各自写死宽高，窗口变宽时面板保持原大，由窗口边界裁剪，
# 这样动画只动窗口，面板内容不会被挤压重排（重排才是卡顿的来源）。
$wa = [System.Windows.SystemParameters]::WorkArea
$panelW = [Math]::Min([double]$winCfg.width,  $wa.Width  * [double]$winCfg.maxScreenRatio)
$panelH = [Math]::Min([double]$winCfg.height, $wa.Height * [double]$winCfg.maxScreenRatio)
# 460 是给「标题 + 计数 + CPU/内存 + 时钟 + 热键提示」并排留的宽度
# 再留 18：阈值告警时那个「!」是凭空插进状态区的，不预留就会把时钟挤出去
$islandW = 478.0
# 网速多一段 ↓↑ 要 90 左右；温度多 4 个字符要 30 左右。
# 宁可整条变宽，也不把标题挤成省略号；两项都开就是 586。
if ($script:featNet) { $islandW += 96.0 }
if ($script:featTherm) { $islandW += 30.0 }
$islandH = 48.0
$islandR = 24.0
# 两态都贴屏幕顶部居中；展开时只向下长、向两侧撑开，顶部不动
$islandLeft = [Math]::Round($wa.Left + ($wa.Width - $islandW) / 2)
$islandTop  = [Math]::Round($wa.Top + 10)
$panelLeft  = [Math]::Round($wa.Left + ($wa.Width - $panelW) / 2)
$panelTop   = $islandTop
# 沉下去的位置：往上挪一整个高度，只留 $peekReveal 像素露在屏幕内。
# 要给窗口留一点余量，否则 WPF 可能把整个窗口夹回屏幕里。
$islandPeekTop = $wa.Top - $islandH + [Math]::Max(3, $script:peekReveal)

# 胶囊左侧那个 2×2 点阵取各分组配色，一眼能认出是自己那套
$groupColors = @($cfg.groups | ForEach-Object { [string]$_.color })
while ($groupColors.Count -lt 4) { $groupColors += [string]$theme.accent }

$xaml = $xamlTemplate
$map = [ordered]@{
    '@@W@@'     = [string]$islandW
    '@@H@@'     = [string]$islandH
    '@@PW@@'    = [string]$panelW
    '@@PH@@'    = [string]$panelH
    '@@IW@@'    = [string]$islandW
    '@@IH@@'    = [string]$islandH
    '@@IR@@'    = [string]$islandR
    '@@G1@@'    = $groupColors[0]
    '@@G2@@'    = $groupColors[1]
    '@@G3@@'    = $groupColors[2]
    '@@G4@@'    = $groupColors[3]
    '@@R@@'     = [string]$winCfg.cornerRadius
    '@@TITLE@@' = [string]$cfg.title
    '@@BG@@'    = $theme.background
    '@@BD@@'    = $theme.border
    '@@ACC@@'   = $theme.accent
    '@@FG@@'    = $theme.text
    '@@MUTED@@' = $theme.muted
    '@@FAINT@@' = $theme.faint
    '@@INPUT@@' = $theme.input
    '@@SB@@'    = $theme.scrollbar
    '@@CARD@@'  = $theme.card
    '@@HOVER@@' = $theme.cardHover
    '@@HINT@@'  = [string]$cfg.hint
    '@@FOOT@@'  = ([string]$cfg.footer + '   ·   v' + $script:version)
}
foreach ($k in $map.Keys) { $xaml = $xaml.Replace($k, $map[$k]) }

$win    = [Windows.Markup.XamlReader]::Parse($xaml)
$rootGrid  = $win.FindName('Root')
$island    = $win.FindName('IslandBar')
$panelBox  = $win.FindName('PanelBox')
$islandCount = $win.FindName('IslandCount')
$islandHint  = $win.FindName('IslandHint')
$islandClock = $win.FindName('IslandClock')
$islandStat  = $win.FindName('IslandStat')
$statCpu     = $win.FindName('StatCpu')
$statMem     = $win.FindName('StatMem')
$statCpuDot  = $win.FindName('StatCpuDot')
$statWarn    = $win.FindName('StatWarn')
$statCpuSep  = $win.FindName('StatCpuSep')
$statMemDot  = $win.FindName('StatMemDot')
$statNetDot  = $win.FindName('StatNetDot')
$statNetDown = $win.FindName('StatNetDown')
$statNetUp   = $win.FindName('StatNetUp')
$statTemp    = $win.FindName('StatTemp')
$body   = $win.FindName('Body')
$search = $win.FindName('Search')
$hint   = $win.FindName('Hint')
$countText = $win.FindName('CountText')
$closeBtn  = $win.FindName('CloseBtn')
$closeGlyph= $win.FindName('CloseGlyph')
$header    = $win.FindName('Header')
$editBtn   = $win.FindName('EditBtn')
$editGlyph = $win.FindName('EditGlyph')
$mainScroll= $win.FindName('MainScroll')
$settingsRoot = $win.FindName('SettingsRoot')
$groupList = $win.FindName('GroupList')
$toolList  = $win.FindName('ToolList')
$toolsTitle= $win.FindName('ToolsTitle')
$addGroupBtn = $win.FindName('AddGroupBtn')
$delGroupBtn = $win.FindName('DelGroupBtn')
$addToolBtn  = $win.FindName('AddToolBtn')
$renameBtn   = $win.FindName('RenameBtn')
$upBtn       = $win.FindName('UpBtn')
$downBtn     = $win.FindName('DownBtn')
$delToolBtn  = $win.FindName('DelToolBtn')
$cancelEditBtn = $win.FindName('CancelEditBtn')
$saveBtn     = $win.FindName('SaveBtn')
$themeDots   = $win.FindName('ThemeDots')
$sizeDots    = $win.FindName('SizeDots')
Write-Trace 'xaml parsed'

# ---------------------------------------------------------------- 构建磁贴

$bgCard      = New-Brush $theme.card
$bgCardHover = New-Brush $theme.cardHover
$bdCard      = New-Brush $theme.cardBorder
$bdCardHover = New-Brush $theme.cardBorderHover
$fgName      = New-Brush $theme.text
$fgGroup     = New-Brush $theme.muted
$fgFaint     = New-Brush $theme.faint
$bdAccent    = New-Brush $theme.accent

$script:allTiles  = New-Object System.Collections.ArrayList
$script:groups    = New-Object System.Collections.ArrayList
# 待补图标的队列：窗口显示之后逐批提取，避免首帧等图标
$script:iconQueue = New-Object System.Collections.ArrayList
$script:focusTile = $null
$script:firstWrap = $null
$total = 0

# 共用一个右键菜单；打开时记住是哪个磁贴被右键，菜单项从中取路径。
$ctx = New-Object System.Windows.Controls.ContextMenu
$miOpen  = New-Object System.Windows.Controls.MenuItem
$miOpen.Header  = '打开所在文件夹'
$miAdmin = New-Object System.Windows.Controls.MenuItem
$miAdmin.Header = '以管理员身份运行'
$miCopy  = New-Object System.Windows.Controls.MenuItem
$miCopy.Header  = '复制完整路径'
[void]$ctx.Items.Add($miOpen)
[void]$ctx.Items.Add($miAdmin)
[void]$ctx.Items.Add($miCopy)

# 菜单不在窗口视觉树里，资源样式取不到，所以属性直接设、模板自己搭
$ctx.Background = New-Brush $theme.card
$ctx.BorderBrush = New-Brush $theme.border
$ctx.BorderThickness = '0'
$ctx.Padding = '4'
$ctx.HasDropShadow = $false
$ctx.FocusVisualStyle = $null

# 系统 ContextMenu 模板带滚动区/图标列的浅色底，整块换成干净的一层边框
$ctxTplXaml = @"
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ContextMenu">
  <Border Background="$($theme.card)" BorderBrush="$($theme.border)" BorderThickness="1"
          CornerRadius="8" Padding="5">
    <ItemsPresenter/>
  </Border>
</ControlTemplate>
"@
$ctx.Template = [System.Windows.Markup.XamlReader]::Parse($ctxTplXaml)

# 系统菜单项模板悬停时用浅色系统高亮，在深色菜单上非常刺眼，整块换掉
$miTplXaml = @"
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="MenuItem">
  <Border x:Name="bd" Background="Transparent" CornerRadius="5" Padding="14,7">
    <ContentPresenter ContentSource="Header" VerticalAlignment="Center"/>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsHighlighted" Value="True">
      <Setter TargetName="bd" Property="Background" Value="$($theme.cardHover)"/>
    </Trigger>
    <Trigger Property="IsEnabled" Value="False">
      <Setter Property="Opacity" Value="0.45"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
"@
$miTpl = [System.Windows.Markup.XamlReader]::Parse($miTplXaml)
foreach ($mi in @($miOpen, $miAdmin, $miCopy)) {
    $mi.Foreground = New-Brush $theme.text
    $mi.Background = New-Brush $theme.card
    $mi.Template = $miTpl
    $mi.FocusVisualStyle = $null
    $mi.FontSize = 12.5
}

$ctx.Add_Opened({ param($s, $e) $script:ctxTarget = $s.PlacementTarget.Tag })
$miOpen.Add_Click({
    $p = [string]$script:ctxTarget
    if ($p) { Start-Process explorer.exe -ArgumentList ('/select,"' + $p + '"') }
})
$miAdmin.Add_Click({
    $p = [string]$script:ctxTarget
    if ($p) { try { Start-Process -FilePath $p -Verb RunAs } catch { } }
})
$miCopy.Add_Click({
    $p = [string]$script:ctxTarget
    if ($p) { Set-Clipboard -Value $p }
})

# 顺序：配置里的组优先级，其次目录实际存在的其它组
$configured = @()
foreach ($g in $cfg.groups) { $configured += [string]$g.name }
$colorMap = @{}
foreach ($g in $cfg.groups) { $colorMap[[string]$g.name] = [string]$g.color }

# 自定义页存下来的显示名和组内顺序
$namesMap = @{}
if ($cfg.names) { foreach ($p in $cfg.names.PSObject.Properties) { $namesMap[$p.Name] = [string]$p.Value } }
$orderMap = @{}
if ($cfg.order) { foreach ($p in $cfg.order.PSObject.Properties) { $orderMap[$p.Name] = @($p.Value | ForEach-Object { [string]$_ }) } }

$groupDirs = @()
Write-Trace ("toolsRoot={0} exists={1}" -f $root, (Test-Path -LiteralPath $root))
if (Test-Path -LiteralPath $root) {
    $allDirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($n in $configured) {
        $hit = $allDirs | Where-Object { $_.Name -eq $n } | Select-Object -First 1
        if ($hit) { $groupDirs += $hit }
    }
    foreach ($d in $allDirs) {
        if ($groupDirs -notcontains $d) { $groupDirs += $d }
    }
}

# 一次把两层目录里的文件全读出来再分组：机械盘上每多走一次目录就是一次寻道。
$fileMap = @{}
foreach ($fi in @(Get-ChildItem -LiteralPath $root -File -Recurse -Depth 1 -ErrorAction SilentlyContinue)) {
    if ($exts -notcontains $fi.Extension.ToLower()) { continue }
    $pn = $fi.DirectoryName
    if (-not $fileMap.ContainsKey($pn)) { $fileMap[$pn] = New-Object System.Collections.ArrayList }
    [void]$fileMap[$pn].Add($fi)
}

# 自动识别：工具根目录下的每个子文件夹就是一个分组，不需要写进配置。
# 配置里的组只负责排序和指定颜色；磁盘上多出来的文件夹照样会被收进来。
$autoPalette = @('#4C8DFF', '#8C6BFF', '#FF8A3D', '#2FD4A0', '#FF5C8A', '#E0B44F', '#4FD1C5', '#9AA5B1')
$autoColorIdx = 0
function Get-GroupColor([string]$name) {
    if ($colorMap.ContainsKey($name)) { return $colorMap[$name] }
    $c = $autoPalette[$script:autoColorIdx % $autoPalette.Count]
    $script:autoColorIdx++
    return $c
}

function Sort-GroupFiles($files, $ord) {
    if ($ord.Count -eq 0) { return @($files) }
    return @($files | Sort-Object @{ Expression = { $i = [Array]::IndexOf($ord, $_.Name); if ($i -lt 0) { 9999 } else { $i } } }, Name)
}

$sections = New-Object System.Collections.ArrayList
Write-Trace ("scan: dirs={0} fileMap={1}" -f $groupDirs.Count, $fileMap.Count)
foreach ($dir in $groupDirs) {
    $files = @()
    if ($fileMap.ContainsKey($dir.FullName)) { $files = @($fileMap[$dir.FullName] | Sort-Object Name) }
    # 自定义页调整过的组内顺序优先，没列到的按名字排在后面
    $ord = @()
    if ($orderMap.ContainsKey($dir.Name)) { $ord = @($orderMap[$dir.Name]) }
    $files = Sort-GroupFiles $files $ord
    if ($files.Count -eq 0) { continue }
    [void]$sections.Add([pscustomobject]@{
        Name = $dir.Name; Color = (Get-GroupColor $dir.Name); Files = $files
    })
}

# 直接丢在根目录、没进任何文件夹的工具同样要看得见，否则「放进去了却不显示」最费解
$looseFiles = @()
if ($fileMap.ContainsKey($root)) { $looseFiles = @($fileMap[$root] | Sort-Object Name) }
if ($looseFiles.Count -gt 0) {
    $looseName = if ($cfg.ungrouped) { [string]$cfg.ungrouped } else { '未分组' }
    $ord = @()
    if ($orderMap.ContainsKey($looseName)) { $ord = @($orderMap[$looseName]) }
    $looseFiles = Sort-GroupFiles $looseFiles $ord
    [void]$sections.Add([pscustomobject]@{
        Name = $looseName; Color = (Get-GroupColor $looseName); Files = $looseFiles
    })
}

# 一组磁贴的构建。拆成函数是为了分批建：37 个磁贴一次性建完要 1.5s 以上，
# 那段时间窗口是空白的，所以前两组同步建（撑住首屏），剩下的等窗口出来再补。
function Add-ToolGroup($sec) {
    $files = @($sec.Files)
    $gname = $sec.Name
    $color = $sec.Color

    $gsp = New-Object System.Windows.Controls.StackPanel
    $gsp.Margin = '0,4,0,10'
    $ginfo = [pscustomobject]@{
        Panel = $gsp
        Tiles = (New-Object System.Collections.ArrayList)
    }

    $hrow = New-Object System.Windows.Controls.Grid
    $hrow.Margin = '0,0,0,9'
    foreach ($w in @('Auto', '*', 'Auto')) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = $w
        $hrow.ColumnDefinitions.Add($cd)
    }

    $bar = New-Object System.Windows.Controls.Border
    $bar.Width = 3; $bar.Height = 12; $bar.CornerRadius = '2'
    $bar.Background = New-Brush $color
    $bar.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($bar, 0)
    $hrow.Children.Add($bar) | Out-Null

    $tt = New-Object System.Windows.Controls.TextBlock
    $tt.Text = $gname
    $tt.FontFamily = 'Microsoft YaHei UI'
    $tt.FontSize = 12.5
    $tt.Foreground = $fgGroup
    $tt.Margin = '8,0,0,0'
    $tt.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($tt, 1)
    $hrow.Children.Add($tt) | Out-Null

    $cnt = New-Object System.Windows.Controls.TextBlock
    $cnt.Text = [string]$files.Count
    $cnt.FontFamily = 'Microsoft YaHei UI'
    $cnt.FontSize = 10.5
    $cnt.Foreground = $fgFaint
    $cnt.VerticalAlignment = 'Center'
    $cnt.Margin = '6,0,4,0'
    [System.Windows.Controls.Grid]::SetColumn($cnt, 2)
    $hrow.Children.Add($cnt) | Out-Null

    $gsp.Children.Add($hrow) | Out-Null
    $wrap = New-Object System.Windows.Controls.WrapPanel
    if (-not $script:firstWrap) { $script:firstWrap = $wrap }

    foreach ($f in $files) {
        $rawName = [IO.Path]::GetFileNameWithoutExtension($f.Name)
        $name = Get-DisplayName $f.Name
        # 自定义显示名优先于从文件名推出来的名字
        $nameKey = "$gname/$($f.Name)"
        if ($namesMap.ContainsKey($nameKey)) { $name = $namesMap[$nameKey] }

        $tile = New-Object System.Windows.Controls.Border
        $tile.Width = $tileCfg.width
        $tile.Height = $tileCfg.height
        $tile.CornerRadius = [string]$tileCfg.radius
        $tile.Background = $bgCard
        $tile.BorderBrush = $bdCard
        $tile.BorderThickness = '1'
        $tile.Margin = '0,0,8,8'
        $tile.Cursor = 'Hand'
        $tile.Tag = $f.FullName

        $inner = New-Object System.Windows.Controls.StackPanel
        $inner.VerticalAlignment = 'Center'
        $inner.HorizontalAlignment = 'Center'

        # 图标不再同步取：37 个快捷方式 extract 一遍要 700ms 以上，那段时间窗口是空的。
        # 先摆同尺寸占位块，窗口出来以后由 Pump-Icons 逐批补图。
        $iconHost = New-Object System.Windows.Controls.Grid
        $iconHost.Width = $tileCfg.icon
        $iconHost.Height = $tileCfg.icon
        $iconHost.Margin = '0,0,0,6'
        $ph = New-Object System.Windows.Controls.Border
        $ph.CornerRadius = '7'
        $ph.Background = New-Brush '#23232D'
        $ph.Opacity = 0.55
        $iconHost.Children.Add($ph) | Out-Null
        $img = New-Object System.Windows.Controls.Image
        $img.Stretch = 'Uniform'
        $img.Visibility = 'Collapsed'
        [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, [System.Windows.Media.BitmapScalingMode]::HighQuality)
        $iconHost.Children.Add($img) | Out-Null
        $inner.Children.Add($iconHost) | Out-Null
        [void]$script:iconQueue.Add([pscustomobject]@{ Img = $img; Ph = $ph; Path = $f.FullName })

        $lb = New-Object System.Windows.Controls.TextBlock
        $lb.Text = $name
        $lb.FontFamily = 'Microsoft YaHei UI'
        $lb.FontSize = 10.5
        $lb.Foreground = $fgName
        $lb.TextAlignment = 'Center'
        $lb.TextWrapping = 'Wrap'
        $lb.TextTrimming = 'CharacterEllipsis'
        $lb.MaxWidth = ($tileCfg.width - 12)
        $lb.MaxHeight = 28
        $lb.ClipToBounds = $true
        $inner.Children.Add($lb) | Out-Null

        $tile.Child = $inner
        $tile.ToolTip = $rawName

        $tile.ContextMenu = $ctx
        $tile.Add_MouseEnter({ param($s, $e) $s.Background = $bgCardHover; if ($script:focusTile -ne $s) { $s.BorderBrush = $bdCardHover } })
        $tile.Add_MouseLeave({ param($s, $e) $s.Background = $bgCard; if ($script:focusTile -ne $s) { $s.BorderBrush = $bdCard; $s.BorderThickness = '1' } })
        $tile.Add_MouseLeftButtonUp({ param($s, $e) Start-Tool $s.Tag })

        $wrap.Children.Add($tile) | Out-Null
        $entry = [pscustomobject]@{ Tile = $tile; Name = "$rawName $name" }
        [void]$script:allTiles.Add($entry)
        [void]$ginfo.Tiles.Add($entry)
        $script:total++
    }

    $gsp.Children.Add($wrap) | Out-Null
    $body.Children.Add($gsp) | Out-Null
    [void]$script:groups.Add($ginfo)
    Write-Trace ("group {0}: {1} items" -f $gname, $files.Count)
}

$script:total = 0
$script:groupQueue = New-Object System.Collections.ArrayList
$builtGroups = 0
# 前两组同步建，剩下的排队
foreach ($sec in $sections) {
    if ($builtGroups -lt 2) { Add-ToolGroup $sec }
    else { [void]$script:groupQueue.Add($sec) }
    $builtGroups++
}

function Update-Counts {
    $countText.Text = [string]$script:total
    # 胶囊上只留数字，四位并排时省地方；完整说明放悬停提示里
    $islandCount.Text = if ($script:total -gt 0) { [string]$script:total } else { '' }
    $island.ToolTip = '单击展开 · 右键更多' + $(if ($script:total -gt 0) { "`n共 $($script:total) 个工具" } else { '' })
}
Update-Counts

function Pump-Groups {
    if ($script:groupQueue.Count -gt 0) {
        $sec = $script:groupQueue[0]
        $script:groupQueue.RemoveAt(0)
        Add-ToolGroup $sec
        Update-Counts
    }
    if ($script:groupQueue.Count -gt 0) {
        $win.Dispatcher.BeginInvoke([Action]{ Pump-Groups },
            [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
}

# ---------------------------------------------------------------- 自定义页
# 设计取舍：不引入第二个窗口，直接在同一个面板里切换视图。
# 内存里维护一份“草稿”（分组 + 工具），点保存时一次性落盘：写 config.json、
# 建/改/删目录、移动或回收文件，然后重启自己让改动立即生效。

$script:themePresets = [ordered]@{
    '深色' = [ordered]@{
        background = '#131317'; border = '#2A2A36'; card = '#1B1B22'; cardHover = '#262631'
        cardBorder = '#212129'; cardBorderHover = '#34344A'; text = '#DDDDE6'; muted = '#7B7B8A'
        faint = '#43434F'; input = '#1C1C23'; scrollbar = '#3A3A46'; accent = '#4C8DFF'; danger = '#FF5C5C'
    }
    '浅色' = [ordered]@{
        background = '#F2F3F5'; border = '#DCDEE3'; card = '#FFFFFF'; cardHover = '#E9ECF2'
        cardBorder = '#E4E7EC'; cardBorderHover = '#C6CCD8'; text = '#24262C'; muted = '#6B7280'
        faint = '#A6ACB8'; input = '#FFFFFF'; scrollbar = '#C6CBD4'; accent = '#3B7DD8'; danger = '#D9483F'
    }
    '墨绿' = [ordered]@{
        background = '#0F1614'; border = '#22322D'; card = '#152220'; cardHover = '#1D302B'
        cardBorder = '#1B2A26'; cardBorderHover = '#2C443C'; text = '#D6E4DE'; muted = '#7C958C'
        faint = '#41544D'; input = '#142120'; scrollbar = '#2E443B'; accent = '#35C08A'; danger = '#E0655C'
    }
    '米白' = [ordered]@{
        background = '#EDE7DC'; border = '#D8CFBF'; card = '#F8F4EC'; cardHover = '#EFE8DB'
        cardBorder = '#DED5C6'; cardBorderHover = '#C4B8A4'; text = '#3A332A'; muted = '#7D7261'
        faint = '#B3A896'; input = '#FBF8F2'; scrollbar = '#CFC4B2'; accent = '#B4763A'; danger = '#B5503F'
    }
}

$script:sizePresets = [ordered]@{
    '小' = [ordered]@{ width = 84;  height = 92;  icon = 30; radius = 10 }
    '中' = [ordered]@{ width = 96;  height = 104; icon = 34; radius = 11 }
    '大' = [ordered]@{ width = 112; height = 120; icon = 40; radius = 12 }
}

$script:groupColors = @('#4C8DFF', '#8C6BFF', '#FF8A3D', '#2FD4A0', '#FF5C8A', '#E0B44F', '#4FD1C5', '#9AA5B1')

# 当前主题 / 尺寸：按配置里的值反推是哪一个预设
$script:draftTheme = '深色'
foreach ($k in $script:themePresets.Keys) {
    if ([string]$theme.background -eq $script:themePresets[$k].background) { $script:draftTheme = $k }
}
$script:draftSize = '中'
foreach ($k in $script:sizePresets.Keys) {
    if ([int]$tileCfg.width -eq [int]$script:sizePresets[$k].width) { $script:draftSize = $k }
}

$script:editing       = $false
$script:draftGroups   = New-Object System.Collections.ArrayList
$script:draftTools    = New-Object System.Collections.ArrayList
$script:currentGroup  = ''
$script:pendingGroups = New-Object System.Collections.ArrayList   # 待移入回收站的组
$script:pendingFiles  = New-Object System.Collections.ArrayList   # 待移入回收站的文件

# ------------------------------------------------------------------ 弹窗
# 不用系统 MessageBox / VB InputBox：那两个灰白框在深色面板上极其突兀，
# 浅色主题下也对不上边角。这里做一套同风格弹窗，颜色全部取自当前主题。
function New-DialogShell([string]$title) {
    $d = New-Object System.Windows.Window
    $d.WindowStyle = 'None'
    $d.AllowsTransparency = $true
    $d.Background = 'Transparent'
    $d.ShowInTaskbar = $false
    $d.ResizeMode = 'NoResize'
    $d.WindowStartupLocation = 'CenterOwner'
    $d.Topmost = $true
    try { $d.Owner = $win } catch { }

    $bd = New-Object System.Windows.Controls.Border
    $bd.CornerRadius = '14'
    $bd.BorderThickness = '1'
    $bd.Background = New-Brush $theme.card
    $bd.BorderBrush = New-Brush $theme.border
    $bd.Padding = '20,16,20,16'
    $shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $shadow.BlurRadius = 26; $shadow.ShadowDepth = 0; $shadow.Opacity = 0.45
    $shadow.Color = [System.Windows.Media.Color]::FromRgb(0, 0, 0)
    $bd.Effect = $shadow
    $d.Content = $bd

    $sp = New-Object System.Windows.Controls.StackPanel
    $bd.Child = $sp

    if ($title) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $title
        $t.FontFamily = 'Microsoft YaHei UI'
        $t.FontSize = 12.5
        $t.Foreground = New-Brush $theme.muted
        $t.Margin = '0,0,0,8'
        [void]$sp.Children.Add($t)
    }
    return @{ Win = $d; Stack = $sp }
}

function New-DialogButton([string]$text, [bool]$primary) {
    $b = New-Object System.Windows.Controls.Border
    $b.CornerRadius = '9'
    $b.Padding = '15,6,15,6'
    $b.Cursor = 'Hand'
    $b.Margin = '8,0,0,0'
    if ($primary) { $b.Background = New-Brush $theme.accent } else { $b.Background = New-Brush $theme.input }
    $b.BorderThickness = '1'
    if ($primary) { $b.BorderBrush = New-Brush $theme.accent } else { $b.BorderBrush = New-Brush $theme.border }
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $text
    $tb.FontFamily = 'Microsoft YaHei UI'
    $tb.FontSize = 12.5
    if ($primary) { $tb.Foreground = New-Brush '#FFFFFF' } else { $tb.Foreground = New-Brush $theme.text }
    $b.Child = $tb
    return $b
}

function New-DialogText([string]$text, [string]$size = '13', [string]$color = '') {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $text
    $t.TextWrapping = 'Wrap'
    $t.FontFamily = 'Microsoft YaHei UI'
    $t.FontSize = [double]$size
    $t.LineHeight = 21
    if ($color) { $t.Foreground = New-Brush $color } else { $t.Foreground = New-Brush $theme.text }
    return $t
}

function New-DialogRow {
    $r = New-Object System.Windows.Controls.StackPanel
    $r.Orientation = 'Horizontal'
    $r.HorizontalAlignment = 'Right'
    $r.Margin = '0,16,0,0'
    return $r
}

function Show-Msg([string]$text, [string]$kind = 'Info') {
    $sh = New-DialogShell ''
    $sh.Win.Width = 400
    $sh.Win.SizeToContent = 'Height'

    $body = New-DialogText $text
    $body.Width = 348
    [void]$sh.Stack.Children.Add($body)

    $row = New-DialogRow
    [void]$sh.Stack.Children.Add($row)

    $script:dialogAnswer = 'No'
    $sh.Win.Add_PreviewKeyDown({
        param($s, $e)
        if ($e.Key -eq 'Escape') {
            $script:dialogAnswer = 'No'; $sh.Win.Close(); $e.Handled = $true
        } elseif ($e.Key -eq 'Enter') {
            if ($kind -eq 'Ask') { $script:dialogAnswer = 'Yes' }
            $sh.Win.Close(); $e.Handled = $true
        }
    })

    if ($kind -eq 'Ask') {
        $no = New-DialogButton '取消' $false
        $yes = New-DialogButton '确定' $true
        $no.Add_MouseLeftButtonUp({ $script:dialogAnswer = 'No'; $sh.Win.Close() })
        $yes.Add_MouseLeftButtonUp({ $script:dialogAnswer = 'Yes'; $sh.Win.Close() })
        [void]$row.Children.Add($no)
        [void]$row.Children.Add($yes)
    } else {
        $ok = New-DialogButton '知道了' $true
        $ok.Add_MouseLeftButtonUp({ $sh.Win.Close() })
        [void]$row.Children.Add($ok)
    }

    [void]$sh.Win.ShowDialog()
    if ($kind -eq 'Ask') { return $script:dialogAnswer }
}

function Ask-Text([string]$prompt, [string]$default = '') {
    $sh = New-DialogShell ''
    $sh.Win.Width = 400
    $sh.Win.SizeToContent = 'Height'

    $lb = New-DialogText $prompt '12.5' $theme.text
    $lb.Width = 348
    $lb.Margin = '0,0,0,2'
    [void]$sh.Stack.Children.Add($lb)

    $box = New-Object System.Windows.Controls.TextBox
    $box.Text = $default
    $box.FontFamily = 'Microsoft YaHei UI'
    $box.FontSize = 13.5
    $box.Padding = '10,8,10,8'
    $box.Margin = '0,10,0,0'
    $box.BorderThickness = '1'
    $box.Background = New-Brush $theme.input
    $box.Foreground = New-Brush $theme.text
    $box.BorderBrush = New-Brush $theme.border
    $box.CaretBrush = New-Brush $theme.text
    $box.SelectionBrush = New-Brush $theme.accent
    [void]$sh.Stack.Children.Add($box)

    $row = New-DialogRow
    [void]$sh.Stack.Children.Add($row)

    $script:dialogText = $null
    $no = New-DialogButton '取消' $false
    $yes = New-DialogButton '确定' $true
    $no.Add_MouseLeftButtonUp({ $sh.Win.Close() })
    $yes.Add_MouseLeftButtonUp({ $script:dialogText = $box.Text; $sh.Win.Close() })
    [void]$row.Children.Add($no)
    [void]$row.Children.Add($yes)

    $box.Add_PreviewKeyDown({
        param($s, $e)
        if ($e.Key -eq 'Enter') { $script:dialogText = $box.Text; $sh.Win.Close(); $e.Handled = $true }
        elseif ($e.Key -eq 'Escape') { $sh.Win.Close(); $e.Handled = $true }
    })

    $sh.Win.Add_Loaded({ $box.Focus() | Out-Null; $box.SelectAll() })
    [void]$sh.Win.ShowDialog()
    return $script:dialogText
}

# 启动失败不能装作没事：快捷方式指向的程序被删了、盘没插上，都要说清楚
function Start-Tool([string]$path) {
    if (-not $path) { return }
    try {
        Start-Process -FilePath $path
    } catch {
        Show-Msg ("启动失败：`n$path`n`n" + $_.Exception.Message) 'Error'
        return
    }
    if ($cfg.closeOnLaunch) { $win.Close() }
}

function Recycle-File([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
        $path, 'OnlyErrorDialogs', 'SendToRecycleBin')
}

function Recycle-Dir([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory(
        $path, 'OnlyErrorDialogs', 'SendToRecycleBin')
}

# 从磁盘重新读一遍，作为编辑草稿。这样即使面板开着时外面改过文件，进来看到的也是实况。
function Load-EditState {
    $script:draftGroups.Clear()
    $script:draftTools.Clear()
    $script:pendingGroups.Clear()
    $script:pendingFiles.Clear()

    foreach ($d in $groupDirs) {
        $c = if ($colorMap.ContainsKey($d.Name)) { $colorMap[$d.Name] } else { $theme.accent }
        [void]$script:draftGroups.Add([pscustomobject]@{
            Name = $d.Name; OrigName = $d.Name; Color = $c; Path = $d.FullName; IsNew = $false
        })
    }

    foreach ($g in $script:draftGroups) {
        $ord = @()
        if ($orderMap.ContainsKey($g.Name)) { $ord = @($orderMap[$g.Name]) }
        $fs = @(Get-ChildItem -LiteralPath $g.Path -File -ErrorAction SilentlyContinue |
                Where-Object { $exts -contains $_.Extension.ToLower() } | Sort-Object Name)
        if ($ord.Count -gt 0) {
            $fs = @($fs | Sort-Object @{ Expression = { $i = [Array]::IndexOf($ord, $_.Name); if ($i -lt 0) { 9999 } else { $i } } }, Name)
        }
        foreach ($f in $fs) {
            $disp = Get-DisplayName $f.Name
            $k = "$($g.Name)/$($f.Name)"
            if ($namesMap.ContainsKey($k)) { $disp = $namesMap[$k] }
            [void]$script:draftTools.Add([pscustomobject]@{
                Group = $g.Name; Name = $f.Name; Display = $disp
                Dir = $g.Path; OrigDir = $g.Path; Source = $f.FullName
                IsNew = $false; Removed = $false
            })
        }
    }

    if ($script:draftGroups.Count -gt 0) { $script:currentGroup = $script:draftGroups[0].Name }
    else { $script:currentGroup = '' }
}

function New-GroupItem($g) {
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = 'Horizontal'
    $bar = New-Object System.Windows.Controls.Border
    $bar.Width = 3; $bar.Height = 13; $bar.CornerRadius = '2'
    $bar.Background = New-Brush $g.Color
    $bar.VerticalAlignment = 'Center'
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $g.Name
    $tb.Margin = '8,0,0,0'
    $tb.FontFamily = 'Microsoft YaHei UI'
    $tb.FontSize = 12.5
    $tb.VerticalAlignment = 'Center'
    [void]$sp.Children.Add($bar)
    [void]$sp.Children.Add($tb)
    return $sp
}

function New-ToolItem($t) {
    $sp = New-Object System.Windows.Controls.StackPanel
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $t.Display
    $tb.FontFamily = 'Microsoft YaHei UI'
    $tb.FontSize = 12.5
    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = $t.Name
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 10.5
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,1,0,0'
    [void]$sp.Children.Add($tb)
    [void]$sp.Children.Add($sub)
    return $sp
}

function Refresh-GroupList {
    $groupList.Items.Clear()
    foreach ($g in $script:draftGroups) {
        [void]$groupList.Items.Add((New-GroupItem $g))
    }
    if ($script:currentGroup) {
        $idx = -1
        for ($i = 0; $i -lt $script:draftGroups.Count; $i++) {
            if ($script:draftGroups[$i].Name -eq $script:currentGroup) { $idx = $i; break }
        }
        if ($idx -ge 0) { $groupList.SelectedIndex = $idx }
    }
}

function Pump-Icons([int]$batch = 3) {
    # 每批只取 3 个，取完让出线程，界面始终可交互
    for ($i = 0; $i -lt $batch -and $script:iconQueue.Count -gt 0; $i++) {
        $it = $script:iconQueue[0]
        $script:iconQueue.RemoveAt(0)
        try {
            $src = Get-TileIcon $it.Path
            if ($src) {
                $it.Img.Source = $src
                $it.Img.Opacity = 0.0
                $it.Img.Visibility = 'Visible'
                $it.Ph.Visibility = 'Collapsed'
                # 160ms 淡入，让图标是“长出来”的，而不是一格格蹦出来
                $an = New-Object System.Windows.Media.Animation.DoubleAnimation(0.0, 1.0, [System.TimeSpan]::FromMilliseconds(160))
                $it.Img.BeginAnimation([System.Windows.Controls.Image]::OpacityProperty, $an)
            } else {
                # 取不到图标就留一块淡色占位，比整格塌陷整齐
                $it.Ph.Opacity = 0.22
            }
        } catch { }
    }
    if ($script:iconQueue.Count -gt 0) {
        $win.Dispatcher.BeginInvoke([Action]{ Pump-Icons 3 },
            [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    } else {
        Write-Trace ("icons done hit={0} miss={1}" -f $script:iconHits, $script:iconMiss)
    }
}

function Refresh-ToolList {
    $toolList.Items.Clear()
    $cur = $script:currentGroup
    if (-not $cur) { $toolsTitle.Text = '工具'; return }
    $items = @($script:draftTools | Where-Object { $_.Group -eq $cur })
    $toolsTitle.Text = "工具 · $cur（$($items.Count)）"
    if ($items.Count -eq 0) {
        $hint = New-Object System.Windows.Controls.TextBlock
        $hint.Text = "这个分组还是空的`n点下方「添加工具」把快捷方式放进来"
        $hint.FontFamily = 'Microsoft YaHei UI'
        $hint.FontSize = 12
        $hint.LineHeight = 22
        $hint.Foreground = New-Brush $theme.muted
        $hint.Margin = '2,10,0,0'
        [void]$toolList.Items.Add($hint)
        return
    }
    foreach ($t in $items) { [void]$toolList.Items.Add((New-ToolItem $t)) }
}

function Update-Dots {
    $themeDots.Children.Clear()
    foreach ($k in $script:themePresets.Keys) {
        $sel = ($k -eq $script:draftTheme)
        $b = New-Object System.Windows.Controls.Border
        $b.Width = 38; $b.Height = 22; $b.CornerRadius = '7'; $b.Margin = '0,0,6,0'
        $b.Background = New-Brush $script:themePresets[$k].background
        $b.BorderBrush = if ($sel) { New-Brush $theme.text } else { New-Brush $theme.border }
        $b.BorderThickness = '2'
        $b.Cursor = 'Hand'
        $b.ToolTip = $k
        $b.Tag = $k
        # 里面放一根主色小条，背景+主色一起看，才分得清深色与浅色
        $strip = New-Object System.Windows.Controls.Border
        $strip.Width = 16; $strip.Height = 4; $strip.CornerRadius = '2'
        $strip.Background = New-Brush $script:themePresets[$k].accent
        $strip.HorizontalAlignment = 'Center'; $strip.VerticalAlignment = 'Center'
        $strip.IsHitTestVisible = $false
        $b.Child = $strip
        $b.Add_MouseLeftButtonUp({ param($s, $e) $script:draftTheme = [string]$s.Tag; Update-Dots })
        [void]$themeDots.Children.Add($b)
    }

    $sizeDots.Children.Clear()
    foreach ($k in $script:sizePresets.Keys) {
        $sel = ($k -eq $script:draftSize)
        $b = New-Object System.Windows.Controls.Border
        $b.Width = 36; $b.Height = 24; $b.CornerRadius = '7'; $b.Margin = '0,0,6,0'
        $b.Background = if ($sel) { New-Brush $theme.accent } else { New-Brush $theme.input }
        $b.BorderBrush = New-Brush $theme.border
        $b.BorderThickness = '1'
        $b.Cursor = 'Hand'
        $b.Tag = $k
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $k; $t.FontSize = 11.5; $t.FontFamily = 'Microsoft YaHei UI'
        $t.Foreground = if ($sel) { New-Brush '#FFFFFF' } else { New-Brush $theme.muted }
        $t.HorizontalAlignment = 'Center'; $t.VerticalAlignment = 'Center'
        $b.Child = $t
        $b.Add_MouseLeftButtonUp({ param($s, $e) $script:draftSize = [string]$s.Tag; Update-Dots })
        [void]$sizeDots.Children.Add($b)
    }
}

function Enter-Edit {
    Write-Trace 'enter-edit: start'
    Load-EditState
    $script:editing = $true
    $mainScroll.Visibility = 'Collapsed'
    $settingsRoot.Visibility = 'Visible'
    Refresh-GroupList
    Refresh-ToolList
    Update-Dots
    $editGlyph.Foreground = New-Brush $theme.accent
    Write-Trace 'enter-edit: done'
}

function Exit-Edit {
    $script:editing = $false
    $settingsRoot.Visibility = 'Collapsed'
    $mainScroll.Visibility = 'Visible'
    $editGlyph.Foreground = New-Brush $theme.muted
}

$groupList.Add_SelectionChanged({
    $i = $groupList.SelectedIndex
    if ($i -ge 0 -and $i -lt $script:draftGroups.Count) {
        $script:currentGroup = $script:draftGroups[$i].Name
        Refresh-ToolList
    }
})

# 标题栏整块可拖动，但按钮得先把自己摘出来，否则按下就被 DragMove 抢走，收不到抬起
foreach ($b in @($editBtn, $closeBtn)) {
    $b.Add_PreviewMouseLeftButtonDown({ param($s, $e) $e.Handled = $true })
}

$editBtn.Add_MouseLeftButtonUp({ Write-Trace 'edit btn up'; if ($script:editing) { Exit-Edit } else { Enter-Edit } })
$cancelEditBtn.Add_Click({ Exit-Edit })

# 新建分组
$addGroupBtn.Add_Click({
    Write-Trace 'add-group click'
    $n = Ask-Text '新分组名称：'
    Write-Trace ('ask-text returned: ' + $n)
    if (-not $n) { return }
    $n = $n.Trim()
    if (-not $n) { return }
    foreach ($g in $script:draftGroups) {
        if ($g.Name -eq $n) { Show-Msg "已存在同名分组：$n" 'Error'; return }
    }
    $newPath = Join-Path $root $n
    [void]$script:draftGroups.Add([pscustomobject]@{
        Name = $n; OrigName = ''; Color = $theme.accent; Path = $newPath; IsNew = $true
    })
    $script:currentGroup = $n
    Refresh-GroupList
    Refresh-ToolList
})

# 删除分组
$delGroupBtn.Add_Click({
    $g = $script:draftGroups | Where-Object { $_.Name -eq $script:currentGroup } | Select-Object -First 1
    if (-not $g) { return }
    $n = @($script:draftTools | Where-Object { $_.Group -eq $g.Name }).Count
    $ans = Show-Msg ("确定删除分组「{0}」吗？`n`n它下面的 {1} 个工具会一起移到回收站，保存后才真正执行。" -f $g.Name, $n) 'Ask'
    if ($ans -ne 'Yes') { return }
    if (-not $g.IsNew) { [void]$script:pendingGroups.Add($g.Path) }
    $script:draftGroups.Remove($g)
    foreach ($t in @($script:draftTools | Where-Object { $_.Group -eq $g.Name })) {
        $script:draftTools.Remove($t)
        if (-not $t.IsNew) { [void]$script:pendingFiles.Add($t.Source) }
    }
    if ($script:draftGroups.Count -gt 0) { $script:currentGroup = $script:draftGroups[0].Name }
    else { $script:currentGroup = '' }
    Refresh-GroupList
    Refresh-ToolList
})

# 改分组颜色：右键分组条弹出调色板（4×2 色块，当前色带描边）
$colorCtx = New-Object System.Windows.Controls.ContextMenu
$colorCtx.Background = New-Brush $theme.card
$colorCtx.BorderThickness = '0'
$colorCtx.Padding = '5'
$colorCtx.HasDropShadow = $false
$colorCtx.FocusVisualStyle = $null
$colorCtx.Template = [System.Windows.Markup.XamlReader]::Parse(@"
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ContextMenu">
  <Border Background="$($theme.card)" BorderBrush="$($theme.border)" BorderThickness="1" CornerRadius="9" Padding="8">
    <ItemsPresenter/>
  </Border>
</ControlTemplate>
"@)

$colorHost = New-Object System.Windows.Controls.StackPanel
$colorTitle = New-Object System.Windows.Controls.TextBlock
$colorTitle.Text = '分组颜色'
$colorTitle.FontFamily = 'Microsoft YaHei UI'
$colorTitle.FontSize = 10.5
$colorTitle.Foreground = New-Brush $theme.muted
$colorTitle.Margin = '2,0,0,6'
[void]$colorHost.Children.Add($colorTitle)
$colorWrap = New-Object System.Windows.Controls.WrapPanel
$colorWrap.Width = 108
[void]$colorHost.Children.Add($colorWrap)
[void]$colorCtx.Items.Add($colorHost)

function Update-ColorSwatches {
    $colorWrap.Children.Clear()
    $g = $script:draftGroups | Where-Object { $_.Name -eq $script:currentGroup } | Select-Object -First 1
    $curColor = if ($g) { [string]$g.Color } else { '' }
    foreach ($c in $script:groupColors) {
        $sw = New-Object System.Windows.Controls.Border
        $sw.Width = 22; $sw.Height = 22; $sw.CornerRadius = '6'
        $sw.Margin = '0,0,4,4'
        $sw.Background = New-Brush $c
        $sw.Tag = $c
        $sw.Cursor = 'Hand'
        $sw.ToolTip = $c
        if ($curColor -and $c -eq $curColor) {
            $sw.BorderBrush = New-Brush $theme.text
            $sw.BorderThickness = '2'
        } else {
            $sw.BorderBrush = New-Brush $theme.border
            $sw.BorderThickness = '1'
        }
        $sw.Add_MouseLeftButtonUp({
            param($s, $e)
            $gg = $script:draftGroups | Where-Object { $_.Name -eq $script:currentGroup } | Select-Object -First 1
            if ($gg) { $gg.Color = [string]$s.Tag; Refresh-GroupList; Update-ColorSwatches }
            $colorCtx.IsOpen = $false
        })
        [void]$colorWrap.Children.Add($sw)
    }
}
Update-ColorSwatches
$colorCtx.Add_Opened({ Update-ColorSwatches })
$groupList.ContextMenu = $colorCtx

# 添加工具：选文件后按类型处理——快捷方式和网址直接复制，exe 生成一个快捷方式
$addToolBtn.Add_Click({
    if (-not $script:currentGroup) { Show-Msg '请先选择一个分组' 'Error'; return }
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = '选择要加入的工具'
    $dlg.Filter = '快捷方式与程序|*.lnk;*.url;*.exe;*.ps1|所有文件|*.*'
    $dlg.Multiselect = $true
    if ($dlg.ShowDialog() -ne $true) { return }
    $g = $script:draftGroups | Where-Object { $_.Name -eq $script:currentGroup } | Select-Object -First 1
    $added = 0
    foreach ($src in $dlg.FileNames) {
        $fname = [IO.Path]::GetFileName($src)
        $ext = [IO.Path]::GetExtension($src).ToLower()
        if ($ext -eq '.exe') { $fname = [IO.Path]::GetFileNameWithoutExtension($src) + '.lnk' }
        $disp = Get-DisplayName $fname
        [void]$script:draftTools.Add([pscustomobject]@{
            Group = $g.Name; Name = $fname; Display = $disp
            Dir = $g.Path; OrigDir = ''; Source = $src
            IsNew = $true; Removed = $false
        })
        $added++
    }
    if ($added -gt 0) { Refresh-ToolList }
})

function Get-SelectedTool {
    $i = $toolList.SelectedIndex
    if ($i -lt 0) { return $null }
    $items = @($script:draftTools | Where-Object { $_.Group -eq $script:currentGroup })
    if ($i -ge $items.Count) { return $null }
    return $items[$i]
}

# 重命名显示名（不动文件名）
$renameBtn.Add_Click({
    $t = Get-SelectedTool
    if (-not $t) { Show-Msg '先在右边选一个工具' 'Error'; return }
    $n = Ask-Text "给「$($t.Name)」显示成什么名字：" $t.Display
    if ($null -eq $n) { return }
    $n = $n.Trim()
    if (-not $n) { return }
    $t.Display = $n
    Refresh-ToolList
})

$upBtn.Add_Click({
    $t = Get-SelectedTool
    if (-not $t) { return }
    $idx = $script:draftTools.IndexOf($t)
    for ($j = $idx - 1; $j -ge 0; $j--) {
        if ($script:draftTools[$j].Group -eq $t.Group) {
            $script:draftTools.RemoveAt($idx)
            $script:draftTools.Insert($j, $t)
            break
        }
    }
    Refresh-ToolList
    $toolList.SelectedIndex = [Math]::Max(0, $toolList.SelectedIndex - 1)
})

$downBtn.Add_Click({
    $t = Get-SelectedTool
    if (-not $t) { return }
    $idx = $script:draftTools.IndexOf($t)
    for ($j = $idx + 1; $j -lt $script:draftTools.Count; $j++) {
        if ($script:draftTools[$j].Group -eq $t.Group) {
            $script:draftTools.RemoveAt($idx)
            $script:draftTools.Insert($j, $t)
            break
        }
    }
    Refresh-ToolList
    $toolList.SelectedIndex = [Math]::Min($toolList.Items.Count - 1, $toolList.SelectedIndex + 1)
})

$delToolBtn.Add_Click({
    $t = Get-SelectedTool
    if (-not $t) { return }
    $ans = Show-Msg ("把「{0}」从面板移除？`n`n保存后文件会移入回收站，不是直接删除。" -f $t.Display) 'Ask'
    if ($ans -ne 'Yes') { return }
    if (-not $t.IsNew) { [void]$script:pendingFiles.Add($t.Source) }
    $script:draftTools.Remove($t)
    Refresh-ToolList
})

# 保存：先落文件，再写配置，最后重启自己
$script:SaveAll = {
    Write-Trace 'save click'
    $names = @{}
    foreach ($g in $script:draftGroups) {
        if (-not $g.Name.Trim()) { Show-Msg '分组名不能为空' 'Error'; return }
        if ($names.ContainsKey($g.Name)) { Show-Msg "分组重名：$($g.Name)" 'Error'; return }
        $names[$g.Name] = 1
    }

    $errors = New-Object System.Collections.ArrayList

    # 1) 新建的分组建目录
    foreach ($g in $script:draftGroups) {
        if (-not $g.IsNew) { continue }
        try {
            if (-not (Test-Path -LiteralPath $g.Path)) {
                New-Item -ItemType Directory -Path $g.Path -Force | Out-Null
            }
        } catch { [void]$errors.Add("建目录失败：$($g.Path)") }
    }

    # 2) 新增的工具落到目标目录
    foreach ($t in $script:draftTools) {
        if (-not $t.IsNew) { continue }
        $dest = Join-Path $t.Dir $t.Name
        try {
            if ([IO.Path]::GetExtension($t.Source) -eq '.exe') {
                $sc = $wshell.CreateShortcut($dest)
                $sc.TargetPath = $t.Source
                $sc.WorkingDirectory = [IO.Path]::GetDirectoryName($t.Source)
                $sc.IconLocation = $t.Source + ',0'
                $sc.Save()
            } else {
                [IO.File]::Copy($t.Source, $dest, $true)
            }
            $t.OrigDir = $t.Dir
            $t.IsNew = $false
        } catch { [void]$errors.Add("添加失败：$($t.Name)") }
    }

    # 3) 移入回收站（先收文件，再收空目录）
    foreach ($f in $script:pendingFiles) {
        try { Recycle-File $f } catch { [void]$errors.Add("回收失败：$f") }
    }
    foreach ($d in $script:pendingGroups) {
        try { Recycle-Dir $d } catch { [void]$errors.Add("回收分组失败：$d") }
    }

    # 4) 写配置
    try {
        Copy-Item -LiteralPath $cfgPath -Destination ($cfgPath + '.bak') -Force
        $c = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $c | Add-Member -NotePropertyName groups -NotePropertyValue @(
            $script:draftGroups | ForEach-Object { [pscustomobject]@{ name = $_.Name; color = $_.Color } }
        ) -Force
        $c | Add-Member -NotePropertyName theme -NotePropertyValue ([pscustomobject]$script:themePresets[$script:draftTheme]) -Force
        $c | Add-Member -NotePropertyName tile -NotePropertyValue ([pscustomobject]$script:sizePresets[$script:draftSize]) -Force

        $nm = [ordered]@{}
        $od = [ordered]@{}
        foreach ($g in $script:draftGroups) {
            $items = @($script:draftTools | Where-Object { $_.Group -eq $g.Name })
            $od[$g.Name] = @($items | ForEach-Object { $_.Name })
            foreach ($t in $items) {
                $auto = Get-DisplayName $t.Name
                if ($t.Display -ne $auto) { $nm["$($g.Name)/$($t.Name)"] = $t.Display }
            }
        }
        $c | Add-Member -NotePropertyName names -NotePropertyValue ([pscustomobject]$nm) -Force
        $c | Add-Member -NotePropertyName order -NotePropertyValue ([pscustomobject]$od) -Force

        # 顺手记住当前窗口位置，保存重启后还在原地
        if ($c.window) {
            $c.window | Add-Member -NotePropertyName left -NotePropertyValue ([Math]::Round($win.Left, 1)) -Force
            $c.window | Add-Member -NotePropertyName top  -NotePropertyValue ([Math]::Round($win.Top, 1))  -Force
        }

        [IO.File]::WriteAllText($cfgPath, ($c | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
    } catch {
        Show-Msg ("写配置失败：`n" + $_.Exception.Message) 'Error'
        return
    }

    if ($errors.Count -gt 0) {
        Show-Msg ("已保存，但有几处没做成：`n`n" + ($errors -join "`n")) 'Error'
    }

    # 5) 重新拉起自己，让新配置立即生效
    # 走 launch.vbs（wscript 启动）而不是 hidden powershell：后者拉起来的窗口
    # Win32 层面可见、却常常压在别的窗口下面，用户会以为面板没了。
    $script:restarting = $true
    try {
        $vbs = Join-Path $here 'launch.vbs'
        if ($env:TOOLSPANEL_EXE) {
            Start-Process -FilePath $env:TOOLSPANEL_EXE | Out-Null
        } elseif (Test-Path -LiteralPath $vbs) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList ('"' + $vbs + '"') | Out-Null
        } else {
            Start-Process -FilePath 'powershell.exe' -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                '-File', (Join-Path $here 'panel.ps1')
            ) | Out-Null
        }
    } catch { }
    $win.Close()
}
$saveBtn.Add_Click($script:SaveAll)

# ---------------------------------------------------------------- 交互

$script:focusIdx = -1
$script:cols = 7

# 搜不到东西时给一句人话，而不是留一片空白
$emptyHint = New-Object System.Windows.Controls.TextBlock
$emptyHint.Text = '没有匹配的工具'
$emptyHint.FontFamily = 'Microsoft YaHei UI'
$emptyHint.FontSize = 12
$emptyHint.Foreground = $fgFaint
$emptyHint.Margin = '2,6,0,0'
$emptyHint.Visibility = 'Collapsed'
[void]$body.Children.Add($emptyHint)

function Get-VisibleTiles {
    $res = New-Object System.Collections.ArrayList
    foreach ($g in $script:groups) {
        if ($g.Panel.Visibility -ne 'Visible') { continue }
        foreach ($it in $g.Tiles) {
            if ($it.Tile.Visibility -eq 'Visible') { [void]$res.Add($it) }
        }
    }
    return , $res
}

function Clear-TileFocus {
    if ($script:focusTile) {
        $script:focusTile.BorderBrush = $bdCard
        $script:focusTile.BorderThickness = '1'
        $script:focusTile.Background = $bgCard
    }
    $script:focusTile = $null
}

function Set-TileFocus([int]$idx) {
    $vt = Get-VisibleTiles
    if ($vt.Count -eq 0) { Clear-TileFocus; $script:focusIdx = -1; return }
    if ($idx -lt 0) { $idx = 0 }
    if ($idx -ge $vt.Count) { $idx = $vt.Count - 1 }
    Clear-TileFocus
    $script:focusIdx = $idx
    $t = $vt[$idx].Tile
    $t.BorderBrush = $bdAccent
    $t.BorderThickness = '2'
    $t.Background = $bgCardHover
    $script:focusTile = $t
    $t.BringIntoView()
}

$search.Add_TextChanged({
    $q = $search.Text.Trim()
    # 空格分隔多个词＝同时满足（AND）。用 IndexOf 而不是 -like，避免工具名里的 [ ] * 被当成通配符
    $tokens = @($q -split '\s+' | Where-Object { $_.Length -gt 0 })
    $hint.Visibility = if ($q.Length -eq 0) { 'Visible' } else { 'Collapsed' }
    $any = $false
    foreach ($g in $script:groups) {
        $n = 0
        foreach ($it in $g.Tiles) {
            $vis = $true
            foreach ($tk in $tokens) {
                if ($it.Name.IndexOf($tk, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $vis = $false; break }
            }
            $it.Tile.Visibility = if ($vis) { 'Visible' } else { 'Collapsed' }
            if ($vis) { $n++ }
        }
        # 一组全被过滤掉时，连组标题一起收起，不留空标题
        $g.Panel.Visibility = if ($n -gt 0) { 'Visible' } else { 'Collapsed' }
        if ($n -gt 0) { $any = $true }
    }
    $emptyHint.Visibility = if ($any) { 'Collapsed' } else { 'Visible' }
    Clear-TileFocus
    $script:focusIdx = -1
})

# 灵动岛固定贴顶部居中，拖拽会破坏定位、也会和展开动画打架，所以不再支持拖动。
# 右上角那个 × 现在是「收回胶囊」，不是退出；真退出走胶囊右键。
$closeBtn.Add_MouseLeftButtonUp({ Collapse-Panel })
$closeBtn.Add_MouseEnter({ $closeBtn.Background = New-Brush $theme.cardHover; $closeGlyph.Foreground = New-Brush $theme.text })
$closeBtn.Add_MouseLeave({ $closeBtn.Background = New-Brush '#00FFFFFF'; $closeGlyph.Foreground = New-Brush $theme.muted })

$win.Add_PreviewKeyDown({
    param($s, $e)
    $inSearch = $search.IsKeyboardFocusWithin
    # 搜索框里有文字时，左右键留给光标编辑；没文字时照常切换磁贴
    $editText = $inSearch -and ($search.Text.Length -gt 0)
    switch ($e.Key) {
        'S' {
            # 编辑模式下 Ctrl+S 直接保存，省得去够右下角那个按钮
            if ($script:editing -and ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control)) {
                & $script:SaveAll
                $e.Handled = $true
            }
        }
        'Home'  { if (-not $editText) { Set-TileFocus 0; $e.Handled = $true } }
        'End'   { if (-not $editText) { Set-TileFocus 9999; $e.Handled = $true } }
        'PageUp'    { Set-TileFocus ($script:focusIdx - ([Math]::Max(1, $script:cols) * 3)); $e.Handled = $true }
        'PageDown'  { Set-TileFocus ($script:focusIdx + ([Math]::Max(1, $script:cols) * 3)); $e.Handled = $true }
        'Escape' {
            # 自定义页里 Esc 只退出编辑，不关窗口
            if ($script:editing) { Exit-Edit }
            elseif ($search.Text.Length -gt 0) { $search.Text = '' }
            else { Collapse-Panel }
            $e.Handled = $true
        }
        'Down' {
            $step = if ($script:focusIdx -lt 0) { 0 } else { [Math]::Max(1, $script:cols) }
            Set-TileFocus ($script:focusIdx + $step); $e.Handled = $true
        }
        'Up' {
            Set-TileFocus ($script:focusIdx - [Math]::Max(1, $script:cols)); $e.Handled = $true
        }
        'Left' {
            if (-not $editText) { Set-TileFocus ($script:focusIdx - 1); $e.Handled = $true }
        }
        'Right' {
            if (-not $editText) { Set-TileFocus ($script:focusIdx + 1); $e.Handled = $true }
        }
        'Enter' {
            # 在搜索框里按回车＝启动第一个匹配项；否则启动当前高亮项
            $vt = Get-VisibleTiles
            if ($vt.Count -gt 0) {
                $i = if ($script:focusIdx -ge 0) { $script:focusIdx } else { 0 }
                if ($i -lt $vt.Count) { Start-Tool $vt[$i].Tile.Tag }
            }
            $e.Handled = $true
        }
        default {
            # Ctrl+1..9 直接启动第 N 个可见磁贴，常用工具不必再找
            if (-not $script:editing -and ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control)) {
                if ($e.Key -match '^(D|NumPad)([1-9])$') {
                    $idx = [int]$Matches[2] - 1
                    $vt = Get-VisibleTiles
                    if ($idx -lt $vt.Count) { Start-Tool $vt[$idx].Tile.Tag }
                    $e.Handled = $true
                }
            }
        }
    }
})

# ---------------------------------------------------------------- 灵动岛：两态与补间动画

$win.Left   = $islandLeft
$win.Top    = $islandTop
$win.Width  = $islandW
$win.Height = $islandH
$win.Topmost = $true

$script:expanded  = $false
$script:animating = $false
# Win 键伴生：为真时面板不贴顶部居中，而是靠到开始菜单右边，和开始菜单一起出现
$script:winMode   = $false
# 这一次展开要落到哪儿。写进 script 作用域，动画收尾的 scriptblock 才读得到。
$script:expandW = $panelW
$script:expandH = $panelH
$script:expandL = $panelLeft
$script:expandT = $panelTop

function New-Ease {
    $e = New-Object System.Windows.Media.Animation.CubicEase
    $e.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    return $e
}

# 把窗口的实际位置尺寸记到临时目录，方便外部脚本对准（截图、自动化都用它）
function Write-WindowPos {
    try {
        $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($win)
        $dir = Join-Path $env:TEMP 'tools-panel'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Set-Content -Path (Join-Path $dir 'window.txt') -Value ("{0},{1},{2},{3},{4},{5},{6}" -f `
            $win.Left, $win.Top, $win.ActualWidth, $win.ActualHeight, $dpi.DpiScaleX, $dpi.DpiScaleY, $pid) -Encoding ASCII
    } catch { }
}

# 窗口的宽、高、左、上一起补间。四个属性逐个显式调用：
# 用 @(@(prop,val),...) 这种嵌套数组会被 PowerShell 摊平成一维，参数就错位了。
function Set-WindowAnim([double]$w, [double]$h, [double]$l, [double]$t, [int]$ms) {
    $ease = New-Ease
    $dur  = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($ms))
    Animate-WindowProp ([System.Windows.FrameworkElement]::WidthProperty)  $w $dur $ease
    Animate-WindowProp ([System.Windows.FrameworkElement]::HeightProperty) $h $dur $ease
    Animate-WindowProp ([System.Windows.Window]::LeftProperty)  $l $dur $ease
    Animate-WindowProp ([System.Windows.Window]::TopProperty)   $t $dur $ease
}

function Animate-WindowProp($prop, [double]$to, $dur, $ease) {
    $a = New-Object System.Windows.Media.Animation.DoubleAnimation
    $a.To = $to
    $a.Duration = $dur
    $a.EasingFunction = $ease
    $win.BeginAnimation($prop, $a)
}

# 动画收尾：先把本地值落到目标，再摘掉动画，否则清动画会瞬间跳回旧值
function Set-WindowFinal([double]$w, [double]$h, [double]$l, [double]$t) {
    $win.Width = $w; $win.Height = $h; $win.Left = $l; $win.Top = $t
    $win.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty,  $null)
    $win.BeginAnimation([System.Windows.FrameworkElement]::HeightProperty, $null)
    $win.BeginAnimation([System.Windows.Window]::LeftProperty,  $null)
    $win.BeginAnimation([System.Windows.Window]::TopProperty,   $null)
}

# ---------------------------------------------------------------- 胶囊停靠
# TrafficMonitor 那种"嵌进任务栏"在这里没法照搬：WPF 的透明圆角窗必须带
# WS_EX_LAYERED，而分层窗口不能当子窗口 —— 真 SetParent 到任务栏的结果是透明失效、
# 变成一个黑方块。所以走"贴着任务栏"这条路：读工作区算出任务栏在哪一边，
# 把胶囊摆到任务栏内侧，并在任务栏位置/高度变化时跟着走。
# 观感和嵌进去一样，但 explorer 重启、系统更新都不会把它弄坏。

function Get-DockTarget {
    # 工作区是 DIP，Screen.Bounds 是物理像素，要按当前 DPI 换过来才能比
    $scale = 1.0
    try { $scale = [System.Windows.Media.VisualTreeHelper]::GetDpi($win).DpiScaleX } catch { }
    $scr = $null
    try { $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds } catch { }
    $live = [System.Windows.SystemParameters]::WorkArea

    $l = [Math]::Round($live.Left + ($live.Width - $islandW) / 2)
    if ($script:dockAnchor -eq 'right') {
        $l = [Math]::Round($live.Left + $live.Width - $islandW - 18)
    }
    if ($l -lt $live.Left) { $l = [Math]::Round($live.Left) }

    $t = [Math]::Round($live.Top + 10)
    if ($scr -and $scale -gt 0) {
        $sh = $scr.Height / $scale
        $bottomGap = $sh - ($live.Top + $live.Height)
        $topGap = $live.Top
        if ($bottomGap -gt 20) {
            # 任务栏在底部：贴它的上沿，往上让出 offset
            $t = [Math]::Round($live.Top + $live.Height - $islandH - $script:dockOffset)
        } elseif ($topGap -gt 20) {
            # 任务栏在顶部：贴它的下沿
            $t = [Math]::Round($live.Top + $script:dockOffset)
        }
        # 任务栏在左/右侧时不特殊处理，沿用顶部那条——竖着摆一条横胶囊更丑
    }
    return @([int]$l, [int]$t)
}

function Update-IslandDock {
    param([switch]$Force)
    if ($script:dockMode -ne 'taskbar') {
        if ($Force) {
            # 从贴靠切回悬浮：回到屏幕顶部居中
            $live = [System.Windows.SystemParameters]::WorkArea
            $script:islandLeft = [Math]::Round($live.Left + ($live.Width - $islandW) / 2)
            $script:islandTop  = [Math]::Round($live.Top + 10)
            $script:islandPeekTop = $script:islandTop - $islandH + [Math]::Max(3, $script:peekReveal)
            if (-not $script:expanded -and -not $script:animating) {
                $win.Left = $script:islandLeft
                $win.Top  = $script:islandTop
            }
            Write-Trace ('dock: float at {0},{1}' -f $script:islandLeft, $script:islandTop)
        }
        return
    }

    $pos = Get-DockTarget
    if (-not $Force -and $pos[0] -eq $script:islandLeft -and $pos[1] -eq $script:islandTop) { return }
    $script:islandLeft = $pos[0]
    $script:islandTop  = $pos[1]
    # 贴任务栏之后不再下沉：沉下去会钻到任务栏后面，鼠标根本够不到
    $script:islandPeekTop = $script:islandTop
    if (-not $script:expanded -and -not $script:animating) {
        $win.Left = $script:islandLeft
        $win.Top  = $script:islandTop
        $script:peekHidden = $false
    }
    Write-Trace ('dock: taskbar {0} at {1},{2}' -f $script:dockAnchor, $script:islandLeft, $script:islandTop)
}

# 一秒看一次任务栏：位置变了才动，没变什么都不做。
# 只在 taskbar 模式下启用，悬浮模式下这条定时器根本不用起。
$script:dockTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:dockTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
$script:dockTimer.Add_Tick({ if ($script:dockMode -eq 'taskbar') { Update-IslandDock } })

# ---------------------------------------------------------------- 屏幕边缘隐藏
# 鼠标离开一会儿之后胶囊不是消失，而是往下沉，只留一条边露在屏幕里；
# 鼠标碰到屏幕顶边（或者那块边）就滑出来。平时几乎不占视野。
$script:peekHidden = $false
$script:peekTarget = $islandTop
$script:peekLastIn = [Environment]::TickCount

$script:peekSettleTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:peekSettleTimer.Interval = [TimeSpan]::FromMilliseconds(220)
$script:peekSettleTimer.Add_Tick({
    $script:peekSettleTimer.Stop()
    if ($script:expanded) { return }
    # 动画结束把值落到本地再摘掉，否则下一帧会跳回动画前的坐标
    $win.Top = $script:peekTarget
    $win.BeginAnimation([System.Windows.Window]::TopProperty, $null)
})

function Peek-To([bool]$hidden) {
    if ($script:peekHidden -eq $hidden) { return }
    $script:peekHidden = $hidden
    $script:peekTarget = if ($hidden) { $islandPeekTop } else { $islandTop }
    $a = New-Object System.Windows.Media.Animation.DoubleAnimation
    $a.To = $script:peekTarget
    $a.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(180))
    $a.EasingFunction = New-Ease
    $win.BeginAnimation([System.Windows.Window]::TopProperty, $a)
    $script:peekSettleTimer.Stop()
    $script:peekSettleTimer.Start()
    Write-Trace ('peek: {0} -> {1}' -f ($(if ($hidden) { 'down' } else { 'up' })), $script:peekTarget)
}

function Unpeek-Now {
    # 展开前必须先把窗口挪回屏幕内，否则面板是从屏幕外长出来的
    if (-not $script:peekHidden) { return }
    $script:peekHidden = $false
    $script:peekTarget = $islandTop
    $win.BeginAnimation([System.Windows.Window]::TopProperty, $null)
    $win.Top = $islandTop
}

$script:peekTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:peekTimer.Interval = [TimeSpan]::FromMilliseconds(120)
$script:peekTimer.Add_Tick({
    if (-not $script:featAutohide) { return }
    # 贴任务栏时不下沉：沉下去会钻到任务栏后面，鼠标够不到，等于自己把自己藏没了
    if ($script:dockMode -eq 'taskbar') { return }
    if ($script:expanded -or $script:animating) { return }
    if ($script:editing) { return }
    if ($ctx -and $ctx.IsOpen) { return }
    if ($islandCtx -and $islandCtx.IsOpen) { return }

    $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($win)
    $pt  = [System.Windows.Forms.Cursor]::Position
    $px  = $pt.X / $dpi.DpiScaleX
    $py  = $pt.Y / $dpi.DpiScaleY

    # 碰边判定用 DIP 坐标：Cursor 给的是物理像素，除以缩放才和窗口坐标同一套
    $inBar = ($px -ge ($win.Left - 2) -and $px -le ($win.Left + $win.ActualWidth + 2) -and
              $py -ge ($wa.Top - 2) -and $py -le ($win.Top + $win.ActualHeight + 4))
    $inHot = ($py -le ($wa.Top + $script:peekHotzone) -and
              $px -ge ($islandLeft - 80) -and $px -le ($islandLeft + $islandW + 80))

    if ($inBar -or $inHot) {
        $script:peekLastIn = [Environment]::TickCount
        if ($script:peekHidden) { Peek-To $false }
    } elseif (-not $script:peekHidden -and
              ([Environment]::TickCount - $script:peekLastIn) -gt $script:peekDelay) {
        Peek-To $true
    }
})

function Update-Cols {
    if ($script:firstWrap -and $script:firstWrap.ActualWidth -gt 0) {
        $slot = [double]$tileCfg.width + 8
        $script:cols = [Math]::Max(1, [int][Math]::Floor(($script:firstWrap.ActualWidth - 2) / $slot))
    }
}

$script:animTimer = New-Object System.Windows.Threading.DispatcherTimer
# Tick 处理器只挂一次，要做什么放进 $script:animNext。
# 每次 Add_Tick 都会再挂一个处理器（事件是累加的），展开收起来回几次就变成一串连环回调。
$script:animNext  = $null
$script:animTimer.Add_Tick({
    $script:animTimer.Stop()
    $fn = $script:animNext
    $script:animNext = $null
    if ($fn) { & $fn }
})

function Expand-Panel {
    if ($script:expanded -or $script:animating) { return }
    Unpeek-Now
    # 落到哪儿：平时贴屏幕顶部居中；Win 键伴生时贴到开始菜单右侧，和它凑成左右两栏
    if ($script:winMode) {
        $avail = $wa.Width - $script:menuWidth - $script:menuGap - $script:menuMargin
        $script:expandW = [Math]::Round([Math]::Max(520, [Math]::Min($panelW, $avail)))
        $script:expandH = [Math]::Round([Math]::Min($panelH, $wa.Height - 96))
        $script:expandL = [Math]::Round($wa.Left + $script:menuWidth + $script:menuGap)
        $script:expandT = [Math]::Round($wa.Top + 40)
    } else {
        $script:expandW = $panelW
        $script:expandH = $panelH
        $script:expandL = $panelLeft
        # 起点跟着胶囊当前所在：贴任务栏时面板从任务栏往上长，不会先跳到屏幕顶部再下来
        $script:expandT = $script:islandTop
        if ($script:dockMode -eq 'taskbar') {
            $live = [System.Windows.SystemParameters]::WorkArea
            if ($script:islandTop -gt ($live.Top + $live.Height / 2)) {
                # 贴在底部：面板底边对齐胶囊底边，整块往上翻
                $script:expandT = $script:islandTop + $islandH - $panelH
                if ($script:expandT -lt $live.Top) { $script:expandT = $live.Top }
            }
        }
    }
    $script:animating = $true
    $script:expanded  = $true
    $island.Visibility   = 'Collapsed'
    $panelBox.Visibility = 'Visible'
    $panelBox.Opacity    = 0
    # 面板本身的宽高跟着这一次的目标走，否则窗口变窄时右边一截会被裁掉
    $panelBox.Width  = $script:expandW
    $panelBox.Height = $script:expandH
    Set-WindowAnim $script:expandW $script:expandH $script:expandL $script:expandT 190
    Write-Trace ("expand target {0}x{1} at {2},{3} winmode={4}" -f $script:expandW, $script:expandH, $script:expandL, $script:expandT, $script:winMode)
    $fa = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fa.To = 1.0
    $fa.BeginTime = [TimeSpan]::FromMilliseconds(45)
    $fa.Duration  = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(170))
    $fa.EasingFunction = New-Ease
    $panelBox.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fa)
    $script:animTimer.Stop()
    $script:animTimer.Interval = [TimeSpan]::FromMilliseconds(215)
    $script:animNext = {
        $script:animating = $false
        Set-WindowFinal $script:expandW $script:expandH $script:expandL $script:expandT
        $panelBox.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
        $panelBox.Opacity = 1
        Update-Cols
        # 伴生模式不抢焦点：一抢就会把开始菜单顶掉，那就成了"替换"而不是"并排"
        if (-not $script:winMode) { $search.Focus() | Out-Null }
        Write-WindowPos
        Write-Trace 'expanded'
    }
    $script:animTimer.Start()
    Write-Trace 'expand start'
}

function Collapse-Panel {
    if (-not $script:expanded -or $script:animating) { return }
    $script:animating = $true
    $script:expanded  = $false
    $fa = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fa.To = 0.0
    $fa.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(110))
    $fa.EasingFunction = New-Ease
    $panelBox.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fa)
    Set-WindowAnim $islandW $islandH $islandLeft $islandTop 170
    $script:animTimer.Stop()
    $script:animTimer.Interval = [TimeSpan]::FromMilliseconds(195)
    $script:animNext = {
        $script:animating = $false
        Set-WindowFinal $script:islandW $script:islandH $script:islandLeft $script:islandTop
        $panelBox.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
        $panelBox.Opacity = 1
        $panelBox.Visibility = 'Collapsed'
        $island.Visibility   = 'Visible'
        # 面板尺寸复原，下次普通展开还是原来那块
        $panelBox.Width  = $panelW
        $panelBox.Height = $panelH
        $script:winMode  = $false
        # 刚收起来让胶囊留一会儿：别刚点完工具就沉下去
        $script:peekHidden = $false
        $script:peekLastIn = [Environment]::TickCount
        Write-WindowPos
        Write-Trace 'collapsed'
    }
    $script:animTimer.Start()
    Write-Trace 'collapse start'
}

function Toggle-Panel {
    if ($script:animating) { return }
    if ($script:expanded) { Collapse-Panel } else { Expand-Panel }
}

$island.Add_MouseLeftButtonUp({ Write-Trace 'island click'; Expand-Panel })

# 胶囊右键只有两件事：展开，或者真的退出（面板常驻时总得有个出口）
$islandCtx = New-Object System.Windows.Controls.ContextMenu
$miExpand = New-Object System.Windows.Controls.MenuItem
$miExpand.Header = '展开面板'
$miQuit   = New-Object System.Windows.Controls.MenuItem
$miQuit.Header = '退出工具面板'
[void]$islandCtx.Items.Add($miExpand)
[void]$islandCtx.Items.Add($miQuit)
$islandCtx.Background  = New-Brush $theme.card
$islandCtx.BorderBrush = New-Brush $theme.border
$islandCtx.BorderThickness = '0'
$islandCtx.Padding = '4'
$islandCtx.Template = $ctx.Template
$miExpand.Template = $miTpl
$miQuit.Template   = $miTpl
$island.ContextMenu = $islandCtx
$miExpand.Add_Click({ Expand-Panel })
$miQuit.Add_Click({ $script:quitting = $true; $win.Close() })
$miFeatures = New-Object System.Windows.Controls.MenuItem
$miFeatures.Header = '功能开关…'
$miFeatures.Template = $miTpl
[void]$islandCtx.Items.Insert(1, $miFeatures)

# 系统切换是独立一档功能：关掉这个开关，菜单里连这一项都不出现。
$miSystems = New-Object System.Windows.Controls.MenuItem
$miSystems.Header = '系统切换…'
$miSystems.Template = $miTpl
if ($script:featSysswitch) { [void]$islandCtx.Items.Insert(1, $miSystems) }

# 立即加速：等不及阈值触发时随手点一下。关掉「电脑加速」开关，菜单里也不出现。
$miBoost = New-Object System.Windows.Controls.MenuItem
$miBoost.Header = '立即加速'
$miBoost.Template = $miTpl
if ($script:featBoost) { [void]$islandCtx.Items.Insert(1, $miBoost) }
$miBoost.Add_Click(({
    Write-Trace 'boost manual'
    if (Invoke-Boost) { Set-BoostNote '加速中' }
    try { Update-Stat } catch { }
}).GetNewClosure())

# 自动清理与清理历史：跟「立即加速」同属内存这一块，加速关掉就一起消失
$miAuto = New-Object System.Windows.Controls.MenuItem
$miAuto.Header = '自动清理…'
$miAuto.Template = $miTpl
$miAuto.Add_Click({ Show-CleanWindow })
$miCleanLog = New-Object System.Windows.Controls.MenuItem
$miCleanLog.Header = '清理历史…'
$miCleanLog.Template = $miTpl
$miCleanLog.Add_Click({ Show-CleanLogWindow })
$miPage = New-Object System.Windows.Controls.MenuItem
$miPage.Header = '虚拟内存…'
$miPage.Template = $miTpl
$miPage.Add_Click({ Show-PageFileWindow })
if ($script:featBoost) {
    $ixBoost = $islandCtx.Items.IndexOf($miBoost)
    if ($ixBoost -lt 0) { $ixBoost = 0 }
    [void]$islandCtx.Items.Insert($ixBoost + 1, $miAuto)
    [void]$islandCtx.Items.Insert($ixBoost + 2, $miCleanLog)
    [void]$islandCtx.Items.Insert($ixBoost + 3, $miPage)
}

# 胶囊位置：三选一，当前那项前面打点。点完立刻落盘并挪位置，不用重启。
$miDockFloat = New-Object System.Windows.Controls.MenuItem
$miDockFloat.Template = $miTpl
$miDockCenter = New-Object System.Windows.Controls.MenuItem
$miDockCenter.Template = $miTpl
$miDockRight = New-Object System.Windows.Controls.MenuItem
$miDockRight.Template = $miTpl
[void]$islandCtx.Items.Insert(1, $miDockFloat)
[void]$islandCtx.Items.Insert(2, $miDockCenter)
[void]$islandCtx.Items.Insert(3, $miDockRight)

function Sync-DockMenu {
    # 做成普通函数而不是闭包：闭包里读不到 $script:dockMode，菜单会永远不打点
    $f = if ($script:dockMode -eq 'float') { '● ' } else { '   ' }
    $c = if ($script:dockMode -eq 'taskbar' -and $script:dockAnchor -eq 'center') { '● ' } else { '   ' }
    $r = if ($script:dockMode -eq 'taskbar' -and $script:dockAnchor -eq 'right') { '● ' } else { '   ' }
    $miDockFloat.Header  = $f + '胶囊悬浮（屏幕顶部）'
    $miDockCenter.Header = $c + '贴任务栏 · 居中'
    $miDockRight.Header  = $r + '贴任务栏 · 靠右'
}

function Set-DockMode([string]$mode, [string]$anchor) {
    $script:dockMode = if ($mode -eq 'taskbar') { 'taskbar' } else { 'float' }
    $script:dockAnchor = if ($anchor -eq 'right') { 'right' } else { 'center' }
    try {
        $raw = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $dc = [ordered]@{ mode = $script:dockMode; anchor = $script:dockAnchor; offset = $script:dockOffset }
        $raw | Add-Member -NotePropertyName dock -NotePropertyValue ([pscustomobject]$dc) -Force
        [IO.File]::WriteAllText($cfgPath, ($raw | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
        Write-Trace ('dock saved: ' + ($dc | ConvertTo-Json -Compress))
    } catch {
        Write-Trace ('dock save failed: ' + $_.Exception.Message)
    }
    if ($script:dockMode -eq 'taskbar') {
        if (-not $script:dockTimer.IsEnabled) { $script:dockTimer.Start() }
    } else {
        $script:dockTimer.Stop()
    }
    Update-IslandDock -Force
    Sync-DockMenu
}

$miDockFloat.Add_Click({ Set-DockMode 'float' 'center' })
$miDockCenter.Add_Click({ Set-DockMode 'taskbar' 'center' })
$miDockRight.Add_Click({ Set-DockMode 'taskbar' 'right' })
Sync-DockMenu

# 系统状态：三段内存 + 网速 + 分档清理。跟「系统占用」「网速」两个显示开关绑定——
# 两个都关掉时，这块没有意义，菜单里也不出现。
$miSys = New-Object System.Windows.Controls.MenuItem
$miSys.Header = '系统状态…'
$miSys.Template = $miTpl
$miSys.Add_Click({ Show-SysStatus })
if ($script:featMonitor -or $script:featNet) { [void]$islandCtx.Items.Insert(1, $miSys) }

# 流量历史：跟网速绑在一起。不显示网速就不记账，所以那项关着时这个入口也不出现
$miTraffic = New-Object System.Windows.Controls.MenuItem
$miTraffic.Header = '流量历史…'
$miTraffic.Template = $miTpl
$miTraffic.Add_Click({ Show-TrafficWindow })
if ($script:featNet) {
    # 排在「系统状态」正下方：两个都是看数的窗，挨着放好找
    $ixSys = $islandCtx.Items.IndexOf($miSys)
    if ($ixSys -ge 0) { $islandCtx.Items.Insert($ixSys + 1, $miTraffic) }
    else { [void]$islandCtx.Items.Insert(1, $miTraffic) }
}

# 阈值提醒：只要有三块数字里任意一块在看，就能设阈值
$miWarn = New-Object System.Windows.Controls.MenuItem
$miWarn.Header = '阈值提醒…'
$miWarn.Template = $miTpl
$miWarn.Add_Click({ Show-WarnWindow })
if ($script:featMonitor -or $script:featNet -or $script:featTherm) {
    $ixTraffic = $islandCtx.Items.IndexOf($miTraffic)
    if ($ixTraffic -ge 0) { $islandCtx.Items.Insert($ixTraffic + 1, $miWarn) }
    else { [void]$islandCtx.Items.Add($miWarn) }
}

# ---------------------------------------------------------------- 功能开关
# 每一项都能单独关掉，关掉就等于这个功能不存在：
# 只留工具面板本体、其余全关，它就只是一个普通的磁贴启动器。
$script:featDraft = [ordered]@{
    autohide  = $script:featAutohide
    clock     = $script:featClock
    hotkey    = $script:featHotkey
    autostart = $script:featAutostart
    winkey    = $script:featWinkey
    monitor   = $script:featMonitor
    net       = $script:featNet
    therm     = $script:featTherm
    sysswitch = $script:featSysswitch
    boost     = $script:featBoost
}

$featMeta = @(
    [pscustomobject]@{ Key = 'autohide';  Label = '屏幕边缘隐藏'; Desc = '鼠标离开后胶囊沉到屏幕外，只留一条边；碰到屏幕顶边滑回来' }
    [pscustomobject]@{ Key = 'clock';     Label = '收起态显示时间'; Desc = '胶囊右侧带一个 HH:mm，每 10 秒跟一次系统时间' }
    [pscustomobject]@{ Key = 'monitor';   Label = '系统占用';     Desc = '胶囊上显示 CPU 与内存占用，过 80% 转红；单开是 3 秒一拍，跟网速一起时提到 1 秒' }
    [pscustomobject]@{ Key = 'net';       Label = '实时网速';     Desc = '胶囊上多一段 ↓ ↑ 上下行；开它时整条胶囊加宽，采样改为 1 秒一拍' }
    [pscustomobject]@{ Key = 'therm';     Label = 'CPU 温度';     Desc = '胶囊上 CPU 后面跟一个度数，过 80 转红；读的是系统 ACPI 热区计数器，不要管理员也不要驱动' }
    [pscustomobject]@{ Key = 'boost';     Label = '电脑加速';     Desc = '内存过 85% 自动回收各进程工作集，回收量临时显示在胶囊上；关掉就完全不动手' }
    [pscustomobject]@{ Key = 'hotkey';    Label = '全局热键';     Desc = 'Ctrl + Alt + Space，任意窗口下都能唤起或收起' }
    [pscustomobject]@{ Key = 'winkey';    Label = 'Win 键伴生';   Desc = '按一下 Win，面板贴到开始菜单右边一起出现；开始菜单收走它也跟着收' }
    [pscustomobject]@{ Key = 'sysswitch'; Label = '系统切换';     Desc = '胶囊右键多一项「系统切换」：强调色、明暗、任务栏、壁纸整套换，换前自动留底' }
    [pscustomobject]@{ Key = 'autostart'; Label = '开机自启';     Desc = '登录后自动起来一枚胶囊，写 HKCU 的 Run 项，随时可关' }
)
$script:toggleRefs = @{}

function Set-Autostart([bool]$on) {
    try {
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if ($on) {
            $cmd = if ($env:TOOLSPANEL_EXE) { $env:TOOLSPANEL_EXE } else { Join-Path $here 'launch.vbs' }
            $value = if ($cmd -like '*.vbs') { 'wscript.exe "' + $cmd + '"' } else { '"' + $cmd + '"' }
            New-ItemProperty -Path $runKey -Name 'ToolsPanel' -Value $value -PropertyType String -Force | Out-Null
        } else {
            Remove-ItemProperty -Path $runKey -Name 'ToolsPanel' -ErrorAction SilentlyContinue
        }
    } catch {
        Write-Trace ('autostart failed: ' + $_.Exception.Message)
    }
}

function Restart-Panel {
    $script:restarting = $true
    try {
        $vbs = Join-Path $here 'launch.vbs'
        if ($env:TOOLSPANEL_EXE) {
            Start-Process -FilePath $env:TOOLSPANEL_EXE | Out-Null
        } elseif (Test-Path -LiteralPath $vbs) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList ('"' + $vbs + '"') | Out-Null
        } else {
            Start-Process -FilePath 'powershell.exe' -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                '-File', (Join-Path $here 'panel.ps1')
            ) | Out-Null
        }
    } catch { }
    $win.Close()
}

function Set-ToggleVisual([string]$key, [bool]$on) {
    if (-not $script:toggleRefs) { Write-Trace 'toggleref: null'; return }
    $ref = $script:toggleRefs[$key]
    if (-not $ref) { Write-Trace ('toggleref: missing ' + $key); return }
    $ref.Box.Background = New-Brush ($(if ($on) { $theme.accent } else { '#2A2A36' }))
    $ref.Knob.HorizontalAlignment = if ($on) { 'Right' } else { 'Left' }
    $ref.Knob.Background = New-Brush ($(if ($on) { '#FFFFFF' } else { '#6B6B7C' }))
}

function Show-FeatureWindow {
    $fw = New-Object System.Windows.Window
    $fw.WindowStyle = 'None'
    $fw.AllowsTransparency = $true
    $fw.Background = 'Transparent'
    $fw.Width = 480
    # 高度跟着项数走：每行 50 出头一点，加项不用再回来改数字
    $fw.Height = 130 + ($featMeta.Count * 52)
    $fw.WindowStartupLocation = 'CenterScreen'
    $fw.Topmost = $true
    $fw.ShowInTaskbar = $false

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '16'
    $card.Background = New-Brush $theme.background
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '24,20,24,18'
    $fw.Content = $card

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '功能'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$sp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = '每一项都能单独关掉。只留工具面板时，它就只是一个磁贴启动器。'
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11.5
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,16'
    $sub.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($sub)

    foreach ($m in $featMeta) {
        $row = New-Object System.Windows.Controls.Grid
        $row.Margin = '0,0,0,12'
        $row.Background = New-Brush '#00FFFFFF'
        $row.Tag = 'noDrag'
        $c0 = New-Object System.Windows.Controls.ColumnDefinition
        $c0.Width = 'Auto'   # 左侧 2 像素强调条，开关打开时亮
        $c1 = New-Object System.Windows.Controls.ColumnDefinition
        $c1.Width = '*'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition
        $c2.Width = 'Auto'
        [void]$row.ColumnDefinitions.Add($c0)
        [void]$row.ColumnDefinitions.Add($c1)
        [void]$row.ColumnDefinitions.Add($c2)

        $bar = New-Object System.Windows.Controls.Border
        $bar.Width = 2
        $bar.CornerRadius = '1'
        $bar.Margin = '0,3,10,3'
        $bar.Background = New-Brush ($(if ($script:featDraft[$m.Key]) { $theme.accent } else { '#00FFFFFF' }))
        [System.Windows.Controls.Grid]::SetColumn($bar, 0)
        [void]$row.Children.Add($bar)

        $txt = New-Object System.Windows.Controls.StackPanel
        $lb = New-Object System.Windows.Controls.TextBlock
        $lb.Text = $m.Label
        $lb.FontFamily = 'Microsoft YaHei UI'
        $lb.FontSize = 13
        $lb.Foreground = New-Brush $theme.text
        [void]$txt.Children.Add($lb)
        $ds = New-Object System.Windows.Controls.TextBlock
        $ds.Text = $m.Desc
        $ds.FontFamily = 'Microsoft YaHei UI'
        $ds.FontSize = 10.5
        $ds.Foreground = New-Brush $theme.muted
        $ds.Margin = '0,3,0,0'
        $ds.TextWrapping = 'Wrap'
        [void]$txt.Children.Add($ds)
        [System.Windows.Controls.Grid]::SetColumn($txt, 1)
        [void]$row.Children.Add($txt)

        $box = New-Object System.Windows.Controls.Border
        $box.Width = 38
        $box.Height = 21
        $box.CornerRadius = '11'
        $box.VerticalAlignment = 'Center'
        $box.Cursor = 'Hand'
        $box.Tag = 'noDrag'
        $knob = New-Object System.Windows.Controls.Border
        $knob.Width = 17
        $knob.Height = 17
        $knob.CornerRadius = '9'
        $knob.Margin = '2'
        $knob.VerticalAlignment = 'Center'
        $box.Child = $knob
        [System.Windows.Controls.Grid]::SetColumn($box, 2)
        [void]$row.Children.Add($box)

        $script:toggleRefs[$m.Key] = @{ Box = $box; Knob = $knob; Bar = $bar }
        Set-ToggleVisual $m.Key ([bool]$script:featDraft[$m.Key])

        $key = [string]$m.Key
        # GetNewClosure 是必须的：不复制的话所有开关的事件都指向同一个 $key，
        # 循环结束后它只剩最后一项，点哪个都改到最后一行。
        # 局部别名：闭包里 $script: 前缀在部分宿主（脚本被 exe 内嵌执行）下解析不到，
        # 直接捕获引用对象最稳——OrderedDictionary / Hashtable 是引用类型，改的是同一份。
        $draft = $script:featDraft
        $refs = $script:toggleRefs
        $toggle = {
            try {
                $draft[$key] = -not $draft[$key]
                Set-ToggleVisual $key ([bool]$draft[$key])
                $refs[$key].Bar.Background =
                    New-Brush ($(if ($draft[$key]) { $theme.accent } else { '#00FFFFFF' }))
                Write-Trace ('feat toggle: {0}={1}' -f $key, $draft[$key])
            } catch {
                Write-Trace ('feat toggle error: ' + $_.Exception.Message)
            }
        }.GetNewClosure()
        # 只绑在整行上：开关是行的子元素，点开关会冒泡到行。
        # 两边都绑会让一次点击跑两遍，等于没切换。
        $row.Add_MouseLeftButtonUp($toggle)

        [void]$sp.Children.Add($row)
    }

    $foot = New-Object System.Windows.Controls.StackPanel
    $foot.Orientation = 'Horizontal'
    $foot.HorizontalAlignment = 'Right'
    $foot.Margin = '0,8,0,0'

    $cancel = New-Object System.Windows.Controls.Border
    $cancel.CornerRadius = '9'
    $cancel.Padding = '16,7'
    $cancel.Margin = '0,0,8,0'
    $cancel.Background = New-Brush $theme.card
    $cancel.Cursor = 'Hand'
    $cancel.Tag = 'noDrag'
    $ct = New-Object System.Windows.Controls.TextBlock
    $ct.Text = '关闭'
    $ct.FontFamily = 'Microsoft YaHei UI'
    $ct.FontSize = 12
    $ct.Foreground = New-Brush $theme.muted
    $cancel.Child = $ct
    $cancel.Add_MouseLeftButtonUp({ $fw.Close() })
    [void]$foot.Children.Add($cancel)

    $save = New-Object System.Windows.Controls.Border
    $save.CornerRadius = '9'
    $save.Padding = '18,7'
    $save.Background = New-Brush $theme.accent
    $save.Cursor = 'Hand'
    $save.Tag = 'noDrag'
    $st = New-Object System.Windows.Controls.TextBlock
    $st.Text = '保存并应用'
    $st.FontFamily = 'Microsoft YaHei UI'
    $st.FontSize = 12
    $st.Foreground = New-Brush '#FFFFFF'
    $save.Child = $st
    $save.Add_MouseLeftButtonUp({
        try {
            $raw = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $featObj = [ordered]@{}
            foreach ($k in @('autohide', 'clock', 'monitor', 'net', 'therm', 'boost', 'hotkey', 'winkey', 'sysswitch', 'autostart')) {
                $featObj[$k] = [bool]$script:featDraft[$k]
            }
            $raw | Add-Member -NotePropertyName features -NotePropertyValue ([pscustomobject]$featObj) -Force
            [IO.File]::WriteAllText($cfgPath, ($raw | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
            Write-Trace ('feat saved: ' + ($featObj | ConvertTo-Json -Compress))
        } catch {
            Write-Trace ('save features failed: ' + $_.Exception.Message)
        }
        try { Set-Autostart ([bool]$script:featDraft['autostart']) } catch { }
        $fw.Close()
        Restart-Panel
    })
    [void]$foot.Children.Add($save)

    [void]$sp.Children.Add($foot)

    # 空白处可以拖动窗口，Esc 关掉。
    # 注意：整卡 DragMove 会吃掉开关的 MouseUp，所以碰到带 noDrag 标记的行/开关就跳过拖动。
    $card.Add_MouseLeftButtonDown({
        param($s, $e)
        $node = $e.OriginalSource
        while ($node -and $node -ne $card) {
            if ("$($node.Tag)" -eq 'noDrag') { return }
            $node = [System.Windows.Media.VisualTreeHelper]::GetParent($node)
        }
        try { $fw.DragMove() } catch { }
    })
    $fw.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $fw.Close(); $e.Handled = $true } })
    $fw.Add_ContentRendered({
        try { $fw.Activate() | Out-Null; $fw.Focus() | Out-Null } catch { }
        Write-Trace ('featwin shown {0}x{1} at {2},{3}' -f $fw.ActualWidth, $fw.ActualHeight, $fw.Left, $fw.Top)
        Write-Trace ('featwin refs={0} draft={1}' -f $script:toggleRefs.Count, $script:featDraft.Count)
        # 调试用：设 TP_SHOT=<png 路径> 时把功能窗按 2 倍渲染成图再关窗退出。
        # 走 RenderTargetBitmap 而不是截屏：WPF 自己画自己的视觉树，不依赖窗口站在哪个会话、
        # 也不会被别的窗口压住 —— PrintWindow 在这台机器上随机抓不到东西就是这个原因。
        if ($env:TP_SHOT) {
            try {
                $fw.UpdateLayout()
                $pw = [int][math]::Round($fw.ActualWidth * 2)
                $ph = [int][math]::Round($fw.ActualHeight * 2)
                $rtb = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($pw, $ph, 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($fw)
                $enc = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [System.IO.File]::Open($env:TP_SHOT, [System.IO.FileMode]::Create)
                $enc.Save($fs)
                $fs.Close()
                Write-Trace ('shot -> {0} {1}x{2}' -f $env:TP_SHOT, $pw, $ph)
            } catch { Write-Trace ('shot failed: ' + $_.Exception.Message) }
            $fw.Close()
        }
    })
    [void]$fw.ShowDialog()
}
$miFeatures.Add_Click({ Show-FeatureWindow })

# ---------------------------------------------------------------- 系统状态
# 一张卡片看清三件事：物理内存吃多少、提交量顶到哪、内核占了多少；
# 外加实时上下行和分档清理。数值全部来自 GlobalMemoryStatusEx / GetPerformanceInfo，
# 和任务管理器同源，不自造"可用""总计"这类口径。
function New-MetricBlock {
    param([string]$Label, [string]$Accent)

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '10'
    $card.Background = New-Brush $theme.card
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '14,9,14,10'
    $card.Margin = '0,0,0,9'

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $head = New-Object System.Windows.Controls.Grid
    $c0 = New-Object System.Windows.Controls.ColumnDefinition
    $c0.Width = '*'
    $c1 = New-Object System.Windows.Controls.ColumnDefinition
    $c1.Width = 'Auto'
    [void]$head.ColumnDefinitions.Add($c0)
    [void]$head.ColumnDefinitions.Add($c1)

    $name = New-Object System.Windows.Controls.TextBlock
    $name.Text = $Label
    $name.FontFamily = 'Microsoft YaHei UI'
    $name.FontSize = 11.5
    $name.Foreground = New-Brush $theme.muted
    [System.Windows.Controls.Grid]::SetColumn($name, 0)
    [void]$head.Children.Add($name)

    $pct = New-Object System.Windows.Controls.TextBlock
    $pct.FontFamily = 'Consolas'
    $pct.FontSize = 15
    $pct.Foreground = New-Brush $Accent
    $pct.Text = '--'
    [System.Windows.Controls.Grid]::SetColumn($pct, 1)
    [void]$head.Children.Add($pct)

    [void]$sp.Children.Add($head)

    # 轨道 + 填充条。固定 460 宽，窗口尺寸不变，免得每次刷新触发布局
    $track = New-Object System.Windows.Controls.Border
    $track.Height = 4
    $track.CornerRadius = '2'
    $track.Background = New-Brush $theme.input
    $track.Margin = '0,7,0,7'
    $track.HorizontalAlignment = 'Left'
    $track.Width = 460
    [void]$sp.Children.Add($track)

    $fill = New-Object System.Windows.Controls.Border
    $fill.Height = 4
    $fill.CornerRadius = '2'
    $fill.Background = New-Brush $Accent
    $fill.HorizontalAlignment = 'Left'
    $fill.Width = 0
    $fill.Margin = '0,-11,0,7'
    [void]$sp.Children.Add($fill)

    $det = New-Object System.Windows.Controls.TextBlock
    $det.FontFamily = 'Microsoft YaHei UI'
    $det.FontSize = 10.5
    $det.Foreground = New-Brush $theme.faint
    $det.Text = ' '
    [void]$sp.Children.Add($det)

    return [pscustomobject]@{ Card = $card; Pct = $pct; Detail = $det; Fill = $fill }
}

function Format-GB([double]$bytes) {
    if ($bytes -lt 0) { return '--' }
    $gb = $bytes / 1GB
    if ($gb -ge 10) { return ('{0:0.0} GB' -f $gb) }
    return ('{0:0.00} GB' -f $gb)
}

# 累计流量这种小数目用 GB 会一律显示 0.00，不到 1 GB 就换 MB
function Format-Vol([double]$bytes) {
    if ($bytes -lt 0) { return '--' }
    if ($bytes -ge 1GB) { return (Format-GB $bytes) }
    if ($bytes -ge 1MB) { return ('{0:0} MB' -f ($bytes / 1MB)) }
    return ('{0:0} KB' -f ($bytes / 1KB))
}

# ---------------------------------------------------------------- 流量账本
# TrafficMonitor 用 history_traffic.dat 存历史流量，换周看。它存二进制，
# 这里存一份 JSON：人能读懂，坏了能手改，换机器能直接拷。
# 只记「开着面板并且开着网速」的那段时间——没采样就不知道走了多少流量，
# 宁可账目偏少，也不去猜一个数字出来。
$script:trafficPath = Join-Path $configRoot 'traffic.json'
$script:traffic = $null
$script:trafficDirty = 0
$script:trafficKeepDays = 120

function Read-Traffic {
    $d = [ordered]@{ days = [ordered]@{}; totalIn = [int64]0; totalOut = [int64]0 }
    try {
        if (Test-Path -LiteralPath $script:trafficPath) {
            $j = [IO.File]::ReadAllText($script:trafficPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.days) {
                foreach ($p in $j.days.PSObject.Properties) {
                    $d.days[$p.Name] = [ordered]@{ i = [int64]$p.Value.i; o = [int64]$p.Value.o }
                }
            }
            if ($null -ne $j.totalIn)  { $d.totalIn  = [int64]$j.totalIn }
            if ($null -ne $j.totalOut) { $d.totalOut = [int64]$j.totalOut }
        }
    } catch {
        Write-Trace ('traffic read failed, start fresh: ' + $_.Exception.Message)
    }
    return $d
}

function Save-Traffic {
    if ($null -eq $script:traffic) { return }
    try {
        # 只留最近 120 天：条数不封顶的话，一年后这个文件会变成几百 KB 的垃圾
        $keys = @($script:traffic.days.Keys | Sort-Object)
        if ($keys.Count -gt $script:trafficKeepDays) {
            $drop = $keys[0..($keys.Count - $script:trafficKeepDays - 1)]
            foreach ($k in $drop) { $script:traffic.days.Remove($k) }
        }
        $o = [ordered]@{
            totalIn  = [int64]$script:traffic.totalIn
            totalOut = [int64]$script:traffic.totalOut
            days     = $script:traffic.days
        }
        [IO.File]::WriteAllText($script:trafficPath,
            ($o | ConvertTo-Json -Depth 6),
            (New-Object Text.UTF8Encoding $false))
        $script:trafficDirty = 0
    } catch {
        Write-Trace ('traffic save failed: ' + $_.Exception.Message)
    }
}

function Add-Traffic([int64]$din, [int64]$dout) {
    if ($din -le 0 -and $dout -le 0) { return }
    if ($null -eq $script:traffic) { $script:traffic = Read-Traffic }
    $k = (Get-Date).ToString('yyyy-MM-dd')
    if (-not $script:traffic.days.Contains($k)) {
        $script:traffic.days[$k] = [ordered]@{ i = [int64]0; o = [int64]0 }
    }
    $day = $script:traffic.days[$k]
    $day.i += $din
    $day.o += $dout
    $script:traffic.totalIn += $din
    $script:traffic.totalOut += $dout
    $script:trafficDirty++
    # 30 秒落一次盘：太勤会磨盘，太懒关机会丢一大段
    if ($script:trafficDirty -ge 30) { Save-Traffic }
}

# 从某一天（含）到现在的合计，返回 @(下行, 上行)
function Get-TrafficFrom([datetime]$from) {
    if ($null -eq $script:traffic) { $script:traffic = Read-Traffic }
    $i = [int64]0; $o = [int64]0
    foreach ($k in $script:traffic.days.Keys) {
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($k, 'yyyy-MM-dd', $null,
                [System.Globalization.DateTimeStyles]::None, [ref]$d)) { continue }
        if ($d.Date -ge $from.Date) {
            $i += [int64]$script:traffic.days[$k].i
            $o += [int64]$script:traffic.days[$k].o
        }
    }
    return @($i, $o)
}

# 一周从周一开始：TrafficMonitor 里那是可选项，这里是固定值——
# 多一个设置项就多一处能配错的地方
function Get-WeekStart {
    $t = (Get-Date).Date
    $dow = [int]$t.DayOfWeek          # 周日是 0
    $back = if ($dow -eq 0) { 6 } else { $dow - 1 }
    return $t.AddDays(-$back)
}

function Show-SysStatus {
    $sw = New-Object System.Windows.Window
    $sw.WindowStyle = 'None'
    $sw.AllowsTransparency = $true
    $sw.Background = 'Transparent'
    $sw.Width = 520
    $sw.Height = 712
    $sw.WindowStartupLocation = 'CenterScreen'
    $sw.Topmost = $true
    $sw.ShowInTaskbar = $false

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '16'
    $card.Background = New-Brush $theme.background
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '24,20,24,18'
    $sw.Content = $card

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '系统状态'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$sp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = '每一格都来自系统自己的计数，1 秒刷新一次。'
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11.5
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,14'
    [void]$sp.Children.Add($sub)

    $mPhys   = New-MetricBlock '物理内存' $theme.accent
    $mCommit = New-MetricBlock '提交量 / 页面文件' $theme.accent
    $mKern   = New-MetricBlock '内核与系统缓存' '#8C6BFF'
    [void]$sp.Children.Add($mPhys.Card)
    [void]$sp.Children.Add($mCommit.Card)
    [void]$sp.Children.Add($mKern.Card)

    # ---- 处理器与磁盘：温度、当前频率、磁盘吞吐 ----
    # 温度是 ACPI 热区（开尔文×10 除以 10 再减 273.15），频率是
    # "% Processor Performance" 乘标称频率，磁盘是 PhysicalDisk 的两个字节计数。
    # 三样都在普通账户下可读，采样成本合计不到 1ms。
    $cpuCard = New-Object System.Windows.Controls.Border
    $cpuCard.CornerRadius = '10'
    $cpuCard.Background = New-Brush $theme.card
    $cpuCard.BorderBrush = New-Brush $theme.border
    $cpuCard.BorderThickness = '1'
    $cpuCard.Padding = '14,9,14,10'
    $cpuCard.Margin = '0,0,0,12'
    $cpuSp = New-Object System.Windows.Controls.StackPanel
    $cpuCard.Child = $cpuSp

    $cpuHead = New-Object System.Windows.Controls.Grid
    $cc0 = New-Object System.Windows.Controls.ColumnDefinition
    $cc0.Width = 'Auto'
    $cc1 = New-Object System.Windows.Controls.ColumnDefinition
    $cc1.Width = '*'
    $cc2 = New-Object System.Windows.Controls.ColumnDefinition
    $cc2.Width = 'Auto'
    [void]$cpuHead.ColumnDefinitions.Add($cc0)
    [void]$cpuHead.ColumnDefinitions.Add($cc1)
    [void]$cpuHead.ColumnDefinitions.Add($cc2)

    $cpuName = New-Object System.Windows.Controls.TextBlock
    $cpuName.Text = '处理器与磁盘'
    $cpuName.FontFamily = 'Microsoft YaHei UI'
    $cpuName.FontSize = 11.5
    $cpuName.Foreground = New-Brush $theme.muted
    $cpuName.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($cpuName, 0)
    [void]$cpuHead.Children.Add($cpuName)

    $cpuNow = New-Object System.Windows.Controls.TextBlock
    $cpuNow.FontFamily = 'Consolas'
    $cpuNow.FontSize = 15
    $cpuNow.Foreground = New-Brush $theme.text
    $cpuNow.Text = '--°  ·  -- MHz'
    $cpuNow.HorizontalAlignment = 'Right'
    $cpuNow.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($cpuNow, 2)
    [void]$cpuHead.Children.Add($cpuNow)
    [void]$cpuSp.Children.Add($cpuHead)

    $diskNow = New-Object System.Windows.Controls.TextBlock
    $diskNow.FontFamily = 'Microsoft YaHei UI'
    $diskNow.FontSize = 10.5
    $diskNow.Foreground = New-Brush $theme.faint
    $diskNow.Margin = '0,6,0,0'
    $diskNow.Text = '磁盘  读 --  ·  写 --'
    [void]$cpuSp.Children.Add($diskNow)
    [void]$sp.Children.Add($cpuCard)

    # 网络不画进度条：带宽没有"用满 100%"这回事，档位是运营商定的
    $netCard = New-Object System.Windows.Controls.Border
    $netCard.CornerRadius = '10'
    $netCard.Background = New-Brush $theme.card
    $netCard.BorderBrush = New-Brush $theme.border
    $netCard.BorderThickness = '1'
    $netCard.Padding = '14,9,14,10'
    $netCard.Margin = '0,0,0,12'
    $netSp = New-Object System.Windows.Controls.StackPanel
    $netCard.Child = $netSp

    $netHead = New-Object System.Windows.Controls.Grid
    $nc0 = New-Object System.Windows.Controls.ColumnDefinition
    $nc0.Width = 'Auto'
    $nc1 = New-Object System.Windows.Controls.ColumnDefinition
    $nc1.Width = '*'
    $nc2 = New-Object System.Windows.Controls.ColumnDefinition
    $nc2.Width = 'Auto'
    [void]$netHead.ColumnDefinitions.Add($nc0)
    [void]$netHead.ColumnDefinitions.Add($nc1)
    [void]$netHead.ColumnDefinitions.Add($nc2)

    $netName = New-Object System.Windows.Controls.TextBlock
    $netName.Text = '网络'
    $netName.FontFamily = 'Microsoft YaHei UI'
    $netName.FontSize = 11.5
    $netName.Foreground = New-Brush $theme.muted
    $netName.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($netName, 0)
    [void]$netHead.Children.Add($netName)

    $netNow = New-Object System.Windows.Controls.TextBlock
    $netNow.FontFamily = 'Consolas'
    $netNow.FontSize = 15
    $netNow.Foreground = New-Brush '#2FD4A0'
    $netNow.Text = '↓ --    ↑ --'
    $netNow.HorizontalAlignment = 'Right'
    $netName.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($netNow, 2)
    [void]$netHead.Children.Add($netNow)
    [void]$netSp.Children.Add($netHead)

    $netTotal = New-Object System.Windows.Controls.TextBlock
    $netTotal.FontFamily = 'Microsoft YaHei UI'
    $netTotal.FontSize = 10.5
    $netTotal.Foreground = New-Brush $theme.faint
    $netTotal.Margin = '0,6,0,0'
    $netTotal.Text = '本次运行累计 --'
    [void]$netSp.Children.Add($netTotal)

    # 今日 / 本周：跨重启的账本，数据来自 traffic.json，不是内存里的计数器
    $netToday = New-Object System.Windows.Controls.TextBlock
    $netToday.FontFamily = 'Microsoft YaHei UI'
    $netToday.FontSize = 10.5
    $netToday.Foreground = New-Brush $theme.faint
    $netToday.Margin = '0,3,0,0'
    $netToday.Text = '今日 ↓ --  ·  ↑ --'
    [void]$netSp.Children.Add($netToday)

    $netWeek = New-Object System.Windows.Controls.TextBlock
    $netWeek.FontFamily = 'Microsoft YaHei UI'
    $netWeek.FontSize = 10.5
    $netWeek.Foreground = New-Brush $theme.faint
    $netWeek.Margin = '0,3,0,0'
    $netWeek.Text = '本周 ↓ --  ·  ↑ --'
    [void]$netSp.Children.Add($netWeek)
    [void]$sp.Children.Add($netCard)

    # ---- 五档清理 ----
    # 分两行放：第一行是"不出事"的三档（纯缓存页，丢了没有副作用），
    # 第二行是会写回磁盘或要压缩的两档。按杀伤力分组，不按字母排。
    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = 'Horizontal'
    $btnRow.Margin = '0,2,0,0'
    $btnRow2 = New-Object System.Windows.Controls.StackPanel
    $btnRow2.Orientation = 'Horizontal'
    $btnRow2.Margin = '0,8,0,0'

    $mkBtn = {
        param([string]$Text, [string]$Bg, [string]$Fg, [bool]$Danger)
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '9'
        $b.Padding = '13,7'
        $b.Margin = '0,0,8,0'
        $b.Background = New-Brush $Bg
        $b.Cursor = 'Hand'
        $b.Tag = 'noDrag'
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $Text
        $t.FontFamily = 'Microsoft YaHei UI'
        $t.FontSize = 11.5
        $t.Foreground = New-Brush $Fg
        $b.Child = $t
        return $b
    }

    $isAdmin = $false
    if ($script:nativeOk) { try { $isAdmin = [TP2.Deep]::IsAdmin() } catch { } }

    $btnWork = & $mkBtn '回收工作集' $theme.accent '#FFFFFF' $false
    $btnLow  = & $mkBtn '清低优先待机' $(if ($isAdmin) { $theme.card } else { $theme.input }) $(if ($isAdmin) { $theme.text } else { $theme.faint }) $true
    $btnStandby = & $mkBtn '清待机列表' $(if ($isAdmin) { $theme.card } else { $theme.input }) $(if ($isAdmin) { $theme.text } else { $theme.faint }) $true
    $btnMod  = & $mkBtn '清已修改页' $(if ($isAdmin) { $theme.card } else { $theme.input }) $(if ($isAdmin) { $theme.text } else { $theme.faint }) $true
    $btnCache = & $mkBtn '清文件缓存' $(if ($isAdmin) { $theme.card } else { $theme.input }) $(if ($isAdmin) { $theme.text } else { $theme.faint }) $true
    [void]$btnRow.Children.Add($btnWork)
    [void]$btnRow.Children.Add($btnLow)
    [void]$btnRow.Children.Add($btnStandby)
    [void]$btnRow2.Children.Add($btnMod)
    [void]$btnRow2.Children.Add($btnCache)
    [void]$sp.Children.Add($btnRow)
    [void]$sp.Children.Add($btnRow2)

    $tip = New-Object System.Windows.Controls.TextBlock
    $tip.FontFamily = 'Microsoft YaHei UI'
    $tip.FontSize = 10.5
    $tip.Foreground = New-Brush $theme.faint
    $tip.Margin = '0,9,0,0'
    $tip.TextWrapping = 'Wrap'
    $tip.Text = if ($isAdmin) {
        '五档都能用。第一行三档只丢缓存页，进程下次用到自己读回来；第二行「清已修改页」要先写回磁盘，会卡一下，「清文件缓存」之后几秒读盘会慢。'
    } else {
        '当前不是管理员：只有「回收工作集」可用。其余四档都要动内核内存管理，Windows 不给普通账户这个权限。'
    }
    [void]$sp.Children.Add($tip)

    # 后两档要管理员。不开后门、不弹"请自行以管理员运行"的说明书，
    # 直接在这里给一个能点的入口：提权重启，旧的这份自己退掉，免得两个胶囊叠着。
    if (-not $isAdmin) {
        $relink = New-Object System.Windows.Controls.TextBlock
        $relink.FontFamily = 'Microsoft YaHei UI'
        $relink.FontSize = 10.5
        $relink.Foreground = New-Brush $theme.accent
        $relink.Margin = '0,5,0,0'
        $relink.Cursor = 'Hand'
        $relink.Text = '→ 以管理员身份重启面板，解锁另外四档'
        $script:relaunchSelf = {
            try {
                $exe = $env:TOOLSPANEL_EXE
                if ($exe -and (Test-Path -LiteralPath $exe)) {
                    Start-Process -FilePath $exe -Verb RunAs
                } else {
                    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
                        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:selfPath)
                }
                Write-Trace 'relaunch as admin'
                $script:quitting = $true
                $script:win.Close()
            } catch {
                Write-Trace ('relaunch failed: ' + $_.Exception.Message)
                $msg.Text = '提权被取消了，后两档仍旧不可用。'
            }
        }
        $relink.Add_MouseLeftButtonUp({
            & $script:relaunchSelf
        }.GetNewClosure())
        [void]$sp.Children.Add($relink)
    }

    $msg = New-Object System.Windows.Controls.TextBlock
    $msg.FontFamily = 'Microsoft YaHei UI'
    $msg.FontSize = 11
    $msg.Foreground = New-Brush $theme.accent
    $msg.Margin = '0,8,0,0'
    $msg.Text = ' '
    [void]$sp.Children.Add($msg)

    # ---- 刷新 ----
    $refresh = {
        # 不先看 nativeOk：那个标志只是给别处省事的开关，真出错这里自己记日志，
        # 免得标志出问题时整块界面变成一排 "--" 又查不出原因
        try {
            $pi = New-Object 'TP2.Sys+PERFINFO'
            $okPi = [TP2.Sys]::GetPerformanceInfo($pi, $pi.cb)
            if (-not $okPi) { Write-Trace ('sys refresh: perfinfo false cb=' + $pi.cb) } else {
            $ps2 = [int64]$pi.PageSize
            $physTotal = [int64]$pi.PhysicalTotal * $ps2
            $physAvail = [int64]$pi.PhysicalAvailable * $ps2
            $comTotal  = [int64]$pi.CommitTotal * $ps2
            $comLimit  = [int64]$pi.CommitLimit * $ps2
            $kern      = [int64]$pi.KernelTotal * $ps2
            $cache     = [int64]$pi.SystemCache * $ps2

            $physUsed = $physTotal - $physAvail
            $rp = if ($physTotal -gt 0) { $physUsed / $physTotal } else { 0 }
            $mPhys.Pct.Text = ('{0:0.0}%' -f ($rp * 100))
            $mPhys.Detail.Text = ('可用 {0} / 共 {1}' -f (Format-GB $physAvail), (Format-GB $physTotal))
            $mPhys.Fill.Width = [Math]::Max(0, [Math]::Min(460, [int](460 * $rp)))

            $rc = if ($comLimit -gt 0) { $comTotal / $comLimit } else { 0 }
            $mCommit.Pct.Text = ('{0:0.0}%' -f ($rc * 100))
            $mCommit.Detail.Text = ('已提交 {0} / 上限 {1}' -f (Format-GB $comTotal), (Format-GB $comLimit))
            $mCommit.Fill.Width = [Math]::Max(0, [Math]::Min(460, [int](460 * $rc)))

            # 内核没有"上限"这回事，主值给内核+缓存的合计，条按合计占物理内存的比例画
            # （只显示内核单独一个数会和下面的两个分项对不上，看着像算错）
            $kc = $kern + $cache
            $rk = if ($physTotal -gt 0) { $kc / $physTotal } else { 0 }
            $mKern.Pct.Text = (Format-GB $kc)
            $mKern.Detail.Text = ('内核 {0}  ·  系统缓存 {1}' -f (Format-GB $kern), (Format-GB $cache))
            $mKern.Fill.Width = [Math]::Max(0, [Math]::Min(460, [int](460 * $rk)))
            }
        } catch {
            Write-Trace ('sys refresh mem failed: ' + $_.Exception.Message)
        }

        try {
            [TP2.Net]::Sample()
            $inKb = [double][TP2.Net]::KBIn
            $outKb = [double][TP2.Net]::KBOut
            $netNow.Text = ('↓ {0}/s    ↑ {1}/s' -f (Format-Speed $inKb), (Format-Speed $outKb))
            $netTotal.Text = ('本次运行累计  ↓ {0}  ·  ↑ {1}' -f (Format-Vol ([double][TP2.Net]::TotalIn)), (Format-Vol ([double][TP2.Net]::TotalOut)))
            $ti = Get-TrafficFrom (Get-Date).Date
            $wi = Get-TrafficFrom (Get-WeekStart)
            $netToday.Text = ('今日  ↓ {0}  ·  ↑ {1}' -f (Format-Vol ([double]$ti[0])), (Format-Vol ([double]$ti[1])))
            $netWeek.Text  = ('本周  ↓ {0}  ·  ↑ {1}' -f (Format-Vol ([double]$wi[0])), (Format-Vol ([double]$wi[1])))
        } catch { Write-Trace ('sys refresh net failed: ' + $_.Exception.Message) }

        try {
            [TP2.Perf]::Sample()
            $tc = [double][TP2.Perf]::TempC
            $fm = [double][TP2.Perf]::FreqMhz
            $cpuNow.Text = ('{0}  ·  {1}' -f $(if ($tc -gt 0) { '{0:0.0}°' -f $tc } else { '--°' }),
                                         $(if ($fm -gt 0) { '{0:0} MHz' -f $fm } else { '-- MHz' }))
            # 80 度以上才用红色：这台机器的常态是 45–65，红了就该检查散热了
            $cpuNow.Foreground = New-Brush $(if ($tc -ge 80) { $theme.danger } else { $theme.text })
            $diskNow.Text = ('磁盘  读 {0}  ·  写 {1}' -f (Format-Speed ([double][TP2.Perf]::DiskReadKb)),
                                                       (Format-Speed ([double][TP2.Perf]::DiskWriteKb)))
        } catch { Write-Trace ('sys refresh perf failed: ' + $_.Exception.Message) }
    }.GetNewClosure()

    & $refresh
    $sw.Add_ContentRendered({ & $refresh })

    $script:sysTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:sysTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
    $script:sysTimer.Add_Tick({ & $refresh })
    $script:sysTimer.Start()
    $sw.Add_Closed({ try { $script:sysTimer.Stop() } catch { } })

    # ---- 三档清理 ----
    # 事件处理器都套 GetNewClosure：这些脚本块要等用户点下去才跑，
    # 那时 Show-SysStatus 早就返回了，不闭包的话 $msg / $isAdmin 全是空。
    $btnWork.Add_MouseLeftButtonUp(({
        $msg.Text = '正在回收…'
        $msg.Foreground = New-Brush $theme.muted
        if (Invoke-Boost) {
            $waiter = New-Object System.Windows.Threading.DispatcherTimer
            $waiter.Interval = [TimeSpan]::FromMilliseconds(400)
            $waiter.Add_Tick(({
                if (-not [TP2.Boost]::Running) {
                    $waiter.Stop()
                    if ($script:boostBusy) {
                        $script:boostBusy = $false
                        $script:boostLast = Get-Date
                        $freed = [int][TP2.Boost]::LastFreed
                        $script:boostNote = ('↓{0}MB' -f $freed)
                        $script:boostNoteAt = Get-Date
                        $msg.Text = ('回收 {0} MB，各进程下次用到会自己读回来' -f $freed)
                        $msg.Foreground = New-Brush $theme.accent
                    }
                }
            }).GetNewClosure())
            $waiter.Start()
        } else {
            $msg.Text = '没跑起来，看 panel.log'
        }
    }).GetNewClosure())

    $btnLow.Add_MouseLeftButtonUp(({
        if (-not $isAdmin) {
            $msg.Text = '需要以管理员身份运行面板才能清待机列表'
            $msg.Foreground = New-Brush $theme.danger
            return
        }
        $msg.Text = '正在清低优先级待机页…'
        $msg.Foreground = New-Brush $theme.muted
        $ok = $false
        try { $ok = [TP2.Deep]::PurgeLowPriority() } catch { }
        if ($ok) {
            $msg.Text = '低优先级待机页已丢弃。这档只动系统认为最不急的干净页，缺页代价最小'
            $msg.Foreground = New-Brush $theme.accent
        } else {
            $msg.Text = '系统拒绝了这个请求（SeProfileSingleProcessPrivilege 没拿到）'
            $msg.Foreground = New-Brush $theme.danger
        }
        & $refresh
    }).GetNewClosure())

    $btnMod.Add_MouseLeftButtonUp(({
        if (-not $isAdmin) {
            $msg.Text = '需要以管理员身份运行面板才能清已修改页'
            $msg.Foreground = New-Brush $theme.danger
            return
        }
        $msg.Text = '正在清已修改页…'
        $msg.Foreground = New-Brush $theme.muted
        $ok = $false
        $t0 = Get-Date
        try { $ok = [TP2.Deep]::PurgeModified() } catch { }
        $ms = [int]((Get-Date) - $t0).TotalMilliseconds
        if ($ok) {
            $msg.Text = ('已修改页已清（{0} ms）。这档要先把这些页写回磁盘，所以比另外两档慢' -f $ms)
            $msg.Foreground = New-Brush $theme.accent
        } else {
            $msg.Text = '系统拒绝了这个请求（SeProfileSingleProcessPrivilege 没拿到）'
            $msg.Foreground = New-Brush $theme.danger
        }
        & $refresh
    }).GetNewClosure())

    $btnStandby.Add_MouseLeftButtonUp(({
        if (-not $isAdmin) {
            $msg.Text = '需要以管理员身份运行面板才能清待机列表'
            $msg.Foreground = New-Brush $theme.danger
            return
        }
        $msg.Text = '正在清待机列表…'
        $msg.Foreground = New-Brush $theme.muted
        $ok = $false
        try { $ok = [TP2.Deep]::PurgeStandby() } catch { }
        if ($ok) {
            $msg.Text = '待机列表已清空，物理内存里的缓存页被直接丢弃'
            $msg.Foreground = New-Brush $theme.accent
        } else {
            $msg.Text = '系统拒绝了这个请求（特权没拿到），可能被组策略限制'
            $msg.Foreground = New-Brush $theme.danger
        }
        & $refresh
    }).GetNewClosure())

    $btnCache.Add_MouseLeftButtonUp(({
        if (-not $isAdmin) {
            $msg.Text = '需要以管理员身份运行面板才能清文件缓存'
            $msg.Foreground = New-Brush $theme.danger
            return
        }
        $msg.Text = '正在清文件缓存…'
        $msg.Foreground = New-Brush $theme.muted
        $ok = $false
        try { $ok = [TP2.Deep]::FlushFileCache() } catch { }
        if ($ok) {
            $msg.Text = '文件缓存已压缩并交还系统；接下来几秒读盘会慢一点，属正常'
            $msg.Foreground = New-Brush $theme.accent
        } else {
            $msg.Text = '系统拒绝了这个请求（SeIncreaseQuotaPrivilege 没拿到）'
            $msg.Foreground = New-Brush $theme.danger
        }
        & $refresh
    }).GetNewClosure())

    # 拖动、Esc 关闭，跟功能窗一套规矩
    $card.Add_MouseLeftButtonDown({
        param($s, $e)
        $node = $e.OriginalSource
        while ($node -and $node -ne $card) {
            if ("$($node.Tag)" -eq 'noDrag') { return }
            $node = [System.Windows.Media.VisualTreeHelper]::GetParent($node)
        }
        try { $sw.DragMove() } catch { }
    })
    $sw.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $sw.Close(); $e.Handled = $true } })

    $sw.Add_ContentRendered({
        try { $sw.Activate() | Out-Null; $sw.Focus() | Out-Null } catch { }
        Write-Trace ('syswin shown {0}x{1}' -f $sw.ActualWidth, $sw.ActualHeight)
        if ($env:TP_SHOT) {
            try {
                $sw.UpdateLayout()
                $pw = [int][math]::Round($sw.ActualWidth * 2)
                $ph = [int][math]::Round($sw.ActualHeight * 2)
                $rtb = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($pw, $ph, 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($sw)
                $enc = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [System.IO.File]::Open($env:TP_SHOT, [System.IO.FileMode]::Create)
                $enc.Save($fs)
                $fs.Close()
                Write-Trace ('sysshot -> {0}' -f $env:TP_SHOT)
            } catch { Write-Trace ('sysshot failed: ' + $_.Exception.Message) }
            $sw.Close()
        }
    })

    [void]$sw.ShowDialog()
}

# ---------------------------------------------------------------- 阈值提醒
# 对应 TrafficMonitor 的 notify_tip：某项压过阈值就提醒。它弹气泡，这里不弹——
# 胶囊本来就一直在屏幕上，把它染红比弹一个会被忽略的气泡更省事。
function Show-WarnWindow {
    $ww = New-Object System.Windows.Window
    $ww.WindowStyle = 'None'
    $ww.AllowsTransparency = $true
    $ww.Background = 'Transparent'
    $ww.Width = 430
    $ww.Height = 322
    $ww.WindowStartupLocation = 'CenterScreen'
    $ww.Topmost = $true
    $ww.ShowInTaskbar = $false

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '16'
    $card.Background = New-Brush $theme.background
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '24,20,24,18'
    $ww.Content = $card

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '阈值提醒'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$sp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = '压过阈值时胶囊描边转红、前面亮一个「!」；回落到阈值以下 5 个点才复位。网速填 0 表示不提醒。'
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,14'
    $sub.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($sub)

    $mkRow = {
        param([string]$Label, [string]$Unit, [int]$Value)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = '0,0,0,8'
        $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = '*'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = 'Auto'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = '64'
        [void]$g.ColumnDefinitions.Add($c0)
        [void]$g.ColumnDefinitions.Add($c1)
        [void]$g.ColumnDefinitions.Add($c2)

        $l = New-Object System.Windows.Controls.TextBlock
        $l.Text = $Label
        $l.FontFamily = 'Microsoft YaHei UI'
        $l.FontSize = 12
        $l.Foreground = New-Brush $theme.text
        $l.VerticalAlignment = 'Center'
        [void]$g.Children.Add($l)

        $tb = New-Object System.Windows.Controls.TextBox
        $tb.Text = [string]$Value
        $tb.FontFamily = 'Consolas'
        $tb.FontSize = 12
        $tb.Width = 62
        $tb.Height = 26
        $tb.Padding = '6,3'
        $tb.TextAlignment = 'Right'
        $tb.Background = New-Brush $theme.input
        $tb.Foreground = New-Brush $theme.text
        $tb.BorderBrush = New-Brush $theme.border
        $tb.BorderThickness = '1'
        $tb.Tag = 'noDrag'
        [System.Windows.Controls.Grid]::SetColumn($tb, 1)
        [void]$g.Children.Add($tb)

        $u = New-Object System.Windows.Controls.TextBlock
        $u.Text = $Unit
        $u.FontFamily = 'Microsoft YaHei UI'
        $u.FontSize = 11
        $u.Foreground = New-Brush $theme.muted
        $u.VerticalAlignment = 'Center'
        $u.Margin = '8,0,0,0'
        [System.Windows.Controls.Grid]::SetColumn($u, 2)
        [void]$g.Children.Add($u)

        [void]$sp.Children.Add($g)
        return $tb
    }

    $tbCpu  = & $mkRow 'CPU 占用' '%'     $script:warnCpu
    $tbMem  = & $mkRow '内存占用' '%'     $script:warnMem
    $tbTemp = & $mkRow 'CPU 温度' '℃'     $script:warnTemp
    $tbNet  = & $mkRow '下行网速' 'KB/s'  ([int]$script:warnNetKB)

    $foot = New-Object System.Windows.Controls.StackPanel
    $foot.Orientation = 'Horizontal'
    $foot.HorizontalAlignment = 'Right'
    $foot.Margin = '0,10,0,0'
    [void]$sp.Children.Add($foot)

    $cancel = New-Object System.Windows.Controls.Border
    $cancel.CornerRadius = '9'
    $cancel.Padding = '16,7'
    $cancel.Cursor = 'Hand'
    $cancel.Tag = 'noDrag'
    $ct = New-Object System.Windows.Controls.TextBlock
    $ct.Text = '取消'
    $ct.FontFamily = 'Microsoft YaHei UI'
    $ct.FontSize = 12
    $ct.Foreground = New-Brush $theme.muted
    $cancel.Child = $ct
    $cancel.Add_MouseLeftButtonUp({ $ww.Close() }.GetNewClosure())
    [void]$foot.Children.Add($cancel)

    $save = New-Object System.Windows.Controls.Border
    $save.CornerRadius = '9'
    $save.Padding = '18,7'
    $save.Margin = '8,0,0,0'
    $save.Background = New-Brush $theme.accent
    $save.Cursor = 'Hand'
    $save.Tag = 'noDrag'
    $st = New-Object System.Windows.Controls.TextBlock
    $st.Text = '保存并应用'
    $st.FontFamily = 'Microsoft YaHei UI'
    $st.FontSize = 12
    $st.Foreground = New-Brush '#FFFFFF'
    $save.Child = $st
    $save.Add_MouseLeftButtonUp({
        try {
            $raw = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $wc = [ordered]@{
                cpu         = [int]$tbCpu.Text
                mem         = [int]$tbMem.Text
                temp        = [int]$tbTemp.Text
                netKB       = [int64]$tbNet.Text
                cooldownSec = $script:warnCooldown
            }
            $raw | Add-Member -NotePropertyName warn -NotePropertyValue ([pscustomobject]$wc) -Force
            [IO.File]::WriteAllText($cfgPath, ($raw | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
            # 立刻生效，不必重启面板
            $script:warnCpu   = [Math]::Max(50, [Math]::Min(100, [int]$wc.cpu))
            $script:warnMem   = [Math]::Max(50, [Math]::Min(100, [int]$wc.mem))
            $script:warnTemp  = [Math]::Max(40, [Math]::Min(110, [int]$wc.temp))
            $script:warnNetKB = [int64]$wc.netKB
            Write-Trace ('warn saved: ' + ($wc | ConvertTo-Json -Compress))
        } catch {
            Write-Trace ('warn save failed: ' + $_.Exception.Message)
        }
        $ww.Close()
    }.GetNewClosure())
    [void]$foot.Children.Add($save)

    $card.Add_MouseLeftButtonDown({ param($s, $e) try { $ww.DragMove() } catch { } }.GetNewClosure())
    $ww.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $ww.Close(); $e.Handled = $true } }.GetNewClosure())

    if ($env:TP_SHOT) {
        $ww.Add_ContentRendered({
            try {
                $ww.UpdateLayout()
                $pw = [int][math]::Round($ww.ActualWidth * 2)
                $ph = [int][math]::Round($ww.ActualHeight * 2)
                $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($pw, $ph, 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($ww)
                $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [IO.File]::Open($env:TP_SHOT, [IO.FileMode]::Create)
                $enc.Save($fs); $fs.Close()
                Write-Trace ('warnshot -> ' + $env:TP_SHOT)
            } catch { Write-Trace ('warnshot error: ' + $_.Exception.Message) }
        }.GetNewClosure())
    }

    [void]$ww.ShowDialog()
}

# ---------------------------------------------------------------- 自动清理
# 这一块是 Mem Reduct 里"自动清理"那套的等价物：按时间到点清、按内存过线清、
# 清理分轻中重三档、每次清完记一笔。区别是不装服务、不常驻驱动，面板不开就不清。

# 闭包里写不了 $script: 变量（.GetNewClosure() 会开一个新的动态模块，模块自带 script 作用域，
# 在那种脚本块里写 $script:X 落在模块上，外面看不见）。所以所有"改全局状态"的动作
# 都收进普通函数，由闭包去调函数。普通函数里的 $script: 指的就是本脚本。
function Apply-AutoCfg([bool]$on, [int]$iv, [int]$th, [int]$cd, [string]$lv) {
    $script:autoEnabled     = $on
    $script:autoIntervalMin = $iv
    $script:autoThreshold   = $th
    $script:autoCooldown    = $cd
    $script:autoLevel       = $lv
}
function Mark-CleanManual { $script:autoWhy = '' }

# 提权重启：中、重两档要 SeProfileSingleProcessPrivilege 之类的权限，
# 普通账户下只能降级成轻。这里不写"请右键以管理员运行"这种说明书，
# 直接拉起一个提权实例，旧的这份自己退掉——否则会并排两份胶囊。
function Restart-AsAdmin {
    try {
        if ($env:TOOLSPANEL_EXE -and (Test-Path -LiteralPath $env:TOOLSPANEL_EXE)) {
            Start-Process -FilePath $env:TOOLSPANEL_EXE -Verb RunAs
        } else {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:selfPath)
        }
        Write-Trace 'elevate: new instance launched, old one quits'
        $script:quitting = $true
        if ($script:win) { $script:win.Close() }
        return $true
    } catch {
        # 用户在 UAC 框上点了"否"也会走到这里
        Write-Trace ('elevate failed: ' + $_.Exception.Message)
        return $false
    }
}
function Set-BoostNote([string]$text) {
    $script:boostNote = $text
    $script:boostNoteAt = Get-Date
}

function Show-CleanWindow {
    Write-Trace ('cleanwin open: enabled={0} interval={1} thr={2} level={3}' -f $script:autoEnabled, $script:autoIntervalMin, $script:autoThreshold, $script:autoLevel)
    # 局部变量存一份：闭包能捕获局部变量，读 $script: 则不行
    $keepNow = [int]$script:autoLogKeep
    $cw = New-Object System.Windows.Window
    $cw.WindowStyle = 'None'
    $cw.AllowsTransparency = $true
    $cw.Background = 'Transparent'
    $cw.Width = 452
    $cw.Height = 456
    $cw.WindowStartupLocation = 'CenterScreen'
    $cw.Topmost = $true
    $cw.ShowInTaskbar = $false

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '16'
    $card.Background = New-Brush $theme.background
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '24,20,24,18'
    $cw.Content = $card

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '自动清理'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$sp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = '到点清一次、内存过线清一次，两条谁先到算谁。间隔和阈值都填 0 就是纯手动。'
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,14'
    $sub.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($sub)

    # ---- 开关那一行：一个可点的药丸，点一下反过来 ----
    $rowOn = New-Object System.Windows.Controls.Grid
    $rowOn.Margin = '0,0,0,10'
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = '*'
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = 'Auto'
    [void]$rowOn.ColumnDefinitions.Add($c0)
    [void]$rowOn.ColumnDefinitions.Add($c1)

    $lbOn = New-Object System.Windows.Controls.TextBlock
    $lbOn.Text = '自动清理'
    $lbOn.FontFamily = 'Microsoft YaHei UI'
    $lbOn.FontSize = 12
    $lbOn.Foreground = New-Brush $theme.text
    $lbOn.VerticalAlignment = 'Center'
    [void]$rowOn.Children.Add($lbOn)

    # 状态存在控件自己的 Uid 上，不放 $script: 变量：
    # .GetNewClosure() 会把脚本块绑到一个动态模块，模块里的 $script: 是另一个作用域，
    # 在读的瞬间拿到 $null——表现就是"明明开了却显示已关闭"。
    $script:cleanDraftOn = [bool]$script:autoEnabled
    $pill = New-Object System.Windows.Controls.Border
    $pill.CornerRadius = '11'
    $pill.Padding = '12,5'
    $pill.Cursor = 'Hand'
    $pill.Tag = 'noDrag'
    $pill.Uid = if ($script:cleanDraftOn) { 'on' } else { 'off' }
    $pillTxt = New-Object System.Windows.Controls.TextBlock
    $pillTxt.FontFamily = 'Microsoft YaHei UI'
    $pillTxt.FontSize = 11
    $pill.Child = $pillTxt
    [System.Windows.Controls.Grid]::SetColumn($pill, 1)
    [void]$rowOn.Children.Add($pill)
    $paintPill = {
        if ($pill.Uid -eq 'on') {
            $pill.Background = New-Brush $theme.accent
            $pillTxt.Text = '已开启'
            $pillTxt.Foreground = New-Brush '#FFFFFF'
        } else {
            $pill.Background = New-Brush $theme.input
            $pillTxt.Text = '已关闭'
            $pillTxt.Foreground = New-Brush $theme.muted
        }
    }.GetNewClosure()
    & $paintPill
    $pill.Add_MouseLeftButtonUp({
        $pill.Uid = if ($pill.Uid -eq 'on') { 'off' } else { 'on' }
        & $paintPill
    }.GetNewClosure())
    [void]$sp.Children.Add($rowOn)

    $mkRow = {
        param([string]$Label, [string]$Unit, [string]$Value)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = '0,0,0,8'
        $cc0 = New-Object System.Windows.Controls.ColumnDefinition; $cc0.Width = '*'
        $cc1 = New-Object System.Windows.Controls.ColumnDefinition; $cc1.Width = 'Auto'
        $cc2 = New-Object System.Windows.Controls.ColumnDefinition; $cc2.Width = '72'
        [void]$g.ColumnDefinitions.Add($cc0)
        [void]$g.ColumnDefinitions.Add($cc1)
        [void]$g.ColumnDefinitions.Add($cc2)

        $l = New-Object System.Windows.Controls.TextBlock
        $l.Text = $Label
        $l.FontFamily = 'Microsoft YaHei UI'
        $l.FontSize = 12
        $l.Foreground = New-Brush $theme.text
        $l.VerticalAlignment = 'Center'
        [void]$g.Children.Add($l)

        $tb = New-Object System.Windows.Controls.TextBox
        $tb.Text = $Value
        $tb.FontFamily = 'Consolas'
        $tb.FontSize = 12
        $tb.Width = 66
        $tb.Height = 26
        $tb.Padding = '6,3'
        $tb.TextAlignment = 'Right'
        $tb.Background = New-Brush $theme.input
        $tb.Foreground = New-Brush $theme.text
        $tb.BorderBrush = New-Brush $theme.border
        $tb.BorderThickness = '1'
        $tb.Tag = 'noDrag'
        [System.Windows.Controls.Grid]::SetColumn($tb, 1)
        [void]$g.Children.Add($tb)

        $u = New-Object System.Windows.Controls.TextBlock
        $u.Text = $Unit
        $u.FontFamily = 'Microsoft YaHei UI'
        $u.FontSize = 11
        $u.Foreground = New-Brush $theme.muted
        $u.VerticalAlignment = 'Center'
        $u.Margin = '8,0,0,0'
        [System.Windows.Controls.Grid]::SetColumn($u, 2)
        [void]$g.Children.Add($u)

        [void]$sp.Children.Add($g)
        return $tb
    }

    $tbInt  = & $mkRow '清理间隔（0 = 不定时）' '分钟' ([string]$script:autoIntervalMin)
    $tbThr  = & $mkRow '内存阈值（0 = 只按时间）' '%'  ([string]$script:autoThreshold)
    $tbCool = & $mkRow '两次之间至少隔' '秒' ([string]$script:autoCooldown)

    # ---- 档位：三选一 ----
    $lvHead = New-Object System.Windows.Controls.TextBlock
    $lvHead.Text = '清理档位'
    $lvHead.FontFamily = 'Microsoft YaHei UI'
    $lvHead.FontSize = 12
    $lvHead.Foreground = New-Brush $theme.text
    $lvHead.Margin = '0,6,0,6'
    [void]$sp.Children.Add($lvHead)

    $lvWrap = New-Object System.Windows.Controls.Grid
    $lvWrap.Margin = '0,0,0,6'
    for ($i = 0; $i -lt 3; $i++) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = '*'
        [void]$lvWrap.ColumnDefinitions.Add($cd)
    }
    $script:cleanDraftLevel = $script:autoLevel
    $lvBoxes = [ordered]@{}
    $paintLv = {
        foreach ($k in $lvBoxes.Keys) {
            $b = $lvBoxes[$k]
            if ($b.Uid -eq 'sel') {
                $b.Background = New-Brush $theme.accent
                $b.Child.Foreground = New-Brush '#FFFFFF'
            } else {
                $b.Background = New-Brush $theme.input
                $b.Child.Foreground = New-Brush $theme.muted
            }
        }
    }.GetNewClosure()

    $lvDefs = @(
        [pscustomobject]@{ key = 'light';  name = '轻'; col = 0 }
        [pscustomobject]@{ key = 'medium'; name = '中'; col = 1 }
        [pscustomobject]@{ key = 'heavy';  name = '重'; col = 2 }
    )
    foreach ($d in $lvDefs) {
        $key = [string]$d.key
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '9'
        $b.Padding = '0,8'
        $b.Margin = '0,0,6,0'
        $b.Cursor = 'Hand'
        $b.Tag = 'noDrag'
        [System.Windows.Controls.Grid]::SetColumn($b, [int]$d.col)
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = [string]$d.name
        $t.FontFamily = 'Microsoft YaHei UI'
        $t.FontSize = 12
        $t.HorizontalAlignment = 'Center'
        $b.Child = $t
        if ($key -eq $script:autoLevel) { $b.Uid = 'sel' }
        $lvBoxes[$key] = $b
        $b.Add_MouseLeftButtonUp({
            foreach ($k in $lvBoxes.Keys) { $lvBoxes[$k].Uid = '' }
            $b.Uid = 'sel'
            & $paintLv
        }.GetNewClosure())
        [void]$lvWrap.Children.Add($b)
    }
    & $paintLv
    [void]$sp.Children.Add($lvWrap)

    # 档位说明 + 权限现实：这两句必须写，不然用户选了"重"却发现没清掉，会以为程序坏了
    $isAdmin = $false
    try { $isAdmin = [TP2.Deep]::IsAdmin() } catch { }
    $lvNote = New-Object System.Windows.Controls.TextBlock
    $lvNote.FontFamily = 'Microsoft YaHei UI'
    $lvNote.FontSize = 10.5
    $lvNote.Foreground = New-Brush $theme.muted
    $lvNote.TextWrapping = 'Wrap'
    $lvNote.Margin = '0,0,0,10'
    $lvNote.Text = if ($isAdmin) {
        '轻＝各进程把工作集交还系统；中＝再丢低优先待机列表；重＝加清已修改页与文件缓存（接下来几秒读盘会变慢）。当前是管理员，三档都能跑。'
    } else {
        '当前是普通账户：只有「轻」能跑，中、重会自动降级成轻并在历史里标出来。'
    }
    [void]$sp.Children.Add($lvNote)
    # 普通账户时给一个能直接点的提权入口，而不是让用户自己去右键"以管理员身份运行"
    if (-not $isAdmin) {
        $lvUp = New-Object System.Windows.Controls.TextBlock
        $lvUp.FontFamily = 'Microsoft YaHei UI'
        $lvUp.FontSize = 10.5
        $lvUp.Foreground = New-Brush $theme.accent
        $lvUp.Cursor = 'Hand'
        $lvUp.Margin = '0,-6,0,10'
        $lvUp.Text = '→ 以管理员身份重启面板，三档全解锁'
        $lvUp.Add_MouseLeftButtonUp({
            if (Restart-AsAdmin) { $cw.Close() } else { $lvUp.Text = '提权被取消了，中、重仍会降级成轻。' }
        }.GetNewClosure())
        [void]$sp.Children.Add($lvUp)
    }

    # ---- 统计一行 ----
    $st = Get-CleanStats
    $statTxt = New-Object System.Windows.Controls.TextBlock
    $statTxt.FontFamily = 'Microsoft YaHei UI'
    $statTxt.FontSize = 10.5
    $statTxt.Foreground = New-Brush $theme.faint
    $statTxt.Margin = '0,0,0,6'
    $statTxt.Text = if ($st.count -gt 0) {
        ('累计 {0} 次 · 释放 {1:0.0} GB · 上次 {2}' -f $st.count, ($st.freedMB / 1024.0), $st.last)
    } else { '还没有清理记录' }
    [void]$sp.Children.Add($statTxt)

    $foot = New-Object System.Windows.Controls.Grid
    $foot.Margin = '0,6,0,0'
    $f0 = New-Object System.Windows.Controls.ColumnDefinition; $f0.Width = '*'
    $f1 = New-Object System.Windows.Controls.ColumnDefinition; $f1.Width = 'Auto'
    [void]$foot.ColumnDefinitions.Add($f0)
    [void]$foot.ColumnDefinitions.Add($f1)

    $links = New-Object System.Windows.Controls.StackPanel
    $links.Orientation = 'Horizontal'
    $links.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($links, 0)
    [void]$foot.Children.Add($links)

    $mkLink = {
        param([string]$Text, [scriptblock]$Act)
        $lk = New-Object System.Windows.Controls.TextBlock
        $lk.Text = $Text
        $lk.FontFamily = 'Microsoft YaHei UI'
        $lk.FontSize = 11
        $lk.Foreground = New-Brush $theme.muted
        $lk.Cursor = 'Hand'
        $lk.Margin = '0,0,14,0'
        $lk.Tag = 'noDrag'
        $lk.Add_MouseLeftButtonUp($Act)
        [void]$links.Children.Add($lk)
        return $lk
    }
    $actTest = {
        # 用当前界面上选中的档位跑一次，不必先保存：选完就能试
        $lvNow = 'light'
        foreach ($k in $lvBoxes.Keys) { if ($lvBoxes[$k].Uid -eq 'sel') { $lvNow = [string]$k } }
        Mark-CleanManual
        if (Invoke-Boost -Level $lvNow) { Set-BoostNote '清理中' }
        $cw.Close()
    }.GetNewClosure()
    [void](& $mkLink '试跑一次' $actTest)
    $actLog = { $cw.Close(); Show-CleanLogWindow }.GetNewClosure()
    [void](& $mkLink '清理历史…' $actLog)

    $btns = New-Object System.Windows.Controls.StackPanel
    $btns.Orientation = 'Horizontal'
    [System.Windows.Controls.Grid]::SetColumn($btns, 1)
    [void]$foot.Children.Add($btns)

    $cancel = New-Object System.Windows.Controls.Border
    $cancel.CornerRadius = '9'
    $cancel.Padding = '16,7'
    $cancel.Cursor = 'Hand'
    $cancel.Tag = 'noDrag'
    $ct = New-Object System.Windows.Controls.TextBlock
    $ct.Text = '取消'
    $ct.FontFamily = 'Microsoft YaHei UI'
    $ct.FontSize = 12
    $ct.Foreground = New-Brush $theme.muted
    $cancel.Child = $ct
    $cancel.Add_MouseLeftButtonUp({ $cw.Close() }.GetNewClosure())
    [void]$btns.Children.Add($cancel)

    $save = New-Object System.Windows.Controls.Border
    $save.CornerRadius = '9'
    $save.Padding = '18,7'
    $save.Margin = '8,0,0,0'
    $save.Background = New-Brush $theme.accent
    $save.Cursor = 'Hand'
    $save.Tag = 'noDrag'
    $stx = New-Object System.Windows.Controls.TextBlock
    $stx.Text = '保存并应用'
    $stx.FontFamily = 'Microsoft YaHei UI'
    $stx.FontSize = 12
    $stx.Foreground = New-Brush '#FFFFFF'
    $save.Child = $stx
    $save.Add_MouseLeftButtonUp({
        try {
            $iv = [int]$tbInt.Text
            $th = [int]$tbThr.Text
            $cd = [int]$tbCool.Text
            if ($iv -lt 0) { $iv = 0 }
            if ($iv -gt 1440) { $iv = 1440 }
            if ($th -lt 0) { $th = 0 }
            if ($th -gt 0) { $th = [Math]::Max(50, [Math]::Min(98, $th)) }
            $cd = [Math]::Max(30, [Math]::Min(3600, $cd))

            $raw = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            # 从控件的 Uid 取当前选择；$script: 在闭包里读不到
            $lvPick = 'light'
            foreach ($k in $lvBoxes.Keys) { if ($lvBoxes[$k].Uid -eq 'sel') { $lvPick = [string]$k } }
            $ac = [ordered]@{
                enabled     = [bool]($pill.Uid -eq 'on')
                intervalMin = [int]$iv
                threshold   = [int]$th
                cooldownSec = [int]$cd
                level       = $lvPick
                logKeep     = [int]$keepNow
            }
            $raw | Add-Member -NotePropertyName autoclean -NotePropertyValue ([pscustomobject]$ac) -Force
            [IO.File]::WriteAllText($cfgPath, ($raw | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
            # 立刻生效，不必重启面板
            Apply-AutoCfg ([bool]$ac.enabled) ([int]$ac.intervalMin) ([int]$ac.threshold) ([int]$ac.cooldownSec) ([string]$ac.level)
            Write-Trace ('autoclean saved: ' + ($ac | ConvertTo-Json -Compress))
        } catch {
            Write-Trace ('autoclean save failed: ' + $_.Exception.Message)
        }
        $cw.Close()
    }.GetNewClosure())
    [void]$btns.Children.Add($save)

    [void]$sp.Children.Add($foot)

    $card.Add_MouseLeftButtonDown({ param($s, $e) try { $cw.DragMove() } catch { } }.GetNewClosure())
    $cw.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $cw.Close(); $e.Handled = $true } }.GetNewClosure())

    if ($env:TP_SHOT) {
        $cw.Add_ContentRendered({
            try {
                $cw.UpdateLayout()
                $pw = [int][math]::Round($cw.ActualWidth * 2)
                $ph = [int][math]::Round($cw.ActualHeight * 2)
                $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($pw, $ph, 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($cw)
                $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [IO.File]::Open($env:TP_SHOT, [IO.FileMode]::Create)
                $enc.Save($fs); $fs.Close()
                Write-Trace ('cleanshot -> ' + $env:TP_SHOT)
            } catch { Write-Trace ('cleanshot error: ' + $_.Exception.Message) }
        }.GetNewClosure())
    }

    [void]$cw.ShowDialog()
}

# 清理历史窗：最新在上。列是时间 / 触发 / 档位 / 释放 / 进程 / 耗时。
function Show-CleanLogWindow {
    $lw = New-Object System.Windows.Window
    $lw.WindowStyle = 'None'
    $lw.AllowsTransparency = $true
    $lw.Background = 'Transparent'
    $lw.Width = 560
    $lw.Height = 430
    $lw.WindowStartupLocation = 'CenterScreen'
    $lw.Topmost = $true
    $lw.ShowInTaskbar = $false

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '16'
    $card.Background = New-Brush $theme.background
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '22,18,22,16'
    $lw.Content = $card

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $items = @(Read-CleanLog | ForEach-Object { $_ })
    $st = Get-CleanStats

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '清理历史'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$sp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,12'
    $sub.TextWrapping = 'Wrap'
    $sub.Text = ('一共 {0} 次，累计释放 {1:0.0} GB。最新的在最上面；「中/重」标了灰说明当时没拿到管理员，降级跑了。' -f $st.count, ($st.freedMB / 1024.0))
    [void]$sp.Children.Add($sub)

    # 表头
    $head = New-Object System.Windows.Controls.Grid
    $head.Margin = '0,0,0,4'
    $hdW = @(164, 60, 46, 82, 56, 56)
    foreach ($w in $hdW) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition; $cd.Width = [System.Windows.GridLength]::new($w)
        [void]$head.ColumnDefinitions.Add($cd)
    }
    $hdTxt = @('时间', '触发', '档位', '释放', '进程', '耗时')
    for ($i = 0; $i -lt $hdTxt.Count; $i++) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $hdTxt[$i]
        $t.FontFamily = 'Microsoft YaHei UI'
        $t.FontSize = 10.5
        $t.Foreground = New-Brush $theme.faint
        [System.Windows.Controls.Grid]::SetColumn($t, $i)
        [void]$head.Children.Add($t)
    }
    [void]$sp.Children.Add($head)

    $sep = New-Object System.Windows.Controls.Border
    $sep.Height = '1'
    $sep.Background = New-Brush $theme.border
    $sep.Margin = '0,0,0,6'
    [void]$sp.Children.Add($sep)

    $sv = New-Object System.Windows.Controls.ScrollViewer
    $sv.Height = 250
    $sv.VerticalScrollBarVisibility = 'Auto'
    $sv.HorizontalScrollBarVisibility = 'Disabled'
    [void]$sp.Children.Add($sv)

    $list = New-Object System.Windows.Controls.StackPanel
    $sv.Content = $list

    if ($items.Count -eq 0) {
        $empty = New-Object System.Windows.Controls.TextBlock
        $empty.Text = '还没有记录。在胶囊右键点「立即加速」，或者到「自动清理」里设个阈值，这里就会有账。'
        $empty.FontFamily = 'Microsoft YaHei UI'
        $empty.FontSize = 11.5
        $empty.Foreground = New-Brush $theme.faint
        $empty.TextWrapping = 'Wrap'
        $empty.Margin = '0,20,0,0'
        [void]$list.Children.Add($empty)
    } else {
        # 从后往前铺：数组是按时间正序存的，最上面要最新的
        for ($i = $items.Count - 1; $i -ge 0; $i--) {
            $it = $items[$i]
            $row = New-Object System.Windows.Controls.Grid
            $row.Margin = '0,0,0,3'
            foreach ($w in $hdW) {
                $cd = New-Object System.Windows.Controls.ColumnDefinition; $cd.Width = [System.Windows.GridLength]::new($w)
                [void]$row.ColumnDefinitions.Add($cd)
            }
            $kName = switch ($it.k) {
                'mem'    { '内存过线' }
                'timer'  { '到点' }
                'manual' { '手动' }
                default  { [string]$it.k }
            }
            $lvName = switch ($it.lv) {
                'light'  { '轻' }
                'medium' { '中' }
                'heavy'  { '重' }
                default  { [string]$it.lv }
            }
            $cells = @(
                [string]$it.t
                $kName
                $lvName
                ('{0} MB' -f $it.freed)
                ('{0} 个' -f $it.hit)
                ('{0} ms' -f $it.ms)
            )
            for ($c = 0; $c -lt $cells.Count; $c++) {
                $t = New-Object System.Windows.Controls.TextBlock
                $t.Text = $cells[$c]
                $t.FontFamily = 'Consolas'
                $t.FontSize = 11
                $t.Foreground = New-Brush $theme.text
                if ($c -eq 0) { $t.Foreground = New-Brush $theme.muted }
                if ($c -eq 3) { $t.Foreground = New-Brush '#2FD4A0' }
                [System.Windows.Controls.Grid]::SetColumn($t, $c)
                [void]$row.Children.Add($t)
            }
            [void]$list.Children.Add($row)
        }
    }

    $foot = New-Object System.Windows.Controls.Grid
    $foot.Margin = '0,10,0,0'
    $g0 = New-Object System.Windows.Controls.ColumnDefinition; $g0.Width = '*'
    $g1 = New-Object System.Windows.Controls.ColumnDefinition; $g1.Width = 'Auto'
    [void]$foot.ColumnDefinitions.Add($g0)
    [void]$foot.ColumnDefinitions.Add($g1)

    $clr = New-Object System.Windows.Controls.TextBlock
    $clr.Text = '清空历史'
    $clr.FontFamily = 'Microsoft YaHei UI'
    $clr.FontSize = 11
    $clr.Foreground = New-Brush $theme.danger
    $clr.Cursor = 'Hand'
    $clr.VerticalAlignment = 'Center'
    $clr.Tag = 'noDrag'
    [System.Windows.Controls.Grid]::SetColumn($clr, 0)
    [void]$foot.Children.Add($clr)

    $close = New-Object System.Windows.Controls.Border
    $close.CornerRadius = '9'
    $close.Padding = '20,7'
    $close.Cursor = 'Hand'
    $close.Background = New-Brush $theme.accent
    $close.Tag = 'noDrag'
    $clt = New-Object System.Windows.Controls.TextBlock
    $clt.Text = '关闭'
    $clt.FontFamily = 'Microsoft YaHei UI'
    $clt.FontSize = 12
    $clt.Foreground = New-Brush '#FFFFFF'
    $close.Child = $clt
    [System.Windows.Controls.Grid]::SetColumn($close, 1)
    [void]$foot.Children.Add($close)
    $close.Add_MouseLeftButtonUp({ $lw.Close() }.GetNewClosure())
    $clr.Add_MouseLeftButtonUp({
        try {
            $script:cleanLog = New-Object System.Collections.ArrayList
            [IO.File]::WriteAllText($script:cleanLogPath, '{"ver":1,"items":[]}', (New-Object Text.UTF8Encoding $false))
        } catch { }
        $lw.Close()
    }.GetNewClosure())

    [void]$sp.Children.Add($foot)

    $card.Add_MouseLeftButtonDown({ param($s, $e) try { $lw.DragMove() } catch { } }.GetNewClosure())
    $lw.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $lw.Close(); $e.Handled = $true } }.GetNewClosure())

    if ($env:TP_SHOT) {
        $lw.Add_ContentRendered({
            try {
                $lw.UpdateLayout()
                $pw = [int][math]::Round($lw.ActualWidth * 2)
                $ph = [int][math]::Round($lw.ActualHeight * 2)
                $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($pw, $ph, 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($lw)
                $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [IO.File]::Open($env:TP_SHOT, [IO.FileMode]::Create)
                $enc.Save($fs); $fs.Close()
                Write-Trace ('cleanlogshot -> ' + $env:TP_SHOT)
            } catch { Write-Trace ('cleanlogshot error: ' + $_.Exception.Message) }
        }.GetNewClosure())
    }

    [void]$lw.ShowDialog()
}

# ---------------------------------------------------------------- 虚拟内存
# 页面文件是"内存不够时的最后一道"。这一块不猜数：每个页面文件的大小、实际分配、
# 当前用量、峰值全读 Win32_PageFileSetting / Win32_PageFileUsage，提交上限读
# Win32_OperatingSystem。改设置要 SeCreatePagefilePrivilege，普通账户拿不到，
# 所以改的时候单次提权跑一个小脚本、结果写文件回传——不用把整个面板重启成管理员。

$script:pageApplyPath = Join-Path $configRoot 'pagefile-apply.ps1'
$script:pageResultPath = Join-Path $configRoot 'pagefile-result.txt'

# 盘符 -> 物理介质。页面文件落在机械盘上，每次硬缺页都多等几十毫秒，
# 这是"内存看着还够、机器就是卡"最容易被漏掉的成因——容量对、位置错。
# Get-PhysicalDisk 给的是物理盘，还得经 Get-Partition 落到盘符这一层。
function Get-DiskMediaMap {
    $m = @{}
    try {
        $pd = @{}
        foreach ($p in @(Get-PhysicalDisk -ErrorAction Stop)) {
            $pd[[int]$p.DeviceId] = $p
        }
        foreach ($pt in @(Get-Partition -ErrorAction Stop)) {
            if (-not $pt.DriveLetter) { continue }
            $k = ([string]$pt.DriveLetter).TrimEnd(':') + ':'
            $d = $pd[[int]$pt.DiskNumber]
            if ($null -eq $d) { continue }
            $mt = [string]$d.MediaType
            if ($mt -eq 'SSD') { $mt = 'SSD' }
            elseif ($mt -eq 'HDD') { $mt = 'HDD' }
            elseif ([string]::IsNullOrWhiteSpace($mt) -or $mt -eq 'Unspecified') { $mt = '未知' }
            $m[$k] = [pscustomobject]@{
                Media = $mt
                Disk  = [int]$pt.DiskNumber
                Model = [string]$d.FriendlyName
                Bus   = [string]$d.BusType
            }
        }
    } catch { }
    return $m
}

# 内存压力：提交量百分比只是"账够不够"，回答不了"会不会卡"。
# 会卡的两个信号是硬缺页（真的要去页面文件把页读回来）和物理可用率；
# 再加上待机/已修改/空闲页，能看出系统是在腾挪还是在真吃紧。
# 另外把近七天的内存耗尽事件和崩溃转储配置一并带出来，这是判断的实证底。
function Get-MemPressure {
    $o = [ordered]@{
        hardFault   = -1.0
        softFault   = -1.0
        pagesOut    = -1.0
        physFreePct = 0.0
        standbyGB   = 0.0
        modifiedGB  = 0.0
        freeZeroGB  = 0.0
        poolPagedGB = 0.0
        poolNonGB   = 0.0
        pfUsePct    = -1.0
        pfPeakPct   = -1.0
        top         = @()
        crash       = $null
        exhaust     = $null
        error       = ''
    }

    # 一次取全：Get-Counter 每次调用有固定的半秒级开销，分十次调会把整页拖到五秒
    try {
        $ctr = @(
            '\Memory\Pages Input/sec'
            '\Memory\Page Faults/sec'
            '\Memory\Pages Output/sec'
            '\Memory\Standby Cache Normal Priority Bytes'
            '\Memory\Modified Page List Bytes'
            '\Memory\Free & Zero Page List Bytes'
            '\Memory\Pool Paged Bytes'
            '\Memory\Pool Nonpaged Bytes'
            '\Paging File(_Total)\% Usage'
            '\Paging File(_Total)\% Usage Peak'
        )
        $smp = (Get-Counter -Counter $ctr -MaxSamples 1 -ErrorAction Stop).CounterSamples
        foreach ($s in $smp) {
            $nm = [string]$s.Path
            $ix = $nm.LastIndexOf('\')
            if ($ix -ge 0) { $nm = $nm.Substring($ix + 1) }
            switch ($nm.Trim().ToLower()) {
                'pages input/sec' { $o.hardFault = [double]$s.CookedValue }
                'page faults/sec' { $o.softFault = [double]$s.CookedValue }
                'pages output/sec' { $o.pagesOut = [double]$s.CookedValue }
                'standby cache normal priority bytes' { $o.standbyGB = [double]$s.CookedValue / 1GB }
                'modified page list bytes' { $o.modifiedGB = [double]$s.CookedValue / 1GB }
                'free & zero page list bytes' { $o.freeZeroGB = [double]$s.CookedValue / 1GB }
                'pool paged bytes' { $o.poolPagedGB = [double]$s.CookedValue / 1GB }
                'pool nonpaged bytes' { $o.poolNonGB = [double]$s.CookedValue / 1GB }
                '% usage' { $o.pfUsePct = [double]$s.CookedValue }
                '% usage peak' { $o.pfPeakPct = [double]$s.CookedValue }
            }
        }
    } catch { $o.error = $_.Exception.Message }

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $tv = [double]$os.TotalVisibleMemorySize
        if ($tv -gt 0) { $o.physFreePct = [double]$os.FreePhysicalMemory / $tv * 100 }
    } catch { }

    try {
        $o.top = @(Get-Process -ErrorAction SilentlyContinue |
            Sort-Object WorkingSet64 -Descending |
            Select-Object -First 5 |
            ForEach-Object {
                [pscustomobject]@{
                    Name = [string]$_.ProcessName
                    WSMB = [double]$_.WorkingSet64 / 1MB
                }
            })
    } catch { }

    # 内核/完整转储要靠系统盘的页面文件落盘；页面文件全在别的盘、又没配
    # DedicatedDumpFile 时，蓝屏后 MEMORY.DMP 是写不出来的（本机 12-17 就踩过）
    try {
        $cc = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl' -ErrorAction Stop
        $o.crash = [pscustomobject]@{
            Enabled    = [int]$cc.CrashDumpEnabled
            DumpFile   = [string]$cc.DumpFile
            Dedicated  = [string]$cc.DedicatedDumpFile
        }
    } catch { }

    try {
        $evs = @(Get-WinEvent -FilterHashtable @{
                LogName      = 'System'
                ProviderName = 'Microsoft-Windows-Resource-Exhaustion-Detector'
                Id           = 2004
                StartTime    = (Get-Date).AddDays(-7)
            } -MaxEvents 50 -ErrorAction SilentlyContinue)
        if ($evs.Count -gt 0) {
            $o.exhaust = [pscustomobject]@{
                Count = $evs.Count
                Last  = $evs[0].TimeCreated
                Text  = [string]$evs[0].Message
            }
        }
    } catch { }

    return [pscustomobject]$o
}

function Get-PageFileInfo {
    # 页面文件的"设置值"以注册表 PagingFiles 为准：WMI 在配置被删后会自己编一条
    # C:\pagefile.sys 0 0 出来，看着像真的，其实不是。实际占用/峰值才读 WMI。
    $o = [ordered]@{
        autoManaged = $false
        entries     = @()
        physTotal   = 0.0
        physFree    = 0.0
        commitUsed  = 0.0
        commitLimit = 0.0
        drives      = @()
        error       = ''
    }
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $o.autoManaged = [bool]$cs.AutomaticManagedPagefile
        $o.physTotal = [double]$cs.TotalPhysicalMemory / 1GB
    } catch { $o.error = $_.Exception.Message }

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $vt = [double]$os.TotalVirtualMemorySize * 1KB
        $vf = [double]$os.FreeVirtualMemory * 1KB
        $o.commitLimit = $vt
        $o.commitUsed = [Math]::Max([double]0, ($vt - $vf))
        if ($o.physTotal -le 0) { $o.physTotal = [double]$os.TotalVisibleMemorySize / 1MB }
        $o.physFree = [double]$os.FreePhysicalMemory / 1MB
    } catch { }

    $useMap = @{}
    try {
        foreach ($u in @(Get-CimInstance Win32_PageFileUsage -ErrorAction Stop)) {
            $useMap[([string]$u.Name).ToLower()] = $u
        }
    } catch { }

    $list = New-Object System.Collections.ArrayList
    $seen = @{}
    try {
        $raw = @(Get-PageFileRegLines)
        foreach ($line in $raw) {
            $parts = ([string]$line).Trim() -split '\s+'
            if ($parts.Count -lt 1 -or [string]::IsNullOrWhiteSpace($parts[0])) { continue }
            $nm = $parts[0]
            # 托管状态下注册表写的是 ?:\pagefile.sys 这种占位，不代表真实落在哪
            if ($nm -like '?:*') { continue }
            $seen[$nm.ToLower()] = $true
            $ini = 0
            $mx = 0
            if ($parts.Count -ge 3) {
                [void][int]::TryParse($parts[1], [ref]$ini)
                [void][int]::TryParse($parts[2], [ref]$mx)
            }
            $u = $useMap[$nm.ToLower()]
            [void]$list.Add([pscustomobject]@{
                Name    = $nm
                Drive   = ([string][IO.Path]::GetPathRoot($nm)).TrimEnd('\')
                InitMB  = $ini
                MaxMB   = $mx
                AllocMB = $(if ($u) { [int]$u.AllocatedBaseSize } else { 0 })
                UsedMB  = $(if ($u) { [int]$u.CurrentUsage } else { 0 })
                PeakMB  = $(if ($u) { [int]$u.PeakUsage } else { 0 })
            })
        }
    } catch { }
    # 注册表没写、进程却真在用的（托管，或配置被改过后残留）：InitMB=-1 表示"系统决定"
    foreach ($k in $useMap.Keys) {
        if ($seen.ContainsKey($k)) { continue }
        $u = $useMap[$k]
        [void]$list.Add([pscustomobject]@{
            Name    = [string]$u.Name
            Drive   = ([string][IO.Path]::GetPathRoot([string]$u.Name)).TrimEnd('\')
            InitMB  = -1
            MaxMB   = -1
            AllocMB = [int]$u.AllocatedBaseSize
            UsedMB  = [int]$u.CurrentUsage
            PeakMB  = [int]$u.PeakUsage
        })
    }
    # 固定按盘符排：托管态下 WMI 的返回顺序是哈希顺序，K 会跑到 J 前面
    $o.entries = @($list | Sort-Object Drive)

    $dl = New-Object System.Collections.ArrayList
    try {
        foreach ($d in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
            [void]$dl.Add([pscustomobject]@{
                Letter  = [string]$d.DeviceID
                FreeGB  = [double]$d.FreeSpace / 1GB
                TotalGB = [double]$d.Size / 1GB
            })
        }
    } catch { }
    $o.drives = $dl
    return [pscustomobject]$o
}

# 注册表里页面文件那几行，原样读出来（不展开环境变量，保持 ?:\pagefile.sys 这类写法）
function Get-PageFileRegLines {
    $path = 'SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
    try {
        $rk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path)
        if ($null -eq $rk) { return @() }
        $v = $rk.GetValue('PagingFiles', @(), [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $rk.Close()
        return @($v | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    } catch { return @() }
}

# 提权侧脚本模板。注意这里一律单引号 here-string：里面的 $ 全是字面量，
# 只把下面几个占位符替换成常量。命令行只传 -File 一个参数，
# 参数不再从命令行走，避免提权调用把命名参数吃掉。
$script:pageApplyTpl = @'
$ErrorActionPreference = 'Stop'
$RES   = '__RES__'
$Mode  = '__MODE__'
$Drive = '__DRIVE__'
$Init  = __INIT__
$Max   = __MAX__
$RegPath = 'SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
function Reply([string]$s) { [IO.File]::WriteAllText($RES, $s, (New-Object Text.UTF8Encoding $false)) }
try {
    $rk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($RegPath, $true)
    if ($null -eq $rk) { throw '打不开注册表键' }
    $cur = @($rk.GetValue('PagingFiles', @(), [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) |
             ForEach-Object { [string]$_ } | Where-Object { $_.Trim() -ne '' })

    # 盘符路径 -> 初始/最大 的映射，保持原顺序
    $map = [ordered]@{}
    foreach ($line in $cur) {
        $p = $line.Trim() -split '\s+'
        $nm = $p[0]
        $iv = 0; $mv = 0
        if ($p.Count -ge 3) { [void][int]::TryParse($p[1], [ref]$iv); [void][int]::TryParse($p[2], [ref]$mv) }
        $map[$nm] = @($iv, $mv)
    }
    # ?:\pagefile.sys 是系统托管时写的占位符，不是真盘；任何手动操作前先摘掉，
    # 否则会跟手动条目一起写回去，变成一条指向不存在盘的垃圾配置。
    foreach ($k in @($map.Keys | Where-Object { $_ -like '?:*' })) { $map.Remove($k) }

    $auto = $null   # $null = 托管开关不动
    $want = $null   # $null = 注册表不动
    if ($Mode -eq 'auto') {
        $auto = $true
        # 交回托管：让 Windows 自己接管，不替它写 ?: 占位
    }
    elseif ($Mode -eq 'none') {
        $auto = $false
        $want = @()
    }
    elseif ($Mode -eq 'del') {
        if ([string]::IsNullOrWhiteSpace($Drive)) { throw '没有指定盘符，拒绝删除（防止把全部页面文件一起删掉）' }
        $auto = $false
        $d = $Drive.TrimEnd('\')
        $hit = @($map.Keys | Where-Object { $_ -like ($d + '\*') })
        if ($hit.Count -eq 0) { throw ('注册表里没有 ' + $d + ' 的页面文件配置') }
        foreach ($k in $hit) { $map.Remove($k) }
        $want = @($map.Keys | ForEach-Object { ($_ + ' ' + $map[$_][0] + ' ' + $map[$_][1]) })
    }
    else {
        if ([string]::IsNullOrWhiteSpace($Drive)) { throw '没有指定盘符' }
        if ($Init -le 0 -or $Max -le 0) { throw '初始/最大值必须是正数（MB）' }
        if ($Max -lt $Init) { throw '最大不能小于初始' }
        $auto = $false
        $d = $Drive.TrimEnd('\')
        $map[($d + '\pagefile.sys')] = @($Init, $Max)
        $want = @($map.Keys | ForEach-Object { ($_ + ' ' + $map[$_][0] + ' ' + $map[$_][1]) })
    }

    # 先写配置，再掰托管开关：顺序反过来的话中途失败会留下"关了托管但没配页面文件"
    if ($null -ne $want) {
        $rk.SetValue('PagingFiles', [string[]]$want, [Microsoft.Win32.RegistryValueKind]::MultiString)
    }
    $rk.Close()
    if ($null -ne $auto) {
        $cs = Get-CimInstance Win32_ComputerSystem
        Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = [bool]$auto } -ErrorAction Stop
    }

    $chk = (Get-ItemProperty -LiteralPath ('HKLM:\' + $RegPath) -Name PagingFiles -ErrorAction SilentlyContinue).PagingFiles
    $txt = (@($chk | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() -ne '' }) -join ' ; ')
    if ($txt -eq '') { $txt = '空，未设页面文件' }
    Reply ('ok|' + $Mode + ' 已写入。当前配置：' + $txt + '。重启后按这个重建。')
}
catch {
    Reply ('err|' + $_.Exception.Message)
}
'@

function Invoke-PageFileChange {
    param([string]$Mode, [string]$Drive = '', [int]$Init = 0, [int]$Max = 0)
    # 空盘符的删除等于"删掉全部"，这条必须挡在前面
    if ($Mode -eq 'del' -and [string]::IsNullOrWhiteSpace($Drive)) {
        return 'err|没指定盘，已拒绝：这条会把所有页面文件一起删掉'
    }
    if ($Mode -eq 'set' -and [string]::IsNullOrWhiteSpace($Drive)) { return 'err|没选盘' }
    try {
        $apply = Join-Path $configRoot 'pagefile-apply.ps1'
        $body = $script:pageApplyTpl
        $body = $body.Replace('__RES__', $script:pageResultPath)
        $body = $body.Replace('__MODE__', $Mode)
        $body = $body.Replace('__DRIVE__', $Drive)
        $body = $body.Replace('__INIT__', [string]$Init)
        $body = $body.Replace('__MAX__', [string]$Max)
        [IO.File]::WriteAllText($apply, $body, (New-Object Text.UTF8Encoding $true))
        if (Test-Path -LiteralPath $script:pageResultPath) {
            Remove-Item -LiteralPath $script:pageResultPath -Force -ErrorAction SilentlyContinue
        }
        Write-Trace ('pagefile: apply mode={0} drive={1} {2}/{3}' -f $Mode, $Drive, $Init, $Max)
        # 只传 -File：提权调用对命名参数不友好，参数一律写进脚本正文
        $args1 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $apply + '"'))
        $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $args1 -WindowStyle Hidden -PassThru -ErrorAction Stop
        Write-Trace ('pagefile: elevated pid=' + $p.Id)
        $t0 = Get-Date
        while (((Get-Date) - $t0).TotalSeconds -lt 60) {
            if (Test-Path -LiteralPath $script:pageResultPath) { break }
            Start-Sleep -Milliseconds 150
        }
        if (Test-Path -LiteralPath $script:pageResultPath) {
            $r = ([IO.File]::ReadAllText($script:pageResultPath, [Text.Encoding]::UTF8)).Trim()
            Write-Trace ('pagefile: result ' + $r)
            return $r
        }
        Write-Trace 'pagefile: no result'
        return 'err|没拿到结果（提权可能被取消或窗口被关掉）'
    } catch {
        $m = $_.Exception.Message
        Write-Trace ('pagefile: failed ' + $m)
        if ($m -match '取消|cancel|1223|1319') { return 'err|取消了提权，什么都没改' }
        return ('err|' + $m)
    }
}

function New-MbBox([int]$val) {
    $tb = New-Object System.Windows.Controls.TextBox
    $tb.Text = [string]$val
    $tb.Width = 78
    $tb.Height = 26
    $tb.FontFamily = 'Consolas'
    $tb.FontSize = 11.5
    $tb.Foreground = New-Brush $theme.text
    $tb.Background = New-Brush $theme.input
    $tb.BorderThickness = '0'
    $tb.Padding = '6,3'
    $tb.TextAlignment = 'Right'
    $tb.VerticalContentAlignment = 'Center'
    $tb.Tag = 'noDrag'
    return $tb
}

function New-FootBtn($text, $bg, $fg, [int]$padH = 13) {
    $b = New-Object System.Windows.Controls.Border
    $b.CornerRadius = '8'
    $b.Padding = ("{0},7" -f $padH)
    $b.Margin = '0,0,8,0'
    $b.Cursor = 'Hand'
    $b.Tag = 'noDrag'
    $b.Background = New-Brush $bg
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $text
    $t.FontFamily = 'Microsoft YaHei UI'
    $t.FontSize = 11.5
    $t.Foreground = New-Brush $fg
    $b.Child = $t
    return $b
}

# 重画摘要 + 调度判断 + 页面文件列表。返回这次读到的快照，外面拿它填盘符按钮和推荐值。
function Fill-PageBody($body, $status) {
    $info = Get-PageFileInfo
    # 压力采样有秒级开销，由外面异步填到 $body.Tag 上；这里只读，不阻塞界面
    $mp = $body.Tag
    $media = Get-DiskMediaMap
    $body.Children.Clear()

    $pct = 0.0
    if ($info.commitLimit -gt 0) { $pct = [Math]::Round($info.commitUsed / $info.commitLimit * 100, 1) }
    $pctCol = if ($pct -ge 90) { '#FF5C5C' } elseif ($pct -ge 75) { '#F0B429' } else { $theme.accent }

    # ---------------- 摘要卡 ----------------
    $sum = New-Object System.Windows.Controls.Border
    $sum.CornerRadius = '10'
    $sum.Background = New-Brush $theme.card
    $sum.BorderBrush = New-Brush $theme.border
    $sum.BorderThickness = '1'
    $sum.Padding = '14,10,14,11'
    $sumSp = New-Object System.Windows.Controls.StackPanel
    $sum.Child = $sumSp
    [void]$body.Children.Add($sum)

    $addRow = {
        param($label, $value, $dim, $valCol)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = '0,0,0,3'
        $c0 = New-Object System.Windows.Controls.ColumnDefinition
        $c0.Width = '62'
        [void]$g.ColumnDefinitions.Add($c0)
        $c1 = New-Object System.Windows.Controls.ColumnDefinition
        [void]$g.ColumnDefinitions.Add($c1)
        $a = New-Object System.Windows.Controls.TextBlock
        $a.Text = $label
        $a.FontFamily = 'Microsoft YaHei UI'
        $a.FontSize = 11
        $a.Foreground = New-Brush $theme.muted
        [void]$g.Children.Add($a)
        $b2 = New-Object System.Windows.Controls.TextBlock
        $b2.Text = $value
        $b2.FontFamily = 'Microsoft YaHei UI'
        $b2.FontSize = 11.5
        $b2.Foreground = New-Brush $(if ($valCol) { $valCol } else { $theme.text })
        [System.Windows.Controls.Grid]::SetColumn($b2, 1)
        [void]$g.Children.Add($b2)
        if ($dim) {
            $d = New-Object System.Windows.Controls.TextBlock
            $d.Text = $dim
            $d.FontFamily = 'Microsoft YaHei UI'
            $d.FontSize = 10.5
            $d.Foreground = New-Brush $theme.faint
            $d.Margin = '10,0,0,0'
            $d.VerticalAlignment = 'Center'
            $sp2 = New-Object System.Windows.Controls.StackPanel
            $sp2.Orientation = 'Horizontal'
            [void]$g.Children.Remove($b2)
            [void]$sp2.Children.Add($b2)
            [void]$sp2.Children.Add($d)
            [System.Windows.Controls.Grid]::SetColumn($sp2, 1)
            [void]$g.Children.Add($sp2)
        }
        [void]$sumSp.Children.Add($g)
    }

    & $addRow '物理内存' ('{0:0.00} GB' -f $info.physTotal) ('可用 {0:0.00} GB' -f $info.physFree) ''
    & $addRow '提交量' ('{0:0.0} / {1:0.0} GB' -f ($info.commitUsed / 1GB), ($info.commitLimit / 1GB)) ('{0:0.0}%' -f $pct) $pctCol

    # 提交量比例条：底槽固定宽，填充按百分比
    $barW = 512
    $barOut = New-Object System.Windows.Controls.Border
    $barOut.Width = $barW
    $barOut.Height = 5
    $barOut.CornerRadius = '2.5'
    $barOut.Background = New-Brush $theme.input
    $barOut.HorizontalAlignment = 'Left'
    $barOut.Margin = '0,2,0,6'
    $barIn = New-Object System.Windows.Controls.Border
    $barIn.Height = 5
    $barIn.CornerRadius = '2.5'
    $barIn.Background = New-Brush $pctCol
    $barIn.HorizontalAlignment = 'Left'
    $barIn.Width = [Math]::Max([double]2, ($barW * [Math]::Min([double]100, $pct) / 100))
    $barOut.Child = $barIn
    [void]$sumSp.Children.Add($barOut)

    $allocTot = 0.0
    foreach ($e in $info.entries) { $allocTot += [double]$e.AllocMB }
    $allocTot = $allocTot / 1024
    $managedTxt = if ($info.autoManaged) { '是（Windows 自己管）' } else { '否' }
    & $addRow '页面文件' ('{0} 个 · 实际 {1:0.0} GB' -f @($info.entries).Count, $allocTot) ('系统托管 ' + $managedTxt) ''

    # ---------------- 内存压力 ----------------
    # 这一块回答的是"会不会卡"，不是"账够不够"。硬缺页是唯一直接反映
    # "物理内存不够、必须回页面文件取"的实时量；等提交量到 90% 才告警，
    # 机器早在 45% 的时候就已经在反复换页了。
    $pf = New-Object System.Windows.Controls.Border
    $pf.CornerRadius = '10'
    $pf.Background = New-Brush $theme.card
    $pf.BorderBrush = New-Brush $theme.border
    $pf.BorderThickness = '1'
    $pf.Padding = '14,9,14,9'
    $pf.Margin = '0,8,0,0'
    $pfSp = New-Object System.Windows.Controls.StackPanel
    $pf.Child = $pfSp
    [void]$body.Children.Add($pf)

    $pfHead = New-Object System.Windows.Controls.TextBlock
    $pfHead.Text = '内存压力'
    $pfHead.FontFamily = 'Microsoft YaHei UI'
    $pfHead.FontSize = 10.5
    $pfHead.Foreground = New-Brush $theme.faint
    $pfHead.Margin = '0,0,0,6'
    [void]$pfSp.Children.Add($pfHead)

    if ($null -eq $mp) {
        $wt = New-Object System.Windows.Controls.TextBlock
        $wt.Text = '采样中…（性能计数器要读一秒左右，读完自动补上）'
        $wt.FontFamily = 'Microsoft YaHei UI'
        $wt.FontSize = 11
        $wt.Foreground = New-Brush $theme.faint
        [void]$pfSp.Children.Add($wt)
    } else {
        $hardCol = $theme.muted
        if ($mp.hardFault -ge 500) { $hardCol = '#FF5C5C' }
        elseif ($mp.hardFault -ge 200) { $hardCol = '#F0B429' }
        $physCol = $theme.muted
        if ($mp.physFreePct -lt 10) { $physCol = '#FF5C5C' }
        elseif ($mp.physFreePct -lt 20) { $physCol = '#F0B429' }
        $pfCol = $theme.muted
        if ($mp.pfUsePct -ge 80) { $pfCol = '#FF5C5C' }
        elseif ($mp.pfUsePct -ge 60) { $pfCol = '#F0B429' }

        $mkPair = {
            param($k1, $v1, $c1, $k2, $v2, $c2)
            $g = New-Object System.Windows.Controls.Grid
            $g.Margin = '0,0,0,3'
            foreach ($w in @('58', '116', '62', '*')) {
                $cd = New-Object System.Windows.Controls.ColumnDefinition
                if ($w -eq '*') { $cd.Width = $w } else { $cd.Width = [string]$w }
                [void]$g.ColumnDefinitions.Add($cd)
            }
            $a = New-Object System.Windows.Controls.TextBlock
            $a.Text = $k1; $a.FontFamily = 'Microsoft YaHei UI'; $a.FontSize = 10.5
            $a.Foreground = New-Brush $theme.muted; $a.VerticalAlignment = 'Center'
            [void]$g.Children.Add($a)
            $b = New-Object System.Windows.Controls.TextBlock
            $b.Text = $v1; $b.FontFamily = 'Consolas'; $b.FontSize = 11.5
            $b.Foreground = New-Brush $c1; $b.VerticalAlignment = 'Center'
            [System.Windows.Controls.Grid]::SetColumn($b, 1); [void]$g.Children.Add($b)
            $c = New-Object System.Windows.Controls.TextBlock
            $c.Text = $k2; $c.FontFamily = 'Microsoft YaHei UI'; $c.FontSize = 10.5
            $c.Foreground = New-Brush $theme.muted; $c.VerticalAlignment = 'Center'
            [System.Windows.Controls.Grid]::SetColumn($c, 2); [void]$g.Children.Add($c)
            $d = New-Object System.Windows.Controls.TextBlock
            $d.Text = $v2; $d.FontFamily = 'Consolas'; $d.FontSize = 11.5
            $d.Foreground = New-Brush $c2; $d.VerticalAlignment = 'Center'
            [System.Windows.Controls.Grid]::SetColumn($d, 3); [void]$g.Children.Add($d)
            [void]$pfSp.Children.Add($g)
        }

        $hf = if ($mp.hardFault -lt 0) { '—' } else { '{0:0} 页/秒' -f $mp.hardFault }
        & $mkPair '硬缺页' $hf $hardCol '物理可用' ('{0:0.0}%' -f $mp.physFreePct) $physCol
        & $mkPair '待机缓存' ('{0:0.00} GB' -f $mp.standbyGB) $theme.muted '已修改页' ('{0:0.00} GB' -f $mp.modifiedGB) $theme.muted
        $pfu = if ($mp.pfUsePct -lt 0) { '—' } else { '{0:0.0}%{1}' -f $mp.pfUsePct, $(if ($mp.pfPeakPct -ge 0) { ' / 峰 {0:0.0}%' -f $mp.pfPeakPct } else { '' }) }
        & $mkPair '页面文件' $pfu $pfCol '空闲页' ('{0:0.00} GB' -f $mp.freeZeroGB) $theme.muted

        # 谁在吃——12-08 那天系统报的就是 python / pip_main / Doubao 这三家
        if (@($mp.top).Count -gt 0) {
            $tl = (@($mp.top) | ForEach-Object { '{0} {1:0}M' -f $_.Name, $_.WSMB }) -join '   '
            $tt = New-Object System.Windows.Controls.TextBlock
            $tt.Text = '占用前五  ' + $tl
            $tt.FontFamily = 'Microsoft YaHei UI'
            $tt.FontSize = 10
            $tt.Foreground = New-Brush $theme.faint
            $tt.TextWrapping = 'Wrap'
            $tt.Margin = '0,3,0,0'
            [void]$pfSp.Children.Add($tt)
        }
    }

    # ---------------- 调度判断 ----------------
    # 分三层挑问题：先看位置/容量/转储这类硬约束（跟百分比无关），
    # 再看实时压力（硬缺页、物理可用），最后才看提交量这笔账。
    $judge = ''
    $judgeCol = $theme.muted
    # 阈值从实际配置取，别在文案里写死 85——用户改了阈值这句话就对不上了
    $thr = [double]$script:autoThreshold
    if ($thr -le 0) { $thr = 85 }

    $lowDisk = @()
    $onHdd = @()
    foreach ($e in $info.entries) {
        $dv = $info.drives | Where-Object { $_.Letter -eq $e.Drive } | Select-Object -First 1
        if ($dv -and ($dv.FreeGB * 1024) -lt 300) { $lowDisk += ('{0} 只剩 {1:0} MB' -f $e.Drive, ($dv.FreeGB * 1024)) }
        $md = $media[$e.Drive]
        if ($md -and $md.Media -eq 'HDD') { $onHdd += $e.Drive }
    }

    $bad = @()
    $warn = @()
    if ($onHdd.Count -gt 0) {
        $bad += ('{0} 的页面文件在机械盘上，每次换页多等几十毫秒——容量不缺，位置错了' -f ($onHdd -join '、'))
    }
    if ($mp) {
        if ($mp.hardFault -ge 500) { $bad += ('硬缺页 {0:0} 页/秒，进程在不停把页从页面文件读回来' -f $mp.hardFault) }
        elseif ($mp.hardFault -ge 200) { $warn += ('硬缺页 {0:0} 页/秒偏高，物理内存正被反复挤压' -f $mp.hardFault) }
        if ($mp.physFreePct -lt 10) { $bad += ('物理可用只剩 {0:0.0}%' -f $mp.physFreePct) }
        elseif ($mp.physFreePct -lt 20) { $warn += ('物理可用 {0:0.0}%，偏紧' -f $mp.physFreePct) }
    }
    if ($lowDisk.Count -gt 0) { $bad += ('{0}，页面文件顶到盘满，写盘会失败' -f ($lowDisk -join '，')) }
    if (@($info.entries).Count -eq 0) { $bad += '一个页面文件都没有，物理内存吃满时程序直接申请失败' }
    if ($pct -ge 90) { $bad += ('提交量 {0:0.0}%，再涨就是内存不足' -f $pct) }

    # 崩溃转储：内核/完整/自动转储都要靠系统盘的页面文件落盘。
    # 页面文件全在别的盘、又没配 DedicatedDumpFile，蓝屏后转储就写不出来。
    if ($mp -and $mp.crash -and ($mp.crash.Enabled -in 1, 2, 7)) {
        $sysPf = @($info.entries | Where-Object { $_.Drive -eq 'C:' })
        if (@($sysPf).Count -eq 0 -and [string]::IsNullOrWhiteSpace([string]$mp.crash.Dedicated)) {
            $dn = if ($mp.crash.Enabled -eq 1) { '完整转储' } elseif ($mp.crash.Enabled -eq 2) { '内核转储' } else { '自动转储' }
            $warn += ('崩溃转储设成了{0}，但 C: 上没有页面文件、也没配 DedicatedDumpFile，蓝屏后转储写不出来（12-17 那次就没留下 MEMORY.DMP）' -f $dn)
        }
    }

    if ($bad.Count -gt 0) {
        $judge = ($bad -join '；') + '。'
        $judgeCol = '#FF5C5C'
    } elseif ($warn.Count -gt 0) {
        $judge = ($warn -join '；') + '。'
        $judgeCol = '#F0B429'
    } elseif ($info.autoManaged) {
        $judge = ('系统托管着页面文件，放哪、多大由 Windows 定。眼下 {0} 个共 {1:0.0} GB，提交量 {2:0.0}%，硬缺页 {3}，没有真实压力。想钉死到指定盘：下面选盘、填大小、点应用。' -f @($info.entries).Count, $allocTot, $pct, $(if ($mp -and $mp.hardFault -ge 0) { '{0:0} 页/秒' -f $mp.hardFault } else { '—' }))
    } else {
        $judge = ('提交量 {0:0.0}%，硬缺页 {1}，物理可用 {2}。账还宽，位置和介质都正常。' -f $pct, $(if ($mp -and $mp.hardFault -ge 0) { '{0:0} 页/秒' -f $mp.hardFault } else { '—' }), $(if ($mp) { '{0:0.0}%' -f $mp.physFreePct } else { '—' }))
    }

    # 近七天真报过内存不足，就把这条实证直接摆在判断句后面，比任何推算都硬
    if ($mp -and $mp.exhaust) {
        $hrs = [Math]::Round(((Get-Date) - $mp.exhaust.Last).TotalHours, 1)
        $judge = $judge + (' 近七天系统报过 {0} 次内存不足，最近一次在 {1} 小时前。' -f $mp.exhaust.Count, $hrs)
    }
    $jt = New-Object System.Windows.Controls.TextBlock
    $jt.Text = $judge
    $jt.FontFamily = 'Microsoft YaHei UI'
    $jt.FontSize = 10.5
    $jt.Foreground = New-Brush $judgeCol
    $jt.TextWrapping = 'Wrap'
    $jt.Margin = '0,8,0,8'
    [void]$body.Children.Add($jt)

    # ---------------- 页面文件列表 ----------------
    $cols = @(44, 58, 128, 88, 158)
    $mkRow = {
        param($isHead)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = if ($isHead) { '0,0,0,4' } else { '0,0,0,3' }
        foreach ($w in $cols) {
            $cd = New-Object System.Windows.Controls.ColumnDefinition
            $cd.Width = [string]$w
            [void]$g.ColumnDefinitions.Add($cd)
        }
        $cdx = New-Object System.Windows.Controls.ColumnDefinition
        [void]$g.ColumnDefinitions.Add($cdx)
        return $g
    }
    $put = {
        param($g, $txt, $col, $font, $size, $color, $align)
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = [string]$txt
        $t.FontFamily = $font
        $t.FontSize = $size
        $t.Foreground = New-Brush $color
        $t.VerticalAlignment = 'Center'
        if ($align) { $t.HorizontalAlignment = $align }
        [System.Windows.Controls.Grid]::SetColumn($t, $col)
        [void]$g.Children.Add($t)
        return $t
    }

    $hg = & $mkRow $true
    [void](& $put $hg '盘' 0 'Microsoft YaHei UI' 10 $theme.faint '')
    [void](& $put $hg '介质' 1 'Microsoft YaHei UI' 10 $theme.faint '')
    [void](& $put $hg '设置 初始-最大' 2 'Microsoft YaHei UI' 10 $theme.faint '')
    [void](& $put $hg '实际分配' 3 'Microsoft YaHei UI' 10 $theme.faint '')
    [void](& $put $hg '已用 · 峰值' 4 'Microsoft YaHei UI' 10 $theme.faint '')
    [void]$body.Children.Add($hg)

    if (@($info.entries).Count -eq 0) {
        $nt = New-Object System.Windows.Controls.TextBlock
        $nt.Text = '（空）'
        $nt.FontFamily = 'Microsoft YaHei UI'
        $nt.FontSize = 11
        $nt.Foreground = New-Brush $theme.faint
        $nt.Margin = '0,2,0,4'
        [void]$body.Children.Add($nt)
    }

    foreach ($e in $info.entries) {
        $row = & $mkRow $false
        [void](& $put $row ($e.Drive.TrimEnd(':')) 0 'Consolas' 11.5 $theme.text '')
        $md = $media[$e.Drive]
        $mediaTxt = if ($md) { $md.Media } else { '—' }
        $mediaCol = if ($md -and $md.Media -eq 'HDD') { '#FF5C5C' } elseif ($md -and $md.Media -eq 'SSD') { $theme.muted } else { $theme.faint }
        $mtb = & $put $row $mediaTxt 1 'Consolas' 10 $mediaCol ''
        if ($md) { $mtb.ToolTip = ('{0} · 物理磁盘 {1} · {2}' -f $md.Model, $md.Disk, $md.Bus) }
        $setTxt = if ($e.InitMB -lt 0) { '系统决定' } elseif ($e.InitMB -eq 0 -and $e.MaxMB -eq 0) { '未设定' } else { ('{0} - {1}' -f $e.InitMB, $e.MaxMB) }
        [void](& $put $row $setTxt 2 'Consolas' 10.5 $theme.muted '')
        [void](& $put $row ('{0:0.0} GB' -f ($e.AllocMB / 1024)) 3 'Consolas' 10.5 $theme.muted '')
        [void](& $put $row ('{0:0.0} · {1:0.0} GB' -f ($e.UsedMB / 1024), ($e.PeakMB / 1024)) 4 'Consolas' 10.5 $theme.faint '')

        $nm = $e.Name
        $x = New-Object System.Windows.Controls.TextBlock
        $x.Text = '×'
        $x.FontFamily = 'Consolas'
        $x.FontSize = 14
        $x.Foreground = New-Brush $theme.faint
        $x.Cursor = 'Hand'
        $x.Tag = 'noDrag'
        $x.HorizontalAlignment = 'Right'
        $x.VerticalAlignment = 'Center'
        $x.ToolTip = ('删掉 ' + $nm)
        [System.Windows.Controls.Grid]::SetColumn($x, 4)
        [void]$row.Children.Add($x)
        $x.Add_MouseLeftButtonUp({
            if ([string]::IsNullOrWhiteSpace($nm)) { return }
            $status.Text = ('正在提权，删 ' + $nm + ' …')
            $status.Foreground = New-Brush $theme.faint
            $r = Invoke-PageFileChange 'del' $nm
            $status.Text = Get-PageMsg $r
            $status.Foreground = New-Brush $(if ($r -like 'ok|*') { $theme.muted } else { '#FF6B6B' })
            Fill-PageBody $body $status | Out-Null
        }.GetNewClosure())
        [void]$body.Children.Add($row)
    }

    return $info
}

function Get-PageMsg([string]$r) {
    if ($r -like 'ok|*') { return $r.Substring(3) }
    if ($r -like 'err|*') { return $r.Substring(4) }
    return $r
}
function Show-PageFileWindow {
    $pw = New-Object System.Windows.Window
    $pw.WindowStyle = 'None'
    $pw.AllowsTransparency = $true
    $pw.Background = 'Transparent'
    $pw.Width = 620
    $pw.Height = 706
    $pw.WindowStartupLocation = 'CenterScreen'
    $pw.Topmost = $true
    $pw.ShowInTaskbar = $false
    # 挂到主窗上：面板展开、或被阈值告警顶出来时，这一页也不会被压到下面
    try { if ($script:win) { $pw.Owner = $script:win } } catch { }

    $pgCard = New-Object System.Windows.Controls.Border
    $pgCard.CornerRadius = '16'
    $pgCard.Background = New-Brush $theme.background
    $pgCard.BorderBrush = New-Brush $theme.border
    $pgCard.BorderThickness = '1'
    $pgCard.Padding = '24,18,24,16'
    $pw.Content = $pgCard

    $pgSp = New-Object System.Windows.Controls.StackPanel
    $pgCard.Child = $pgSp

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '虚拟内存'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$pgSp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = '物理内存吃紧时页面文件顶上去。下面是系统报的数；改设置要提权一次，改完重启才重建。'
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,10'
    $sub.TextWrapping = 'Wrap'
    [void]$pgSp.Children.Add($sub)

    # 摘要 + 列表放在一个可重建的容器里，刷新时整体重画
    $pgBody = New-Object System.Windows.Controls.StackPanel
    # 盘多的时候列表会变长，套一层滚动的，别把底下的按钮挤出窗口
    $pgScroll = New-Object System.Windows.Controls.ScrollViewer
    $pgScroll.MaxHeight = 392
    $pgScroll.VerticalScrollBarVisibility = 'Auto'
    $pgScroll.HorizontalScrollBarVisibility = 'Disabled'
    $pgScroll.Content = $pgBody
    [void]$pgSp.Children.Add($pgScroll)



    # 状态行先建出来：列表里的 × 删除按钮要能把结果写在上面
    $pgStatus = New-Object System.Windows.Controls.TextBlock
    $pgStatus.FontFamily = 'Microsoft YaHei UI'
    $pgStatus.FontSize = 10.5
    $pgStatus.Foreground = New-Brush $theme.faint
    $pgStatus.TextWrapping = 'Wrap'
    $pgStatus.Margin = '0,10,0,0'
    $pgStatus.Text = '点「应用」会弹一次 UAC，确认后立刻写进系统；页面文件要重启才重建。'

    $info0 = Fill-PageBody $pgBody $pgStatus

    # 压力采样要读性能计数器，约一秒。放窗口渲染完成后再取，先让这一页出来，
    # 取完自动重画一次——比窗口白屏一秒强。
    $pgPressDone = $false
    $pw.Add_ContentRendered({
        if ($pgPressDone) { return }
        $pgPressDone = $true
        try {
            $pgBody.Tag = Get-MemPressure
            Fill-PageBody $pgBody $pgStatus | Out-Null
        } catch { Write-Trace ('pressure error: ' + $_.Exception.Message) }
    }.GetNewClosure())

    $media0 = Get-DiskMediaMap

    # ---- 编辑区 ----
    $editCard = New-Object System.Windows.Controls.Border
    $editCard.CornerRadius = '10'
    $editCard.Background = New-Brush $theme.card
    $editCard.BorderBrush = New-Brush $theme.border
    $editCard.BorderThickness = '1'
    $editCard.Padding = '14,10,14,11'
    $editCard.Margin = '0,10,0,0'
    $editSp = New-Object System.Windows.Controls.StackPanel
    $editCard.Child = $editSp
    [void]$pgSp.Children.Add($editCard)

    $editTitle = New-Object System.Windows.Controls.TextBlock
    $editTitle.Text = '改到哪个盘'
    $editTitle.FontFamily = 'Microsoft YaHei UI'
    $editTitle.FontSize = 11.5
    $editTitle.Foreground = New-Brush $theme.muted
    [void]$editSp.Children.Add($editTitle)

    $driveRow = New-Object System.Windows.Controls.StackPanel
    $driveRow.Orientation = 'Horizontal'
    $driveRow.Margin = '0,7,0,0'
    [void]$editSp.Children.Add($driveRow)

    # 选中项放 hashtable：闭包对引用类型是共享的，写进去外面看得见
    $state = @{ drive = ''; freeGB = 0.0 }

    $driveBtns = @{}
    foreach ($d in $info0.drives) {
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '7'
        $b.Padding = '9,5'
        $b.Margin = '0,0,6,0'
        $b.Cursor = 'Hand'
        $b.Tag = 'noDrag'
        $b.Background = New-Brush $theme.input
        $bt = New-Object System.Windows.Controls.TextBlock
        $bt.FontFamily = 'Consolas'
        $bt.FontSize = 10.5
        $bt.Foreground = New-Brush $theme.muted
        $md0 = $media0[$d.Letter]
        $mTag = if ($md0) { $md0.Media } else { '' }
        $bt.Text = if ($mTag -ne '') {
            '{0} {1:0.0}G {2}' -f $d.Letter.TrimEnd(':'), $d.FreeGB, $mTag
        } else {
            '{0} {1:0.0}G' -f $d.Letter.TrimEnd(':'), $d.FreeGB
        }
        $b.Child = $bt
        $tip = '{0} 总 {1:0.0} GB，剩 {2:0.00} GB' -f $d.Letter, $d.TotalGB, $d.FreeGB
        if ($md0) {
            $tip = $tip + ('；{0}（{1}）' -f $md0.Model, $md0.Media)
            if ($md0.Media -eq 'HDD') { $tip = $tip + '——机械盘，换页延迟是固态的几十倍，不建议放页面文件' }
        }
        $b.ToolTip = $tip
        if ($mTag -eq 'HDD') { $bt.Foreground = New-Brush '#F0B429' }
        $driveBtns[$d.Letter] = $b
        $dl = $d.Letter
        $paintDrive = {
            foreach ($k in $driveBtns.Keys) {
                if ($k -eq $state.drive) {
                    $driveBtns[$k].Background = New-Brush $theme.accent
                    $driveBtns[$k].Child.Foreground = New-Brush '#FFFFFF'
                } else {
                    $driveBtns[$k].Background = New-Brush $theme.input
                    $driveBtns[$k].Child.Foreground = New-Brush $theme.muted
                }
            }
        }.GetNewClosure()
        $dfree = [double]$d.FreeGB
        $b.Add_MouseLeftButtonUp({
            $state.drive = $dl
            $state.freeGB = $dfree
            & $paintDrive
        }.GetNewClosure())
        [void]$driveRow.Children.Add($b)
    }

    $inRow = New-Object System.Windows.Controls.StackPanel
    $inRow.Orientation = 'Horizontal'
    $inRow.Margin = '0,9,0,0'
    [void]$editSp.Children.Add($inRow)



    $lbI = New-Object System.Windows.Controls.TextBlock
    $lbI.Text = '初始'
    $lbI.FontFamily = 'Microsoft YaHei UI'
    $lbI.FontSize = 11
    $lbI.Foreground = New-Brush $theme.muted
    $lbI.VerticalAlignment = 'Center'
    $lbI.Margin = '0,0,6,0'
    [void]$inRow.Children.Add($lbI)

    # 推荐值按这台机器页面文件的历史峰值给，不按"1.5 倍物理内存"那条老经验：
    # 7 GB 内存 + 多盘的机器上，老经验把盘塞满也治不了换页延迟。
    $peakMb = 0.0
    foreach ($pe in $info0.entries) { $peakMb += [double]$pe.PeakMB }
    if ($peakMb -lt 1) { $peakMb = ($info0.commitUsed / 1MB) * 0.45 }
    $physMb = [int]($info0.physTotal * 1024)
    $recMb = [int]([Math]::Max([double]2048, [Math]::Round($peakMb * 1.2, 0)))
    $tbInit = New-MbBox $recMb
    [void]$inRow.Children.Add($tbInit)

    $lbM = New-Object System.Windows.Controls.TextBlock
    $lbM.Text = '最大'
    $lbM.FontFamily = 'Microsoft YaHei UI'
    $lbM.FontSize = 11
    $lbM.Foreground = New-Brush $theme.muted
    $lbM.VerticalAlignment = 'Center'
    $lbM.Margin = '10,0,6,0'
    [void]$inRow.Children.Add($lbM)

    $tbMax = New-MbBox $recMb
    [void]$inRow.Children.Add($tbMax)

    $lbU = New-Object System.Windows.Controls.TextBlock
    $lbU.Text = 'MB'
    $lbU.FontFamily = 'Microsoft YaHei UI'
    $lbU.FontSize = 10.5
    $lbU.Foreground = New-Brush $theme.faint
    $lbU.VerticalAlignment = 'Center'
    $lbU.Margin = '6,0,0,0'
    [void]$inRow.Children.Add($lbU)

    $btnRec = New-Object System.Windows.Controls.Border
    $btnRec.CornerRadius = '7'
    $btnRec.Padding = '8,5'
    $btnRec.Margin = '12,0,0,0'
    $btnRec.Cursor = 'Hand'
    $btnRec.Tag = 'noDrag'
    $btnRec.Background = New-Brush $theme.input
    $rt = New-Object System.Windows.Controls.TextBlock
    $rt.Text = '按内存推荐'
    $rt.FontFamily = 'Microsoft YaHei UI'
    $rt.FontSize = 10.5
    $rt.Foreground = New-Brush $theme.accent
    $btnRec.Child = $rt
    $btnRec.Add_MouseLeftButtonUp({
        $tbInit.Text = [string]$recMb
        $tbMax.Text = [string]$recMb
    }.GetNewClosure())
    [void]$inRow.Children.Add($btnRec)

    $hint = New-Object System.Windows.Controls.TextBlock
    $hint.FontFamily = 'Microsoft YaHei UI'
    $hint.FontSize = 10
    $hint.Foreground = New-Brush $theme.faint
    $hint.TextWrapping = 'Wrap'
    $hint.Margin = '0,7,0,0'
    # 推荐值一回事，放不放得下是另一回事：本机固态只剩 C 5.0G / J 1.6G，
    # 推荐 7.3G 根本没处放。这句必须说出来，否则用户照着填会直接失败。
    $ssdCap = 0
    $ssdBest = ''
    foreach ($d in $info0.drives) {
        $md = $media0[$d.Letter]
        if ($md -and $md.Media -eq 'SSD') {
            $cap = [int]([Math]::Max([double]0, ($d.FreeGB - 1.0)) * 1024)
            if ($cap -gt $ssdCap) { $ssdCap = $cap; $ssdBest = $d.Letter }
        }
    }
    $hintText = ('这台机器 {0} GB 内存，页面文件历史峰值 {1:0.0} GB，所以推荐 {2} MB、初始=最大。固定大小运行时不再扩缩，文件也就不会碎。老的「1.5 倍内存」在多盘机器上只会把盘塞满，治不了换页延迟。' -f ('{0:0.0}' -f $info0.physTotal), ($peakMb / 1024), $recMb)
    if ($ssdCap -gt 0 -and $ssdCap -lt $recMb) {
        $hintText = $hintText + (' 但固态盘眼下最多只放得下 {0} MB（{1} 盘，留 1 GB 余量），装不下推荐值——先腾空间，或就按 {0} 设，峰值余量会薄一些。' -f $ssdCap, $ssdBest.TrimEnd(':'))
    } elseif ($ssdBest -eq '') {
        $hintText = $hintText + ' 这台机器没识别到固态盘，页面文件放哪都会慢一截。'
    }
    $hint.Text = $hintText
    [void]$editSp.Children.Add($hint)

    # ---- 底部：状态 + 三个动作 ----
    [void]$pgSp.Children.Add($pgStatus)

    $btnBar = New-Object System.Windows.Controls.StackPanel
    $btnBar.Orientation = 'Horizontal'
    $btnBar.HorizontalAlignment = 'Right'
    $btnBar.Margin = '0,10,0,0'
    [void]$pgSp.Children.Add($btnBar)



    $bClose = New-FootBtn '关闭' $theme.input $theme.muted
    $bClose.Add_MouseLeftButtonUp({ $pw.Close() }.GetNewClosure())
    [void]$btnBar.Children.Add($bClose)

    $bAuto = New-FootBtn '交回系统托管' $theme.input $theme.text
    $bAuto.Add_MouseLeftButtonUp({
        $pgStatus.Text = '正在提权…'
        $r = Invoke-PageFileChange 'auto'
        $pgStatus.Text = Get-PageMsg $r
        $pgStatus.Foreground = New-Brush $(if ($r -like 'ok|*') { $theme.muted } else { '#FF6B6B' })
        Fill-PageBody $pgBody $pgStatus | Out-Null
    }.GetNewClosure())
    [void]$btnBar.Children.Add($bAuto)

    $bApply = New-FootBtn '应用' $theme.accent '#FFFFFF' 18
    $bApply.Add_MouseLeftButtonUp({
        if ([string]::IsNullOrWhiteSpace($state.drive)) {
            $pgStatus.Text = '先选一个盘。'
            $pgStatus.Foreground = New-Brush '#F0B429'
            return
        }
        $iv = 0; $mx = 0
        if (-not [int]::TryParse($tbInit.Text, [ref]$iv) -or -not [int]::TryParse($tbMax.Text, [ref]$mx)) {
            $pgStatus.Text = '初始和最大都要填整数（MB）。'
            $pgStatus.Foreground = New-Brush '#F0B429'
            return
        }
        if ($iv -lt 16) { $pgStatus.Text = '初始别小于 16 MB，系统会拒。'; $pgStatus.Foreground = New-Brush '#F0B429'; return }
        if ($mx -lt $iv) { $pgStatus.Text = '最大不能小于初始。'; $pgStatus.Foreground = New-Brush '#F0B429'; return }
        if ($mx -gt 131072) { $pgStatus.Text = '最大超过 128 GB，Windows 不认。'; $pgStatus.Foreground = New-Brush '#F0B429'; return }
        # 盘上真放不下就别写注册表——写完重启时会建不出来，比不写更糟
        if ($state.freeGB -gt 0) {
            $capMb = [int](($state.freeGB - 1.0) * 1024)
            if ($mx -gt $capMb) {
                $pgStatus.Text = ('{0} 只剩 {1:0.0} GB，最大只能设 {2} MB（留 1 GB 余量）。' -f $state.drive, $state.freeGB, $capMb)
                $pgStatus.Foreground = New-Brush '#F0B429'
                return
            }
        }
        $pgStatus.Text = '正在提权…'
        $pgStatus.Foreground = New-Brush $theme.faint
        $r = Invoke-PageFileChange 'set' $state.drive $iv $mx
        $pgStatus.Text = Get-PageMsg $r
        $pgStatus.Foreground = New-Brush $(if ($r -like 'ok|*') { $theme.muted } else { '#FF6B6B' })
        Fill-PageBody $pgBody $pgStatus | Out-Null
    }.GetNewClosure())
    [void]$btnBar.Children.Add($bApply)

    # 危险入口：留一个，但不放在按钮行里
    $bNone = New-Object System.Windows.Controls.TextBlock
    $bNone.Text = '不要页面文件（物理内存一满就直接失败，确认机器扛得住再用）'
    $bNone.FontFamily = 'Microsoft YaHei UI'
    $bNone.FontSize = 10
    $bNone.Foreground = New-Brush $theme.faint
    $bNone.TextWrapping = 'Wrap'
    $bNone.Cursor = 'Hand'
    $bNone.Margin = '0,5,0,0'
    $bNone.Add_MouseLeftButtonUp({
        $pgStatus.Text = '正在提权…'
        $r = Invoke-PageFileChange 'none'
        $pgStatus.Text = Get-PageMsg $r
        $pgStatus.Foreground = New-Brush $(if ($r -like 'ok|*') { $theme.muted } else { '#FF6B6B' })
        Fill-PageBody $pgBody $pgStatus | Out-Null
    }.GetNewClosure())
    [void]$pgSp.Children.Insert(4, $bNone)

    # 调试口：设 TP_SHOWPAGE=1 启动时直接弹这一页出图
    if ($env:TP_SHOWPAGE) {
        $pw.Dispatcher.BeginInvoke([Action]{
            try {
                Start-Sleep -Milliseconds 400
                $shot = $env:TP_SHOT
                if ($shot) {
                    # 出图用：窗口底色换成不透明，否则透明区会把底层画面一起抓进来
                    $pw.Background = New-Brush '#0E0F11'
                    $pgCard.Background = New-Brush '#0E0F11'
                    $pw.UpdateLayout()
                    $w = [int]$pw.ActualWidth
                    $h2 = [int]$pw.ActualHeight
                    $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(
                        ($w * 2), ($h2 * 2), 192, 192,
                        [System.Windows.Media.PixelFormats]::Pbgra32)
                    $bmp.Render($pw)
                    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
                    $fs = [IO.File]::Create($shot)
                    $enc.Save($fs); $fs.Close()
                    Write-Trace ('pageshot -> ' + $shot)
                }
                # 顺手把这一页的文字树写进日志：出图通道不可用时（远程会话、别人机器）
                # 靠它核对内容是否齐全，比看像素可靠
                try {
                    $lines = New-Object System.Collections.ArrayList
                    $walk = {
                        param($el, $ind)
                        if ($el -is [System.Windows.Controls.TextBlock]) { [void]$lines.Add($ind + $el.Text) }
                        elseif ($el -is [System.Windows.Controls.TextBox]) { [void]$lines.Add($ind + '[' + $el.Text + ']') }
                        # Border 装的是 Child（单个），不是 Children；只走 Children 会漏掉整张摘要卡
                        if ($el -is [System.Windows.Controls.Border] -and $el.Child) { & $walk $el.Child $ind }
                        # ScrollViewer / ContentControl 的内容挂在 .Content 上，不走这条整块滚动区都会漏
                        if ($el -is [System.Windows.Controls.ContentControl] -and $el.Content -is [System.Windows.UIElement]) { & $walk $el.Content $ind }
                        if ($el.Children) { foreach ($ch in $el.Children) { & $walk $ch ($ind + '  ') } }
                    }
                    & $walk $pgSp ''
                    Write-Trace ("pagedump`r`n" + ($lines -join "`r`n"))
                } catch { Write-Trace ('pagedump error: ' + $_.Exception.Message) }
            } catch { Write-Trace ('pageshot error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }

    [void]$pw.ShowDialog()
}

# ---------------------------------------------------------------- 流量历史
# 这是 TrafficMonitor 里 history_traffic.dat 那一块。它按天攒、按周看，
# 还能在线性/对数之间切——对数是为了让"某一天特别大"不把其余的天压成一条线。
# 这里一样给两种比例，默认对数：校园网常有某天集中下大片的情况。
function Show-TrafficWindow {
    $tw = New-Object System.Windows.Window
    $tw.WindowStyle = 'None'
    $tw.AllowsTransparency = $true
    $tw.Background = 'Transparent'
    $tw.Width = 560
    $tw.Height = 470
    $tw.WindowStartupLocation = 'CenterScreen'
    $tw.Topmost = $true
    $tw.ShowInTaskbar = $false

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = '16'
    $card.Background = New-Brush $theme.background
    $card.BorderBrush = New-Brush $theme.border
    $card.BorderThickness = '1'
    $card.Padding = '24,20,24,18'
    $tw.Content = $card

    $sp = New-Object System.Windows.Controls.StackPanel
    $card.Child = $sp

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = '流量历史'
    $title.FontFamily = 'Microsoft YaHei UI'
    $title.FontSize = 17
    $title.FontWeight = 'SemiBold'
    $title.Foreground = New-Brush $theme.text
    [void]$sp.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = '按天记账，存在 traffic.json。只统计面板开着、并且「实时网速」开着的那段时间——没采到的流量不估算。'
    $sub.FontFamily = 'Microsoft YaHei UI'
    $sub.FontSize = 11
    $sub.Foreground = New-Brush $theme.muted
    $sub.Margin = '0,6,0,14'
    $sub.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($sub)

    if ($null -eq $script:traffic) { $script:traffic = Read-Traffic }

    # ---- 三个合计 ----
    $sumCard = New-Object System.Windows.Controls.Border
    $sumCard.CornerRadius = '10'
    $sumCard.Background = New-Brush $theme.card
    $sumCard.BorderBrush = New-Brush $theme.border
    $sumCard.BorderThickness = '1'
    $sumCard.Padding = '14,10,14,11'
    $sumCard.Margin = '0,0,0,12'
    $sumSp = New-Object System.Windows.Controls.StackPanel
    $sumCard.Child = $sumSp
    [void]$sp.Children.Add($sumCard)

    $mkSum = {
        param([string]$Name)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = '0,2,0,2'
        $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = '90'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '*'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = 'Auto'
        [void]$g.ColumnDefinitions.Add($c0)
        [void]$g.ColumnDefinitions.Add($c1)
        [void]$g.ColumnDefinitions.Add($c2)
        $n = New-Object System.Windows.Controls.TextBlock
        $n.Text = $Name
        $n.FontFamily = 'Microsoft YaHei UI'
        $n.FontSize = 11.5
        $n.Foreground = New-Brush $theme.muted
        [System.Windows.Controls.Grid]::SetColumn($n, 0)
        [void]$g.Children.Add($n)
        $v = New-Object System.Windows.Controls.TextBlock
        $v.FontFamily = 'Consolas'
        $v.FontSize = 13
        $v.Foreground = New-Brush $theme.text
        $v.HorizontalAlignment = 'Right'
        [System.Windows.Controls.Grid]::SetColumn($v, 2)
        [void]$g.Children.Add($v)
        [void]$sumSp.Children.Add($g)
        return $v
    }

    $vToday = & $mkSum '今日'
    $vWeek  = & $mkSum '本周'
    $vAll   = & $mkSum '总计'

    # ---- 14 天柱状图 ----
    $chartCard = New-Object System.Windows.Controls.Border
    $chartCard.CornerRadius = '10'
    $chartCard.Background = New-Brush $theme.card
    $chartCard.BorderBrush = New-Brush $theme.border
    $chartCard.BorderThickness = '1'
    $chartCard.Padding = '12,10,12,8'
    $chartCard.Margin = '0,0,0,12'
    $chartBody = New-Object System.Windows.Controls.StackPanel
    $chartCard.Child = $chartBody
    [void]$sp.Children.Add($chartCard)

    $chartHead = New-Object System.Windows.Controls.Grid
    $h0 = New-Object System.Windows.Controls.ColumnDefinition; $h0.Width = 'Auto'
    $h1 = New-Object System.Windows.Controls.ColumnDefinition; $h1.Width = '*'
    $h2 = New-Object System.Windows.Controls.ColumnDefinition; $h2.Width = 'Auto'
    [void]$chartHead.ColumnDefinitions.Add($h0)
    [void]$chartHead.ColumnDefinitions.Add($h1)
    [void]$chartHead.ColumnDefinitions.Add($h2)

    $legend = New-Object System.Windows.Controls.TextBlock
    $legend.Text = '最近 14 天'
    $legend.FontFamily = 'Microsoft YaHei UI'
    $legend.FontSize = 11
    $legend.Foreground = New-Brush $theme.muted
    [System.Windows.Controls.Grid]::SetColumn($legend, 0)
    [void]$chartHead.Children.Add($legend)

    $scaleBox = New-Object System.Windows.Controls.StackPanel
    $scaleBox.Orientation = 'Horizontal'
    $scaleBox.HorizontalAlignment = 'Right'
    [System.Windows.Controls.Grid]::SetColumn($scaleBox, 2)
    [void]$chartHead.Children.Add($scaleBox)

    $mkScale = {
        param([string]$Text, [bool]$On)
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '7'
        $b.Padding = '9,3'
        $b.Margin = '6,0,0,0'
        $b.Cursor = 'Hand'
        $b.Tag = 'noDrag'
        $b.Background = New-Brush ($(if ($On) { $theme.accent } else { '#00FFFFFF' }))
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $Text
        $t.FontFamily = 'Microsoft YaHei UI'
        $t.FontSize = 10.5
        $t.Foreground = New-Brush ($(if ($On) { '#FFFFFF' } else { $theme.faint }))
        $b.Child = $t
        return $b
    }

    $btnLog = & $mkScale '对数' ([bool]$env:TP_TLOG)
    $btnLin = & $mkScale '线性' (-not [bool]$env:TP_TLOG)
    [void]$scaleBox.Children.Add($btnLog)
    [void]$scaleBox.Children.Add($btnLin)
    [void]$chartBody.Children.Add($chartHead)

    # 画布：14 列，每列两根柱 + 一个日期
    $chart = New-Object System.Windows.Controls.Grid
    $chart.Height = 150
    $chart.Margin = '0,8,0,0'
    $cols = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 14; $i++) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = '*'
        [void]$chart.ColumnDefinitions.Add($cd)
        [void]$cols.Add($cd)
    }
    [void]$chartBody.Children.Add($chart)

    $emptyHint = New-Object System.Windows.Controls.TextBlock
    $emptyHint.FontFamily = 'Microsoft YaHei UI'
    $emptyHint.FontSize = 11
    $emptyHint.Foreground = New-Brush $theme.faint
    $emptyHint.Margin = '0,6,0,0'
    $emptyHint.Text = ''
    [void]$chartBody.Children.Add($emptyHint)

    # 画一版。$log = $true 用对数压缩量级差
    $render = {
        param([bool]$log)
        $chart.Children.Clear()
        $days = @()
        for ($i = 13; $i -ge 0; $i--) {
            $d = (Get-Date).Date.AddDays(-$i)
            $k = $d.ToString('yyyy-MM-dd')
            $din = [int64]0; $dout = [int64]0
            if ($script:traffic.days.Contains($k)) {
                $din = [int64]$script:traffic.days[$k].i
                $dout = [int64]$script:traffic.days[$k].o
            }
            $days += [pscustomobject]@{ Date = $d; In = $din; Out = $dout }
        }

        $maxIn = 0; $maxOut = 0
        foreach ($d in $days) {
            if ($d.In -gt $maxIn) { $maxIn = $d.In }
            if ($d.Out -gt $maxOut) { $maxOut = $d.Out }
        }
        $max = [Math]::Max($maxIn, $maxOut)
        $H = 122.0

        if ($max -le 0) {
            $emptyHint.Text = '还没有数据。开一会儿「实时网速」就会开始记账。'
            return
        } else {
            $emptyHint.Text = ('峰值 {0}（下行）  ·  纵轴{1}' -f (Format-Vol $maxIn), $(if ($log) { '按对数压缩，看趋势' } else { '按真实比例' }))
        }

        # 对数纵轴要以"当天最小的那个有量的值"为底，不能以 1 字节为底：
        # 以 1 为底时 0.1GB 和 42GB 会被压成 67% 和 100%，柱子全都贴顶，
        # 切换按钮就等于白给。以最小值为底、最大值为顶，量级差才看得出来。
        $logMin = 0; $logMax = 0
        if ($log) {
            $minPos = [int64]::MaxValue
            foreach ($d in $days) {
                if ($d.In -ge 1MB -and $d.In -lt $minPos) { $minPos = $d.In }
                if ($d.Out -ge 1MB -and $d.Out -lt $minPos) { $minPos = $d.Out }
            }
            if ($minPos -eq [int64]::MaxValue) { $minPos = 1MB }
            $logMin = [Math]::Log10([double]$minPos)
            $logMax = [Math]::Log10([Math]::Max([double]$max, [double]$minPos * 1.0001))
        }

        $idx = 0
        foreach ($d in $days) {
            $cell = New-Object System.Windows.Controls.Grid
            $cell.Margin = '3,0,3,0'
            [System.Windows.Controls.Grid]::SetColumn($cell, $idx)
            [void]$chart.Children.Add($cell)

            $rowBar = New-Object System.Windows.Controls.RowDefinition
            $rowBar.Height = '*'
            $rowLbl = New-Object System.Windows.Controls.RowDefinition
            $rowLbl.Height = '26'
            [void]$cell.RowDefinitions.Add($rowBar)
            [void]$cell.RowDefinitions.Add($rowLbl)

            $barGrid = New-Object System.Windows.Controls.Grid
            $barGrid.VerticalAlignment = 'Bottom'
            [System.Windows.Controls.Grid]::SetRow($barGrid, 0)
            [void]$cell.Children.Add($barGrid)
            $bc0 = New-Object System.Windows.Controls.ColumnDefinition; $bc0.Width = '*'
            $bc1 = New-Object System.Windows.Controls.ColumnDefinition; $bc1.Width = '*'
            [void]$barGrid.ColumnDefinitions.Add($bc0)
            [void]$barGrid.ColumnDefinitions.Add($bc1)

            $hi = if ($log) {
                if ($d.In -lt 1) { 0 } else {
                    $r = ([Math]::Log10([double]$d.In) - $logMin) / [Math]::Max(0.0001, ($logMax - $logMin))
                    $H * [Math]::Max(0.0, [Math]::Min(1.0, $r))
                }
            } else { $H * ($d.In / $max) }
            $ho = if ($log) {
                if ($d.Out -lt 1) { 0 } else {
                    $r = ([Math]::Log10([double]$d.Out) - $logMin) / [Math]::Max(0.0001, ($logMax - $logMin))
                    $H * [Math]::Max(0.0, [Math]::Min(1.0, $r))
                }
            } else { $H * ($d.Out / $max) }
            if ($d.In -gt 0 -and $hi -lt 2) { $hi = 2 }
            if ($d.Out -gt 0 -and $ho -lt 2) { $ho = 2 }

            $bIn = New-Object System.Windows.Controls.Border
            $bIn.Width = 7
            $bIn.Height = [Math]::Max(0.0, $hi)
            $bIn.CornerRadius = '2,2,0,0'
            $bIn.HorizontalAlignment = 'Right'
            $bIn.VerticalAlignment = 'Bottom'
            $bIn.Margin = '0,0,1,0'
            $bIn.Background = New-Brush '#2FD4A0'
            $bIn.ToolTip = ('{0}  下行 {1}  ·  上行 {2}' -f $d.Date.ToString('MM-dd'), (Format-Vol $d.In), (Format-Vol $d.Out))
            [System.Windows.Controls.Grid]::SetColumn($bIn, 0)
            [void]$barGrid.Children.Add($bIn)

            $bOut = New-Object System.Windows.Controls.Border
            $bOut.Width = 7
            $bOut.Height = [Math]::Max(0.0, $ho)
            $bOut.CornerRadius = '2,2,0,0'
            $bOut.HorizontalAlignment = 'Left'
            $bOut.VerticalAlignment = 'Bottom'
            $bOut.Margin = '1,0,0,0'
            $bOut.Background = New-Brush '#4C8DFF'
            [System.Windows.Controls.Grid]::SetColumn($bOut, 1)
            [void]$barGrid.Children.Add($bOut)

            $lbl = New-Object System.Windows.Controls.TextBlock
            $lbl.Text = $d.Date.ToString('dd')
            $lbl.FontFamily = 'Consolas'
            $lbl.FontSize = 9.5
            $lbl.HorizontalAlignment = 'Center'
            $lbl.VerticalAlignment = 'Bottom'
            # 今天单独标出来，不然 14 个数字分不清哪个是当前
            $lbl.Foreground = New-Brush $(if ($d.Date -eq (Get-Date).Date) { $theme.accent } else { $theme.faint })
            [System.Windows.Controls.Grid]::SetRow($lbl, 1)
            [void]$cell.Children.Add($lbl)

            $idx++
        }
    }

    $setScale = {
        param([bool]$log)
        $btnLog.Background = New-Brush $(if ($log) { $theme.accent } else { '#00FFFFFF' })
        $btnLog.Child.Foreground = New-Brush $(if ($log) { '#FFFFFF' } else { $theme.faint })
        $btnLin.Background = New-Brush $(if ($log) { '#00FFFFFF' } else { $theme.accent })
        $btnLin.Child.Foreground = New-Brush $(if ($log) { $theme.faint } else { '#FFFFFF' })
        & $render $log
    }

    $script:trafficLog = [bool]$env:TP_TLOG
    $btnLog.Add_MouseLeftButtonUp(({ & $setScale $true }).GetNewClosure())
    $btnLin.Add_MouseLeftButtonUp(({ & $setScale $false }).GetNewClosure())

    # ---- 合计 ---- 
    $fillSums = {
        $ti = Get-TrafficFrom (Get-Date).Date
        $wi = Get-TrafficFrom (Get-WeekStart)
        $vToday.Text = ('↓ {0}   ↑ {1}' -f (Format-Vol ([double]$ti[0])), (Format-Vol ([double]$ti[1])))
        $vWeek.Text  = ('↓ {0}   ↑ {1}' -f (Format-Vol ([double]$wi[0])), (Format-Vol ([double]$wi[1])))
        $vAll.Text   = ('↓ {0}   ↑ {1}' -f (Format-Vol ([double]$script:traffic.totalIn)), (Format-Vol ([double]$script:traffic.totalOut)))
    }
    & $fillSums
    & $setScale $script:trafficLog

    $foot = New-Object System.Windows.Controls.TextBlock
    $foot.FontFamily = 'Microsoft YaHei UI'
    $foot.FontSize = 10.5
    $foot.Foreground = New-Brush $theme.faint
    $foot.TextWrapping = 'Wrap'
    $foot.Margin = '0,2,0,0'
    $foot.Text = ('账本共 {0} 天，最多留 120 天。绿柱下行、蓝柱上行。' -f $script:traffic.days.Count)
    [void]$sp.Children.Add($foot)

    $card.Add_MouseLeftButtonDown({
        param($s, $e)
        $node = $e.OriginalSource
        while ($node -and $node -ne $card) {
            if ("$($node.Tag)" -eq 'noDrag') { return }
            $node = [System.Windows.Media.VisualTreeHelper]::GetParent($node)
        }
        try { $tw.DragMove() } catch { }
    })
    $tw.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $tw.Close(); $e.Handled = $true } })

    $tw.Add_ContentRendered({
        try { $tw.Activate() | Out-Null; $tw.Focus() | Out-Null } catch { }
        Write-Trace ('trafficwin shown {0}x{1}' -f $tw.ActualWidth, $tw.ActualHeight)
        if ($env:TP_SHOT) {
            try {
                $tw.UpdateLayout()
                $pw = [int][math]::Round($tw.ActualWidth * 2)
                $ph = [int][math]::Round($tw.ActualHeight * 2)
                $rtb = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($pw, $ph, 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($tw)
                $enc = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [System.IO.File]::Open($env:TP_SHOT, [System.IO.FileMode]::Create)
                $enc.Save($fs)
                $fs.Close()
                Write-Trace ('trafficshot -> {0}' -f $env:TP_SHOT)
            } catch { Write-Trace ('trafficshot failed: ' + $_.Exception.Message) }
            $tw.Close()
        }
    })

    [void]$tw.ShowDialog()
}

# ---------------------------------------------------------------- 系统切换
# 不是多系统启动，也不是在别的分区再装一套。是同一条 Windows 换外壳：
# 壁纸、强调色、明暗、任务栏形态、图标尺度、外壳主题，一起换。
# 程序、文件、账户全程不搬 —— 所以不存在"另一套系统里文件打不开"这种事。
#
# 路子取自 winRust：它把任务栏、开始菜单、资源管理器、搜索、任务管理器用 Rust
# 重写了一遍，自带 Win98 / Win7 两套复古皮肤，装完能在几套主题之间点着切。
# 它的关键不是"快"，是"先存原值再改，随时能整个退回去"——这才是敢动系统外观的前提。

$script:shellSnapPath = Join-Path $configRoot 'shell-snapshot.json'
$script:shellWallDir  = Join-Path $configRoot 'wallpapers'
$script:shellWin      = $null

if (-not ('TP3.Shell' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace TP3 {
    public static class Shell {
        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
        public static extern int SystemParametersInfo(int uAction, int uParam, string lpvParam, int fuWinIni);
    }
}
'@
}

# 颜色一律按十六进制字符串存。Win10 的 ARGB 值都超过 int32 上限
# （比如 C40078D4 = 3288365271），写成十进制常量在 PowerShell 里会直接溢出。
function ConvertTo-U32([string]$hex) {
    return [uint32]::Parse($hex.TrimStart('#'), [System.Globalization.NumberStyles]::HexNumber)
}
# 注册表 DWORD 读出来是 int32，颜色值基本都超过 int32 上限，
# 直接 [uint32] 强转会抛"值太大"，而 Go 到 catch 里就是静默失败。
# 负数补 2^32 转回无符号，这才是那个十六进制值的真身。
function ConvertTo-U32Safe($v) {
    if ($null -eq $v) { return [uint32]0 }
    $x = [int64]$v
    if ($x -lt 0) { $x += 4294967296 }
    return [uint32]($x -band 0xFFFFFFFFL)
}
# 写回去时要逆向：> 2^31 的值折成负数 int32，SetValue 才会认。
function ConvertTo-I32Wrap($v) {
    $u = ConvertTo-U32Safe $v
    if ($u -gt 2147483647) { return [int]($u - 4294967296) }
    return [int]$u
}
function Get-ShellValue([string]$sub, [string]$name) {
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub, $false)
    if ($null -eq $k) { return $null }
    $v = $k.GetValue($name)
    $k.Close()
    return $v
}
function Set-ShellValue([string]$sub, [string]$name, $val, $kind) {
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub, $true)
    if ($null -eq $k) { return $false }
    $ok = $false
    try {
        if ($kind -eq [Microsoft.Win32.RegistryValueKind]::DWord) {
            $k.SetValue($name, (ConvertTo-I32Wrap $val), $kind)
        } else {
            $k.SetValue($name, $val, $kind)
        }
        $ok = $true
    } catch { $ok = $false }
    $k.Close()
    return $ok
}

# 五套配方。每套只描述"外观层"的参数，不碰任何系统文件、不碰引导。
# Topbar 字段是 winRust 的皮肤名（它认 Normal / Windows 7 / Windows 98 等），没装就跳过。
$script:shellProfiles = @(
    [pscustomobject]@{
        Id = 'win11'; Name = 'Windows 11'; Tag = '居中 · 圆角 · 冷蓝'
        Accent = 'FF0078D4'; Color = 'C40078D4'; Light = $false
        SmallIcons = $true; Topbar = 'Normal'; Wall = 'win11.png'; Chip = '#0078D4'
        Gains = '居中任务栏、新式开始菜单、冷蓝强调色、深色基调'
        Lacks = '圆角窗口与 Mica 材质要 DWM 合成，Win10 内核给不了；形态靠 winRust 任务栏补'
    }
    [pscustomobject]@{
        Id = 'win10'; Name = 'Windows 10'; Tag = '原生 · 底部 · 深色'
        Accent = 'FF4C8DFF'; Color = 'C44C8DFF'; Light = $false
        SmallIcons = $false; Topbar = ''; Wall = 'win10.png'; Chip = '#4C8DFF'
        Gains = '回到这台机器出厂的样子：左对齐任务栏、平直窗口'
        Lacks = '无。这就是原生状态'
    }
    [pscustomobject]@{
        Id = 'win81'; Name = 'Windows 8.1'; Tag = 'Metro · 纯色 · 冷钢蓝'
        Accent = 'FF2B5797'; Color = 'C42B5797'; Light = $false
        SmallIcons = $false; Topbar = ''; Wall = 'win81.png'; Chip = '#2B5797'
        Gains = '深钢蓝、纯色背景、方角、扁平化，去掉一切圆润'
        Lacks = '开始屏幕本身是 8.1 的 shell，Win10 换不掉；这里给的是配色与质感'
    }
    [pscustomobject]@{
        Id = 'win7'; Name = 'Windows 7'; Tag = 'Aero · 玻璃 · 浅色'
        Accent = 'FF3C9BE0'; Color = 'C43C9BE0'; Light = $true
        SmallIcons = $false; Topbar = 'Windows 7'; Wall = 'win7.png'; Chip = '#3C9BE0'
        Gains = 'Aero 蓝、浅色基调、玻璃感任务栏与开始菜单'
        Lacks = '真玻璃要 DWM 逐像素合成，Win10 已移除；winRust 的 Win7 皮肤给的是形态与配色'
    }
    [pscustomobject]@{
        Id = 'winxp'; Name = 'Windows XP'; Tag = 'Luna 蓝 · 方角 · 绿底'
        Accent = 'FF245EDB'; Color = 'C4245EDB'; Light = $true
        SmallIcons = $false; Topbar = ''; Wall = 'winxp.png'; Chip = '#245EDB'
        Gains = 'Luna 蓝、浅色、方角、草地绿底，整体压回 2001 年'
        Lacks = '橙色渐变开始按钮要重画图标资源，这一版没做'
    }
)

# 读现状。整份存进快照，就是"还原"的全部依据 —— 不靠记忆、不靠猜默认值。
function Get-ShellState {
    $st = [ordered]@{}
    $a = Get-ShellValue 'Software\Microsoft\Windows\DWM' 'AccentColor'
    $c = Get-ShellValue 'Software\Microsoft\Windows\DWM' 'ColorizationColor'
    $p = Get-ShellValue 'Software\Microsoft\Windows\DWM' 'ColorPrevalence'
    $st.AccentColor          = if ($null -ne $a) { '{0:X8}' -f (ConvertTo-U32Safe $a) } else { '' }
    $st.ColorizationColor    = if ($null -ne $c) { '{0:X8}' -f (ConvertTo-U32Safe $c) } else { '' }
    $st.ColorPrevalence      = if ($null -ne $p) { [int]$p } else { 0 }
    $st.AppsUseLightTheme    = [int](Get-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme')
    $st.SystemUsesLightTheme = [int](Get-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'SystemUsesLightTheme')
    $st.TaskbarSmallIcons    = [int](Get-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarSmallIcons')
    $st.Wallpaper            = [string](Get-ShellValue 'Control Panel\Desktop' 'Wallpaper')
    $st.Topbar               = ''
    $sp = Join-Path $env:ProgramData 'WinRust\style.txt'
    if (Test-Path -LiteralPath $sp) {
        try { $st.Topbar = (Get-Content -LiteralPath $sp -Raw).Trim() } catch { }
    }
    return $st
}

function Save-ShellSnapshot {
    try {
        $st = Get-ShellState
        # 只记路径不够：Windows 聚焦的壁纸是缓存在 IrisService 目录里的，
        # 系统换图会把旧文件删掉，快照里那条路径过几天就指向空气。
        # 所以当场把图本身复制一份，还原才有东西可用。
        $srcWp = [string]$st.Wallpaper
        if ($srcWp -and (Test-Path -LiteralPath $srcWp)) {
            try {
                # 备份放用户目录，不放 exe 旁边 —— 项目目录删了不该连带壁纸一起没
                $bakDir = Join-Path $env:LOCALAPPDATA 'ToolsPanel'
                if (-not (Test-Path -LiteralPath $bakDir)) {
                    New-Item -ItemType Directory -Path $bakDir | Out-Null
                }
                $bak = Join-Path $bakDir 'wallpaper-original.png'
                Copy-Item -LiteralPath $srcWp -Destination $bak -Force
                $st.WallpaperBackup = $bak
            } catch {
                Write-Trace ('shell: wallpaper backup failed ' + $_.Exception.Message)
            }
        }
        $st.SavedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        [IO.File]::WriteAllText($script:shellSnapPath, ($st | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
        Write-Trace 'shell: snapshot saved'
    } catch {
        Write-Trace ('shell: snapshot failed ' + $_.Exception.Message)
    }
}

# 改 explorer 不会带走面板自己（面板是独立 WPF 进程），但桌面会闪一下，
# 这是让任务栏重新读注册表最省事的办法，比挨个发 WM_SETTINGCHANGE 可靠。
function Refresh-Explorer {
    try {
        $p = Get-Process explorer -ErrorAction SilentlyContinue
        if ($p) { $p | Stop-Process -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 900
        if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) {
            Start-Process explorer.exe -ErrorAction SilentlyContinue
        }
    } catch {
        Write-Trace ('shell: explorer refresh failed ' + $_.Exception.Message)
    }
}

function Invoke-ShellProfile([string]$id) {
    $p = $script:shellProfiles | Where-Object { $_.Id -eq $id }
    if ($null -eq $p) { return @() }

    # 只在第一次切的时候存，之后来回切都以"最初那一次"为还原点，
    # 不会出现切到 Win7 再存一次、结果把 Win7 当成原生状态。
    if (-not (Test-Path -LiteralPath $script:shellSnapPath)) { Save-ShellSnapshot }

    $log = New-Object System.Collections.Generic.List[string]
    $D = [Microsoft.Win32.RegistryValueKind]::DWord

    if (Set-ShellValue 'Software\Microsoft\Windows\DWM' 'ColorizationColor' (ConvertTo-U32 $p.Color) $D) { [void]$log.Add('color') }
    if (Set-ShellValue 'Software\Microsoft\Windows\DWM' 'AccentColor'       (ConvertTo-U32 $p.Accent) $D) { [void]$log.Add('accent') }
    if (Set-ShellValue 'Software\Microsoft\Windows\DWM' 'ColorPrevalence'   ([uint32]1) $D) { [void]$log.Add('prev') }

    $lit = [uint32]([int][bool]$p.Light)
    [void](Set-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme'    $lit $D)
    [void](Set-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'SystemUsesLightTheme' $lit $D)

    $si = [uint32]([int][bool]$p.SmallIcons)
    [void](Set-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarSmallIcons' $si $D)

    $wp = Join-Path $script:shellWallDir $p.Wall
    if (Test-Path -LiteralPath $wp) {
        [void][TP3.Shell]::SystemParametersInfo(20, 0, $wp, 3)
        [void]$log.Add('wall')
    }

    if ($p.Topbar) {
        $sp = Join-Path $env:ProgramData 'WinRust\style.txt'
        if (Test-Path -LiteralPath $sp) {
            try {
                [IO.File]::WriteAllText($sp, $p.Topbar, (New-Object Text.UTF8Encoding $false))
                [void]$log.Add('topbar')
            } catch { [void]$log.Add('topbar-denied') }
        } else { [void]$log.Add('topbar-absent') }
    }

    Refresh-Explorer
    Write-Trace ('shell -> ' + $id + ' [' + ($log -join ',') + ']')
    return @($log)
}

function Restore-ShellSnapshot {
    if (-not (Test-Path -LiteralPath $script:shellSnapPath)) { return $false }
    $st = Get-Content -LiteralPath $script:shellSnapPath -Raw | ConvertFrom-Json
    $D = [Microsoft.Win32.RegistryValueKind]::DWord

    if ($st.ColorizationColor) { [void](Set-ShellValue 'Software\Microsoft\Windows\DWM' 'ColorizationColor' (ConvertTo-U32 $st.ColorizationColor) $D) }
    if ($st.AccentColor)       { [void](Set-ShellValue 'Software\Microsoft\Windows\DWM' 'AccentColor'       (ConvertTo-U32 $st.AccentColor) $D) }
    [void](Set-ShellValue 'Software\Microsoft\Windows\DWM' 'ColorPrevalence' ([uint32][int]$st.ColorPrevalence) $D)
    [void](Set-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme'    ([uint32][int]$st.AppsUseLightTheme) $D)
    [void](Set-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'SystemUsesLightTheme' ([uint32][int]$st.SystemUsesLightTheme) $D)
    [void](Set-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarSmallIcons' ([uint32][int]$st.TaskbarSmallIcons) $D)

    # 壁纸按"备份副本 → 原路径 → 系统默认"三级退，总有一张能落回去。
    # 原来是 Windows 聚焦图的那种情况，原文件早被系统轮换清掉了，只能走备份。
    $wp = ''
    if ($st.WallpaperBackup -and (Test-Path -LiteralPath ([string]$st.WallpaperBackup))) {
        $wp = [string]$st.WallpaperBackup
    } elseif ($st.Wallpaper -and (Test-Path -LiteralPath ([string]$st.Wallpaper))) {
        $wp = [string]$st.Wallpaper
    } else {
        $fallback = Join-Path $env:WINDIR 'Web\Wallpaper\Windows\img0.jpg'
        if (Test-Path -LiteralPath $fallback) { $wp = $fallback }
    }
    if ($wp) {
        [void][TP3.Shell]::SystemParametersInfo(20, 0, $wp, 3)
        Write-Trace ('shell: wallpaper restored -> ' + $wp)
    } else {
        Write-Trace 'shell: no wallpaper source available, left as is'
    }

    if ($st.Topbar) {
        $sp = Join-Path $env:ProgramData 'WinRust\style.txt'
        if (Test-Path -LiteralPath $sp) {
            try { [IO.File]::WriteAllText($sp, [string]$st.Topbar, (New-Object Text.UTF8Encoding $false)) } catch { }
        }
    }

    Refresh-Explorer
    Write-Trace 'shell: restored from snapshot'
    return $true
}

# 判断当前看起来像哪一套：壁纸文件名能对上就算命中，对不上就报"自定义"
function Get-CurrentShellId {
    $wp = [string](Get-ShellValue 'Control Panel\Desktop' 'Wallpaper')
    if ($wp) {
        $leaf = Split-Path $wp -Leaf
        foreach ($p in $script:shellProfiles) {
            if ($leaf -eq $p.Wall) { return $p.Id }
        }
    }
    return ''
}

function Show-SystemWindow {
    if ($null -ne $script:shellWin -and $script:shellWin.IsVisible) {
        $script:shellWin.Activate()
        return
    }

    $w = New-Object System.Windows.Window
    $w.Title = '系统'
    $w.Width = 812
    $w.Height = 704
    $w.WindowStyle = [System.Windows.WindowStyle]::None
    $w.AllowsTransparency = $true
    $w.Background = [System.Windows.Media.Brushes]::Transparent
    $w.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
    $w.ShowInTaskbar = $false
    $w.ResizeMode = [System.Windows.ResizeMode]::NoResize
    $w.FontFamily = 'Microsoft YaHei UI'
    $script:shellWin = $w

    $root = New-Object System.Windows.Controls.Border
    $root.CornerRadius = 16
    $root.Background = New-Brush $theme.background
    $root.BorderBrush = New-Brush $theme.border
    $root.BorderThickness = 1
    $w.Content = $root
    $root.Add_MouseLeftButtonDown({
        param($s, $e)
        if ($e.ButtonState -eq [System.Windows.Input.MouseButtonState]::Pressed) {
            try { $script:shellWin.DragMove() } catch { }
        }
    })

    $col = New-Object System.Windows.Controls.StackPanel
    $col.Margin = '28,24,28,20'
    $root.Child = $col

    # ---- 标题行
    $head = New-Object System.Windows.Controls.Grid
    $col.Children.Add($head) | Out-Null

    $hl = New-Object System.Windows.Controls.StackPanel
    $head.Children.Add($hl) | Out-Null

    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = '系统'
    $t1.FontSize = 20
    $t1.FontWeight = [System.Windows.FontWeights]::SemiBold
    $t1.Foreground = New-Brush $theme.text
    $hl.Children.Add($t1) | Out-Null

    $t2 = New-Object System.Windows.Controls.TextBlock
    $t2.Text = '同一条 Windows，换一层外壳。程序、文件、账户都不搬。'
    $t2.FontSize = 12
    $t2.Margin = '0,6,0,0'
    $t2.Foreground = New-Brush $theme.muted
    $hl.Children.Add($t2) | Out-Null

    $x = New-Object System.Windows.Controls.TextBlock
    $x.Text = '✕'
    $x.FontSize = 14
    $x.Padding = '8,2,2,8'
    $x.Cursor = [System.Windows.Input.Cursors]::Hand
    $x.Foreground = New-Brush $theme.muted
    $x.HorizontalAlignment = 'Right'
    $x.VerticalAlignment = 'Top'
    $x.Add_MouseLeftButtonUp({ $script:shellWin.Close() })
    $head.Children.Add($x) | Out-Null

    # ---- 当前状态条
    $bar = New-Object System.Windows.Controls.Border
    $bar.CornerRadius = 8
    $bar.Background = New-Brush $theme.card
    $bar.BorderBrush = New-Brush $theme.cardBorder
    $bar.BorderThickness = 1
    $bar.Padding = '14,10,14,10'
    $bar.Margin = '0,18,0,16'
    $col.Children.Add($bar) | Out-Null

    $barTxt = New-Object System.Windows.Controls.TextBlock
    $barTxt.FontSize = 12
    $barTxt.Foreground = New-Brush $theme.muted
    $bar.Child = $barTxt

    $syncBar = {
        $cur = Get-CurrentShellId
        $label = '自定义'
        if ($cur) { $label = ($script:shellProfiles | Where-Object { $_.Id -eq $cur }).Name }
        $dark = [int](Get-ShellValue 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'SystemUsesLightTheme')
        $mode = if ($dark -eq 1) { '浅色' } else { '深色' }
        $hasWr = Test-Path -LiteralPath (Join-Path $env:ProgramData 'WinRust\style.txt')
        $wr = if ($hasWr) { 'winRust 外壳已就位' } else { 'winRust 未安装（复古皮肤不可用）' }
        $snap = if (Test-Path -LiteralPath $script:shellSnapPath) { '可退回切换前' } else { '尚未建立还原点' }
        $barTxt.Text = ('当前：{0} · {1} · {2}　|　{3}' -f $label, $mode, $snap, $wr)
    }
    & $syncBar

    # ---- 卡片网格
    $grid = New-Object System.Windows.Controls.WrapPanel
    $grid.Orientation = 'Horizontal'
    $col.Children.Add($grid) | Out-Null

    foreach ($p in $script:shellProfiles) {
        $b = New-Object System.Windows.Controls.Border
        $b.Width = 348
        $b.Height = 156
        $b.Margin = '0,0,12,12'
        $b.CornerRadius = 12
        $b.Background = New-Brush $theme.card
        $b.BorderBrush = New-Brush $theme.cardBorder
        $b.BorderThickness = 1
        $grid.Children.Add($b) | Out-Null

        $g = New-Object System.Windows.Controls.StackPanel
        $g.Margin = '15,13,13,11'
        $b.Child = $g

        $top = New-Object System.Windows.Controls.StackPanel
        $top.Orientation = 'Horizontal'
        $g.Children.Add($top) | Out-Null

        $chip = New-Object System.Windows.Controls.Border
        $chip.Width = 10
        $chip.Height = 10
        $chip.CornerRadius = 5
        $chip.Background = New-Brush $p.Chip
        $chip.VerticalAlignment = 'Center'
        $chip.Margin = '0,0,8,0'
        $top.Children.Add($chip) | Out-Null

        $nm = New-Object System.Windows.Controls.TextBlock
        $nm.Text = $p.Name
        $nm.FontSize = 14.5
        $nm.FontWeight = [System.Windows.FontWeights]::SemiBold
        $nm.Foreground = New-Brush $theme.text
        $nm.VerticalAlignment = 'Center'
        $top.Children.Add($nm) | Out-Null

        $tg = New-Object System.Windows.Controls.TextBlock
        $tg.Text = $p.Tag
        $tg.FontSize = 11
        $tg.Margin = '8,1,0,0'
        $tg.VerticalAlignment = 'Center'
        $tg.Foreground = New-Brush $theme.faint
        $top.Children.Add($tg) | Out-Null

        $g1 = New-Object System.Windows.Controls.TextBlock
        $g1.Text = $p.Gains
        $g1.FontSize = 11.5
        $g1.Margin = '0,9,0,0'
        $g1.TextWrapping = 'Wrap'
        $g1.Foreground = New-Brush $theme.muted
        $g.Children.Add($g1) | Out-Null

        $g2 = New-Object System.Windows.Controls.TextBlock
        $g2.Text = $p.Lacks
        $g2.FontSize = 11
        $g2.Margin = '0,5,0,0'
        $g2.TextWrapping = 'Wrap'
        $g2.Foreground = New-Brush $theme.faint
        $g.Children.Add($g2) | Out-Null

        # 切换按钮
        $btn = New-Object System.Windows.Controls.Border
        $btn.CornerRadius = 6
        $btn.Padding = '12,5,12,5'
        $btn.HorizontalAlignment = 'Right'
        $btn.Margin = '0,9,0,0'
        $btn.Cursor = [System.Windows.Input.Cursors]::Hand
        $btn.Background = New-Brush $theme.input
        $btn.BorderBrush = New-Brush $theme.border
        $btn.BorderThickness = 1
        $btn.Tag = $p.Id
        $g.Children.Add($btn) | Out-Null

        $bt = New-Object System.Windows.Controls.TextBlock
        $bt.Text = '切换'
        $bt.FontSize = 11.5
        $bt.Foreground = New-Brush $theme.text
        $btn.Child = $bt

        $btn.Add_MouseEnter({ param($s, $e) $s.Background = New-Brush $theme.cardHover })
        $btn.Add_MouseLeave({ param($s, $e) $s.Background = New-Brush $theme.input })
        $btn.Add_MouseLeftButtonUp({
            param($s, $e)
            $id = [string]$s.Tag
            $bt.Text = '切换中…'
            try {
                $r = Invoke-ShellProfile $id
                Write-Trace ('shell applied ' + $id + ' -> ' + ($r -join ','))
            } catch {
                Write-Trace ('shell apply failed ' + $_.Exception.Message)
            }
            Start-Sleep -Milliseconds 600
            $bt.Text = '切换'
            & $syncBar
        }.GetNewClosure())
    }

    # ---- 底栏
    $foot = New-Object System.Windows.Controls.StackPanel
    $foot.Orientation = 'Horizontal'
    $foot.HorizontalAlignment = 'Right'
    $foot.Margin = '0,2,0,0'
    $col.Children.Add($foot) | Out-Null

    $rb = New-Object System.Windows.Controls.Border
    $rb.CornerRadius = 6
    $rb.Padding = '14,7,14,7'
    $rb.Margin = '0,0,10,0'
    $rb.Cursor = [System.Windows.Input.Cursors]::Hand
    $rb.Background = New-Brush $theme.input
    $rb.BorderBrush = New-Brush $theme.border
    $rb.BorderThickness = 1
    $foot.Children.Add($rb) | Out-Null

    $rt = New-Object System.Windows.Controls.TextBlock
    $rt.Text = '还原到切换前'
    $rt.FontSize = 12
    $rt.Foreground = New-Brush $theme.text
    $rb.Child = $rt

    $rb.Add_MouseLeftButtonUp({
        $ok = Restore-ShellSnapshot
        if (-not $ok) {
            $barTxt.Text = '还没建立还原点 —— 先切一次，还原点会自己生成'
        } else {
            & $syncBar
            $barTxt.Text = '已还原到切换前的样子'
        }
    }.GetNewClosure())

    $cb = New-Object System.Windows.Controls.Border
    $cb.CornerRadius = 6
    $cb.Padding = '14,7,14,7'
    $cb.Cursor = [System.Windows.Input.Cursors]::Hand
    $cb.Background = New-Brush $theme.accent
    $foot.Children.Add($cb) | Out-Null

    $ct = New-Object System.Windows.Controls.TextBlock
    $ct.Text = '关闭'
    $ct.FontSize = 12
    $ct.Foreground = New-Brush '#FFFFFF'
    $cb.Child = $ct
    $cb.Add_MouseLeftButtonUp({ $script:shellWin.Close() })

    $w.Add_KeyDown({
        param($s, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Escape) { $script:shellWin.Close() }
    })

    Write-Trace 'syswin shown'
    [void]$w.ShowDialog()
    $script:shellWin = $null
}
$miSystems.Add_Click({ Show-SystemWindow })

# ---------------------------------------------------------------- 收起态时钟
# 关掉时整块 Collapsed，不留空位；开着每分钟跟一次系统时间（10 秒检查一次够用，也不费电）
function Update-Clock {
    if ($script:featClock) {
        $islandClock.Visibility = 'Visible'
        $islandClock.Text = (Get-Date).ToString('HH:mm')
    } else {
        $islandClock.Visibility = 'Collapsed'
    }
}
Update-Clock
$script:clockTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:clockTimer.Interval = [TimeSpan]::FromSeconds(10)
$script:clockTimer.Add_Tick({ Update-Clock })
$script:clockTimer.Start()

# ---------------------------------------------------------------- 系统监视
# 胶囊上的 CPU / 内存两个数。CPU 用 GetSystemTimes 的两次差值算：
# 比 Get-Counter 快两个数量级（后者每次都要拉起性能计数器会话，几百毫秒起）。
# 采样只有两次系统调用，3 秒一次的开销可以忽略。
$script:cpuIdle   = [uint64]0
$script:cpuKernel = [uint64]0
$script:cpuUser   = [uint64]0
$script:cpuReady  = $false
$brushStatOk   = New-Brush $theme.muted
$brushStatHot  = New-Brush $theme.danger
$brushNet      = New-Brush $theme.faint
# 胶囊描边的常态色，告警熄灭时要还原回它
$brushIslandBd = New-Brush $theme.border
# 告警态：底色带一点红。只靠 1px 描边在深色桌面上太弱，扫一眼看不出来
$brushIslandBg = New-Brush $theme.background
$brushIslandBgAlert = New-Brush '#2A1419'

# 网速只占 3-5 个字符：K 档给到整数就够，否则每秒跳动会把胶囊宽度带得一抖一抖
function Format-Speed([double]$kb) {
    if ([double]::IsNaN($kb) -or $kb -lt 0) { return '--' }
    if ($kb -lt 1) { return '0' }
    if ($kb -lt 10) { return ('{0:0.0}K' -f $kb) }
    if ($kb -lt 999.5) { return ('{0:0}K' -f $kb) }
    if ($kb -lt 10240) { return ('{0:0.0}M' -f ($kb / 1024)) }
    return ('{0:0}M' -f ($kb / 1024))
}

function Get-CpuPercent {
    if (-not $script:nativeOk) { return -1 }
    try {
        $i = [uint64]0; $k = [uint64]0; $u = [uint64]0
        if (-not [TP2.Sys]::GetSystemTimes([ref]$i, [ref]$k, [ref]$u)) { return -1 }
        if (-not $script:cpuReady) {
            $script:cpuIdle = $i; $script:cpuKernel = $k; $script:cpuUser = $u
            $script:cpuReady = $true
            return -1
        }
        # kernel 时间里已经含 idle，所以总时间 = kernel + user
        $di = [double]($i - $script:cpuIdle)
        $dt = [double](($k - $script:cpuKernel) + ($u - $script:cpuUser))
        $script:cpuIdle = $i; $script:cpuKernel = $k; $script:cpuUser = $u
        if ($dt -le 0) { return -1 }
        $pct = (1.0 - ($di / $dt)) * 100.0
        if ($pct -lt 0) { $pct = 0 }
        if ($pct -gt 100) { $pct = 100 }
        return [int][Math]::Round($pct)
    } catch { return -1 }
}

function Get-MemPercent {
    if (-not $script:nativeOk) { return -1 }
    try {
        $m = New-Object 'TP2.Sys+MEMSTAT'
        if (-not [TP2.Sys]::GlobalMemoryStatusEx($m)) { return -1 }
        return [int]$m.dwMemoryLoad
    } catch { return -1 }
}

# ---------------------------------------------------------------- 电脑加速
# 只做一件事：把各进程的工作集交还系统（EmptyWorkingSet）。
# 不杀进程、不动页面文件、不碰系统缓存——前两个有风险，后一个要提权普通账户做不到。
# 代价是进程下次访问时缺页重读，所以只在内存真紧张时动手，并且带冷却。
$script:boostLast   = [DateTime]::MinValue
$script:boostBusy   = $false
$script:boostLevel  = 'light'
$script:boostNote   = ''
$script:boostNoteAt = [DateTime]::MinValue

# 跳过名单在 TP2.Boost 里（C# 端判断），这里只留状态位

function Invoke-Boost {
    param([switch]$Auto, [string]$Level = '')
    if (-not $script:nativeOk) { return $false }
    if ($script:boostBusy) { return $false }
    # 真正的循环在 TP2.Boost 的后台线程里，这里只负责发车，绝不阻塞界面
    if ([TP2.Boost]::Running) { return $false }
    $lv = if ($Level) { $Level } else { $script:autoLevel }
    if (@('light', 'medium', 'heavy') -notcontains $lv) { $lv = 'light' }
    [TP2.Boost]::Level = $lv
    $script:boostLevel = $lv
    $script:boostBusy = $true
    [TP2.Boost]::RunAsync()
    Write-Trace ('boost: start auto={0} level={1}' -f [bool]$Auto, $lv)
    return $true
}

# ---------------------------------------------------------------- 清理历史
# 对应 Mem Reduct 的 History.txt：每次清完记一条，含触发方式、档位、释放量、
# 命中进程数和耗时。落成同目录的 memclean.json，条数上限由 autoclean.logKeep 管。
$script:cleanLogPath = Join-Path $configRoot 'memclean.json'
$script:cleanLog = $null

function Read-CleanLog {
    # 逗号不能省：直接 return 一个 ArrayList 会被管道展开成固定大小的 Object[]，
    # 调用方再 .Add() 就报「集合的大小是固定的」。
    if ($null -ne $script:cleanLog) { return ,$script:cleanLog }
    $list = New-Object System.Collections.ArrayList
    try {
        if (Test-Path -LiteralPath $script:cleanLogPath) {
            $j = [IO.File]::ReadAllText($script:cleanLogPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($it in @($j.items)) {
                if ($null -eq $it) { continue }
                [void]$list.Add([pscustomobject]@{
                    t     = [string]$it.t
                    k     = [string]$it.k
                    lv    = [string]$it.lv
                    freed = [int]$it.freed
                    hit   = [int]$it.hit
                    ms    = [int]$it.ms
                })
            }
        }
    } catch {
        Write-Trace ('cleanlog read failed: ' + $_.Exception.Message)
    }
    $script:cleanLog = $list
    return ,$list
}

function Save-CleanLog {
    if ($null -eq $script:cleanLog) { return }
    try {
        # 按时间正序追加，超上限就从最老的开始削，文件不会无限长大
        while ($script:cleanLog.Count -gt $script:autoLogKeep) { $script:cleanLog.RemoveAt(0) }
        $o = [ordered]@{ ver = 1; items = @($script:cleanLog) }
        [IO.File]::WriteAllText($script:cleanLogPath,
            ($o | ConvertTo-Json -Depth 5),
            (New-Object Text.UTF8Encoding $false))
    } catch {
        Write-Trace ('cleanlog save failed: ' + $_.Exception.Message)
    }
}

function Add-CleanLog([string]$kind, [string]$level, [int]$freed, [int]$hit, [int]$ms) {
    $list = Read-CleanLog
    [void]$list.Add([pscustomobject]@{
        t     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        k     = $kind
        lv    = $level
        freed = $freed
        hit   = $hit
        ms    = $ms
    })
    Save-CleanLog
}

function Get-CleanStats {
    $list = Read-CleanLog
    $n = 0
    $sum = [int64]0
    $last = ''
    foreach ($it in $list) {
        $n++
        if ($it.freed -gt 0) { $sum += [int64]$it.freed }
        $last = $it.t
    }
    return [pscustomobject]@{ count = $n; freedMB = $sum; last = $last }
}

function Test-Warn([string]$key, [double]$value, [double]$limit) {
    # 滞回：上穿阈值点亮，下穿「阈值减 5」才熄灭，免得在阈值那一条线上下反复闪
    if ($limit -le 0) { return }
    if ($value -le 0) { return }   # 取不到数（-- 时传 0）时不当成低于阈值去复位
    $hot = [bool]$script:warnHot[$key]
    if ($value -ge $limit) {
        if (-not $hot) {
            $last = $script:warnAt[$key]
            if ($null -eq $last -or ((Get-Date) - $last).TotalSeconds -ge $script:warnCooldown) {
                $script:warnHot[$key] = $true
                $script:warnAt[$key]  = Get-Date
                Write-Trace ('warn: {0} hit {1:0.#} >= {2}' -f $key, $value, $limit)
            }
        }
    } elseif ($value -lt ($limit - 5)) {
        if ($hot) {
            $script:warnHot[$key] = $false
            Write-Trace ('warn: {0} cleared at {1:0.#}' -f $key, $value)
        }
    }
}

function Update-Stat {
    # 显示是三段可选的东西：CPU/内存一段、网速一段、温度一段。加速又独立于显示之外，
    # 所以任一项开着都得进这个函数，不能只在 monitor 开着时才跑。
    $showStat = $script:featMonitor -or $script:featNet -or $script:featTherm
    if (-not $showStat -and -not $script:featBoost) { return }

    # 后台加速跑完了就收尾：记下这次释放了多少，胶囊顶上显示 6 秒
    if ($script:boostBusy -and $script:nativeOk -and -not [TP2.Boost]::Running) {
        $script:boostBusy = $false
        $script:boostLast = Get-Date
        $freed = [int][TP2.Boost]::LastFreed
        $hit   = [int][TP2.Boost]::LastHit
        $ms    = [int][TP2.Boost]::LastMs
        $step  = [int][TP2.Boost]::DeepStep
        $lv    = [string]$script:boostLevel
        if ([string]::IsNullOrEmpty($lv)) { $lv = 'light' }
        # 触发方式是发车时记下的，收车时才知道该记成 auto 的"mem"还是"timer"
        $kind = if ($script:autoWhy) { $script:autoWhy } else { 'manual' }
        $script:autoWhy  = ''
        $script:autoLast = Get-Date
        if ($freed -ge 0 -or $hit -gt 0) { Add-CleanLog $kind $lv $freed $hit $ms }
        if ($freed -ge 0) {
            $script:boostNote = ('↓{0}MB' -f $freed)
            $script:boostNoteAt = Get-Date
            Write-Trace ('boost: island shows {0}' -f $script:boostNote)
        }
        Write-Trace ('boost: done kind={0} level={1} step={2} procs={3} freed={4}MB in {5}ms' -f $kind, $lv, $step, $hit, $freed, $ms)
    }

    $c = Get-CpuPercent
    $m = Get-MemPercent
    if ($script:featNet -and $script:nativeOk) {
        try {
            [TP2.Net]::Sample()
            # 采样和入账绑在一起：不显示网速时压根没采样，也就没有可入账的增量
            $di = [int64]0; $doo = [int64]0
            [TP2.Net]::TakeDelta([ref]$di, [ref]$doo)
            Add-Traffic $di $doo
        } catch { }
    }
    # 温度/频率/磁盘一次采完：三个都是常驻 PerformanceCounter，合计不到 1ms
    if ($script:nativeOk) { try { [TP2.Perf]::Sample() } catch { } }

    # 自动清理：两条触发路，谁先到算谁——
    #   1) 内存压过阈值（阈值填 0 表示不走这条）
    #   2) 距上次清理到了设定间隔（间隔填 0 表示不定时）
    # 两条都要过冷却。冷却卡在"上一次清理"上而不是各自的计时器上：
    # 内存长期在高位时，按间隔算的计时器可能刚重置就被阈值这条又踢一次，白清。
    # 这一步放在「系统占用」的显示判断之前——关掉数字显示只影响胶囊外观，
    # 清理是独立的一档，照样工作。
    if ($script:featBoost -and -not $script:boostBusy -and $script:autoEnabled) {
        $why = ''
        if ($script:autoThreshold -gt 0 -and $m -ge $script:autoThreshold) {
            $why = 'mem'
        } elseif ($script:autoIntervalMin -gt 0 -and
                  ((Get-Date) - $script:autoLast).TotalMinutes -ge $script:autoIntervalMin) {
            $why = 'timer'
        }
        if ($why -and ((Get-Date) - $script:boostLast).TotalSeconds -ge $script:autoCooldown) {
            $script:autoWhy = $why
            [void](Invoke-Boost -Auto)
        }
    }

    # ---- 阈值提醒 ----
    # 采到的数一落地就判，跟显示开关无关：胶囊上不显示温度，温度超了也照样要提醒
    Test-Warn 'cpu' ([double]$c) ([double]$script:warnCpu)
    Test-Warn 'mem' ([double]$m) ([double]$script:warnMem)
    if ($script:nativeOk) {
        try { Test-Warn 'temp' ([double][TP2.Perf]::TempC) ([double]$script:warnTemp) } catch { }
        if ($script:warnNetKB -gt 0) {
            try { Test-Warn 'net' ([double][TP2.Net]::KBIn) ([double]$script:warnNetKB) } catch { }
        }
    }

    if (-not $showStat) {
        $islandStat.Visibility = 'Collapsed'
        return
    }

    $islandStat.Visibility = 'Visible'

    # 告警外观：任一指标在告警态，胶囊描边转红、前面亮一个感叹号
    $hotKeys = @($script:warnHot.Keys | Where-Object { $script:warnHot[$_] })
    $isHot = $hotKeys.Count -gt 0
    if ($isHot) {
        $island.BorderBrush = $brushStatHot
        $island.BorderThickness = [System.Windows.Thickness]::new(1.5)
        $island.Background = $brushIslandBgAlert
        $statWarn.Foreground = $brushStatHot
        $statWarn.Visibility = 'Visible'
        $statWarn.ToolTip = ('超出阈值：' + ($hotKeys -join '、'))
    } else {
        $island.BorderBrush = $brushIslandBd
        $island.BorderThickness = [System.Windows.Thickness]::new(1)
        $island.Background = $brushIslandBg
        $statWarn.Visibility = 'Collapsed'
    }

    # ---- 左半：CPU / 内存 ----
    $mv = if ($script:featMonitor) { 'Visible' } else { 'Collapsed' }
    $statCpuDot.Visibility = $mv
    $statCpu.Visibility = $mv
    $statCpuSep.Visibility = $mv
    $statMemDot.Visibility = $mv
    $statMem.Visibility = $mv
    if ($script:featMonitor) {
        $statCpu.Text = if ($c -ge 0) { "CPU $c%" } else { 'CPU --' }
        $statCpu.Foreground = if ($c -ge 80) { $brushStatHot } else { $brushStatOk }
        # 刚加速完的几秒里，把释放量顶在内存位置，让人知道它自动动过手
        if ($script:boostNote -and ((Get-Date) - $script:boostNoteAt).TotalSeconds -lt 6) {
            $statMem.Text = $script:boostNote
            $statMem.Foreground = $brushStatOk
        } else {
            $statMem.Text = if ($m -ge 0) { "内存 $m%" } else { '内存 --' }
            # 过 80% 转红：不用点开任何东西就知道该关几个程序了
            $statMem.Foreground = if ($m -ge 80) { $brushStatHot } else { $brushStatOk }
        }
    }

    # ---- 温度：挂在 CPU 后面 ----
    $tv = if ($script:featTherm) { 'Visible' } else { 'Collapsed' }
    $statTemp.Visibility = $tv
    if ($script:featTherm) {
        $tc = [double][TP2.Perf]::TempC
        if ($tc -gt 0) {
            $statTemp.Text = ('{0:0}°' -f $tc)
            # 80 度往上才是真热；中间区间保持灰，不要一点风吹草动就变红
            $statTemp.Foreground = if ($tc -ge 80) { $brushStatHot } else { $brushNet }
        } else {
            $statTemp.Text = '--°'
            $statTemp.Foreground = $brushNet
        }
    }

    # ---- 右半：网速 ----
    # 分隔点只在那一段真显示时才出现，否则会留下一个孤零零的「·」
    $dot = if ($script:featMonitor -and $script:featNet) { 'Visible' } else { 'Collapsed' }
    $statNetDot.Visibility = $dot
    $nv = if ($script:featNet) { 'Visible' } else { 'Collapsed' }
    $statNetDown.Visibility = $nv
    $statNetUp.Visibility = $nv
    if ($script:featNet) {
        try {
            $kbIn  = [double][TP2.Net]::KBIn
            $kbOut = [double][TP2.Net]::KBOut
            $statNetDown.Text = '↓' + (Format-Speed $kbIn)
            $statNetUp.Text   = '↑' + (Format-Speed $kbOut)
            # 跑满带宽的下载值得一眼看见，用亮色；平时 muted，不抢 CPU/内存的注意力
            $statNetDown.Foreground = if ($kbIn -ge 1024) { $brushStatOk } else { $brushNet }
            $statNetUp.Foreground   = $brushNet
        } catch { }
    }
}

# 先空采一次建立基线，第一次 tick 就能给出真实数字
[void](Get-CpuPercent)
if ($script:featNet -and $script:nativeOk) { try { [TP2.Net]::Sample() } catch { } }
Update-Stat
$script:statTimer = New-Object System.Windows.Threading.DispatcherTimer
# 网速要 1 秒一拍才跟得上，CPU/内存 3 秒一拍就够；两者同时开时按快的来
$tickMs = [Math]::Max(1000, $script:monInterval)
if ($script:featNet) { $tickMs = 1000 }
$script:statTimer.Interval = [TimeSpan]::FromMilliseconds($tickMs)
$script:statTimer.Add_Tick({ Update-Stat })
if ($script:featMonitor -or $script:featBoost -or $script:featNet -or $script:featTherm) { $script:statTimer.Start() }

# ---------------------------------------------------------------- Win 键伴生
# 目标是"融合进按 Win 后弹出的那个界面"。勘察结果：Win10 开始菜单是 XAML 岛，
# EnumWindows 枚举不到它的窗口，UIAutomation 的根节点下也没有它，连"是否打开"
# 都没有官方接口。所以不去改它、也不装键盘钩子（钩子回调跑在钩子线程上，
# 线程一卡就是全系统卡键），改成"跟着 Win 键一起出现"：
# 轮询 GetAsyncKeyState 认一次 Win 单击，然后把面板贴到开始菜单右边。
# 按 Win 的那一下，开始菜单会把前台抢到 Shell_TrayWnd，用这个当"菜单真的开了"的判据。
$script:winSeenTaps = 0
$script:winLostFg   = 0
$script:trayHwnd    = [IntPtr]::Zero
$script:ownHwnd     = [IntPtr]::Zero

$script:winTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:winTimer.Interval = [TimeSpan]::FromMilliseconds(80)
$script:winTimer.Add_Tick({
    if (-not $script:nativeOk) { return }

    # 1) 后台线程数到了新的 Win 单击。这里只读计数，漏不掉也拖不慢。
    if ($script:featWinkey) {
        $taps = [TP2.Watch]::TapCount
        if ($taps -ne $script:winSeenTaps) {
            $script:winSeenTaps = $taps
            if (-not $script:expanded -and -not $script:animating) {
                $script:winMode = $true
                Peek-To $false
                Expand-Panel
                Write-Trace ('winkey: attach (tap #{0})' -f $taps)
            } else {
                Write-Trace ('winkey: tap #{0} ignored (already open)' -f $taps)
            }
        }
    }

    # 2) 伴生展开状态下跟着开始菜单走：前台离开任务栏就等于菜单收了。
    #    但"前台换成面板自己"不算——用户点面板里的工具时面板会激活，
    #    这时候收起来就变成"点一下就没了"。
    if ($script:winMode -and $script:expanded -and -not $script:animating) {
        $fg = [IntPtr]::Zero
        try { $fg = [TP2.Sys]::GetForegroundWindow() } catch { }
        if ($fg -eq $script:trayHwnd -or $fg -eq $script:ownHwnd) {
            $script:winLostFg = 0
        } else {
            $script:winLostFg++
            if ($script:winLostFg -ge 5) {
                $script:winLostFg = 0
                Collapse-Panel
                Write-Trace 'winkey: menu closed, collapse'
            }
        }
    }
})

try { $script:trayHwnd = [TP2.Sys]::FindWindow('Shell_TrayWnd', $null) } catch { }
Write-Trace ('island ready; tray=0x{0:X}' -f $script:trayHwnd.ToInt64())

# ---------------------------------------------------------------- 全局热键
# 想直接拿 Win 键唤起，但单击 Win 键是系统的开始菜单，抢它要装全局键盘钩子，
# 会把开始菜单弄坏。所以注册 Win 的组合键，抢不到就依次退到普通组合键。
$script:hotkeyOk = $false
$script:hotkeyLabel = ''
try {
    Add-Type -Namespace TP -Name Hot -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
[DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
'@
} catch { }

# 必须等窗口有 HWND 才能注册（ShowDialog 之前句柄是 0），所以在 ContentRendered 里调
function Register-Hotkey {
    if (-not $script:featHotkey) {
        $islandHint.Text = '展开 ⌄'
        $islandHint.Foreground = New-Brush $theme.faint
        Write-Trace 'hotkey: disabled by feature'
        return
    }
    if (-not $script:hkTry) { $script:hkTry = 0 }
    $script:hkTry++
    try {
        $hWnd = (New-Object System.Windows.Interop.WindowInteropHelper($win)).Handle
        if ($hWnd -eq [IntPtr]::Zero) { Write-Trace 'hotkey: hwnd=0, skipped'; return }
        if (-not $script:hkSource) {
            $script:hkSource = [System.Windows.Interop.HwndSource]::FromHwnd($hWnd)
            $script:hkHook = [System.Windows.Interop.HwndSourceHook]{
                param($h, $msg, $w, $l, [ref]$handled)
                if ($msg -eq 0x0312) { Write-Trace 'hotkey fired'; Toggle-Panel; $handled.Value = $true }
                return [IntPtr]::Zero
            }
            $script:hkSource.AddHook($script:hkHook)
        }
        # MOD_ALT=1 MOD_CONTROL=2 MOD_SHIFT=4 MOD_WIN=8；VK_OEM_3=反引号，VK_SPACE=空格
        # 先绑 Ctrl+Alt+Space 这个不受系统菜单干扰的；再把 Win + ` 也挂上，两个都能用。
        # 只用 Win 组合的话，第一次按键常常被开始菜单吃掉，体验很怪。
        $cands = @(
            [pscustomobject]@{ Label = 'Ctrl + Alt + Space'; Mods = 3; Vk = 32;  Id = 9001 }
            [pscustomobject]@{ Label = 'Win + `';            Mods = 8; Vk = 192; Id = 9002 }
        )
        foreach ($c in $cands) {
            if ([TP.Hot]::RegisterHotKey($hWnd, [int]$c.Id, [uint32]$c.Mods, [uint32]$c.Vk)) {
                if (-not $script:hotkeyOk) {
                    $script:hotkeyOk = $true
                    $script:hotkeyLabel = [string]$c.Label
                }
            }
        }
    } catch {
        Write-Trace ('hotkey failed: ' + $_.Exception.Message)
    }
    if ($script:hotkeyOk) {
        $islandHint.Text = $script:hotkeyLabel
        $islandHint.Foreground = New-Brush $theme.muted
    } else {
        $islandHint.Text = '展开 ⌄'
        # 上一个实例刚退出时，它的热键可能还没释放，隔一会儿再抢一次。
        # 计时器必须挂在 $script 上：只存在局部变量里的话，函数一返回就没人引用，
        # GC 会把它收走，Tick 永远不会再来 —— 表现就是「重试了 4 次」但其实一次没重试。
        if ($script:hkTry -lt 4) {
            if ($script:hkRetryTimer) { $script:hkRetryTimer.Stop() }
            $t = New-Object System.Windows.Threading.DispatcherTimer
            $t.Interval = [TimeSpan]::FromMilliseconds(800)
            $t.Add_Tick({ $script:hkRetryTimer.Stop(); Register-Hotkey })
            $t.Start()
            $script:hkRetryTimer = $t
        }
    }
    Write-Trace ('hotkey: ok={0} key={1} try={2}' -f $script:hotkeyOk, $script:hotkeyLabel, $script:hkTry)
}

# 位置不再随窗口变化（灵动岛固定贴屏幕顶部居中），关窗时没必要再回写 left/top
$win.Add_Closed({
    # 退出前把还没落盘的流量账写掉：最多丢最后 30 秒，不留一整天
    try { Save-Traffic } catch { }
    Write-Trace 'closed'
})

$win.Add_ContentRendered({
    # 窗口有 HWND 了，先挂热键
    Register-Hotkey
    try { $script:ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($win)).Handle } catch { }
    # 首帧已经画出来了：通知 exe 把启动动画收掉，然后开始补图标
    try {
        $evName = if ($env:TOOLSPANEL_READY) { $env:TOOLSPANEL_READY } else { 'Local\ToolsPanelReady' }
        $ev = [System.Threading.EventWaitHandle]::OpenExisting($evName)
        [void]$ev.Set()
        $ev.Dispose()
    } catch { }
    $win.Dispatcher.BeginInvoke([Action]{ Pump-Groups },
        [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    $win.Dispatcher.BeginInvoke([Action]{ Pump-Icons 3 },
        [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    Write-Trace 'content rendered'
    $win.Activate() | Out-Null
    # 常驻顶部：别的程序一弹窗就把胶囊压住的话，用户会以为它没了
    $win.Topmost = $true
    # 边缘隐藏的轮询只在功能开着时才跑
    if ($script:featAutohide) {
        $script:peekLastIn = [Environment]::TickCount
        $script:peekTimer.Start()
    }
    # Win 键监视线程：只要开着伴生，就让后台线程转起来
    if ($script:featWinkey -and $script:nativeOk) {
        try {
            $script:trayHwnd = [TP2.Sys]::FindWindow('Shell_TrayWnd', $null)
            [TP2.Watch]::Start($script:trayHwnd)
            $script:winSeenTaps = [TP2.Watch]::TapCount
        } catch { Write-Trace ('winkey start failed: ' + $_.Exception.Message) }
        $script:winTimer.Start()
        Write-Trace ('winkey: watcher started tray=0x{0:X}' -f $script:trayHwnd.ToInt64())
    }
    Write-WindowPos
    # 贴任务栏模式：先按当前任务栏位置摆好，再起一秒一次的跟随
    if ($script:dockMode -eq 'taskbar') {
        Update-IslandDock -Force
        $script:dockTimer.Start()
        Write-Trace ('dock: follow started anchor={0}' -f $script:dockAnchor)
    }
    # 调试用：设 TP_SHOWCLEAN=1 启动时直接弹自动清理窗
    if ($env:TP_SHOWCLEAN) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-CleanWindow } catch {
                Write-Trace ('cleanwin error: ' + $_.Exception.Message + ' @ ' + $_.ScriptStackTrace)
            }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHOWCLEANLOG=1 启动时直接弹清理历史窗
    if ($env:TP_SHOWCLEANLOG) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-CleanLogWindow } catch { Write-Trace ('cleanlog error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHOWFEAT=1 启动时直接弹出功能窗，方便截图核对
    if ($env:TP_SHOWFEAT) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-FeatureWindow } catch { Write-Trace ('featwin error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHOWWARN=1 启动时直接弹阈值窗，配合 TP_SHOT 出图核对
    if ($env:TP_SHOWWARN) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-WarnWindow } catch { Write-Trace ('warnwin error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHOWTRAFFIC=1 启动时直接弹流量历史窗，配合 TP_SHOT 出图核对
    if ($env:TP_SHOWTRAFFIC) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-TrafficWindow } catch { Write-Trace ('trafficwin error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHOWSYS=1 启动时直接弹出系统状态窗，配合 TP_SHOT 出图核对
    if ($env:TP_SHOWSYS) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-SysStatus } catch { Write-Trace ('syswin error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHELL=win11 启动时直接切一套外壳，可核验整条链路而不依赖点鼠标
    if ($env:TP_SHELL) {
        $win.Dispatcher.BeginInvoke([Action]{
            try {
                if ($env:TP_SHELL -eq 'restore') {
                    $ok = Restore-ShellSnapshot
                    Write-Trace ('TP_SHELL restore -> ' + $ok)
                } else {
                    $r = Invoke-ShellProfile $env:TP_SHELL
                    Write-Trace ('TP_SHELL ' + $env:TP_SHELL + ' -> [' + ($r -join ',') + ']')
                }
            } catch { Write-Trace ('TP_SHELL error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_SHOWSYSTEM=1 启动时直接弹系统切换窗，方便截图核对
    if ($env:TP_SHOWSYSTEM) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-SystemWindow } catch { Write-Trace ('syswin error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
    # 调试用：设 TP_WINMODE=1 直接用伴生布局展开，不必真按 Win
    if ($env:TP_WINMODE) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { $script:winMode = $true; Peek-To $false; Expand-Panel } catch { Write-Trace ('winmode error: ' + $_.Exception.Message) }
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }
})

# 失焦就把面板收回胶囊。给 150ms 缓冲——点工具启动、拉出右键菜单都会让窗口瞬间失焦，
# 立刻收会像"点一下面板就没了"。
$script:blurTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:blurTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:blurTimer.Add_Tick({
    $script:blurTimer.Stop()
    if (-not $script:expanded -or $script:animating) { return }
    if ($script:editing) { return }
    if ($ctx.IsOpen -or $islandCtx.IsOpen) { return }
    if ($win.IsActive) { return }
    Collapse-Panel
})
$win.Add_Deactivated({
    if (-not $script:expanded) { return }
    if ($script:editing) { return }
    $script:blurTimer.Stop()
    $script:blurTimer.Start()
})
Write-Trace ("showing (icon cache: hit={0} miss={1})" -f $script:iconHits, $script:iconMiss)
if ($env:TP_SHOWPAGE) {
    # 出图专用：Show() 让主窗真渲染一次（ContentRendered 才会触发），再同步弹虚拟内存页。
    # 平时走 ShowDialog，这一条只在设了 TP_SHOWPAGE 时替换掉。
    $win.Show()
    try { Show-PageFileWindow } catch {
        Write-Trace ('pagewin error: ' + $_.Exception.Message + ' @ ' + $_.ScriptStackTrace)
    }
} else {
    [void]$win.ShowDialog()
}
