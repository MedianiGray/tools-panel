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
$script:version = '1.6.0'
# 保存后自动重启时置 true，避免关窗回调把「正在退出」误当成用户拖过窗口
$script:restarting = $false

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
        }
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

$winmCfg = $cfg.winmode
if ($null -eq $winmCfg) { $winmCfg = [pscustomobject]@{ menuWidth = 640; gap = 16; margin = 24 } }
$script:menuWidth  = [int]$winmCfg.menuWidth
$script:menuGap    = [int]$winmCfg.gap
$script:menuMargin = [int]$winmCfg.margin

$monCfg = $cfg.monitor
if ($null -eq $monCfg) { $monCfg = [pscustomobject]@{ interval = 3000 } }
$script:monInterval = [int]$monCfg.interval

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
}
'@
    $script:nativeOk = $true
} catch {
    Write-Trace ('native add-type failed: ' + $_.Exception.Message)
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
          <Border x:Name="StatCpuDot" Width="4" Height="4" CornerRadius="2" Background="@@G4@@"
                  VerticalAlignment="Center" Margin="0,1,5,0"/>
          <TextBlock x:Name="StatCpu" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     VerticalAlignment="Center" Text="--"/>
          <TextBlock Text="·" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     Margin="5,0" VerticalAlignment="Center"/>
          <Border x:Name="StatMemDot" Width="4" Height="4" CornerRadius="2" Background="@@G2@@"
                  VerticalAlignment="Center" Margin="0,1,5,0"/>
          <TextBlock x:Name="StatMem" FontFamily="Consolas" FontSize="10.5" Foreground="@@FAINT@@"
                     VerticalAlignment="Center" Text="--"/>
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
$islandW = 460.0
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
$statMemDot  = $win.FindName('StatMemDot')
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
        $script:expandT = $panelTop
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
}

$featMeta = @(
    [pscustomobject]@{ Key = 'autohide';  Label = '屏幕边缘隐藏'; Desc = '鼠标离开后胶囊沉到屏幕外，只留一条边；碰到屏幕顶边滑回来' }
    [pscustomobject]@{ Key = 'clock';     Label = '收起态显示时间'; Desc = '胶囊右侧带一个 HH:mm，每 10 秒跟一次系统时间' }
    [pscustomobject]@{ Key = 'monitor';   Label = '系统占用';     Desc = '胶囊上显示 CPU 与内存占用，过 80% 转红；3 秒采一次' }
    [pscustomobject]@{ Key = 'hotkey';    Label = '全局热键';     Desc = 'Ctrl + Alt + Space，任意窗口下都能唤起或收起' }
    [pscustomobject]@{ Key = 'winkey';    Label = 'Win 键伴生';   Desc = '按一下 Win，面板贴到开始菜单右边一起出现；开始菜单收走它也跟着收' }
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
    $fw.Height = 492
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
            foreach ($k in @('autohide', 'clock', 'monitor', 'hotkey', 'winkey', 'autostart')) {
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
    })
    [void]$fw.ShowDialog()
}
$miFeatures.Add_Click({ Show-FeatureWindow })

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

function Update-Stat {
    if (-not $script:featMonitor) {
        $islandStat.Visibility = 'Collapsed'
        return
    }
    $islandStat.Visibility = 'Visible'
    $c = Get-CpuPercent
    $m = Get-MemPercent
    $statCpu.Text = if ($c -ge 0) { "CPU $c%" } else { 'CPU --' }
    $statMem.Text = if ($m -ge 0) { "内存 $m%" } else { '内存 --' }
    # 过 80% 转红：不用点开任何东西就知道该关几个程序了
    $statCpu.Foreground = if ($c -ge 80) { $brushStatHot } else { $brushStatOk }
    $statMem.Foreground = if ($m -ge 80) { $brushStatHot } else { $brushStatOk }
}

# 先空采一次建立基线，第一次 tick 就能给出真实数字
[void](Get-CpuPercent)
Update-Stat
$script:statTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:statTimer.Interval = [TimeSpan]::FromMilliseconds([Math]::Max(1000, $script:monInterval))
$script:statTimer.Add_Tick({ Update-Stat })
if ($script:featMonitor) { $script:statTimer.Start() }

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
    # 调试用：设 TP_SHOWFEAT=1 启动时直接弹出功能窗，方便截图核对
    if ($env:TP_SHOWFEAT) {
        $win.Dispatcher.BeginInvoke([Action]{
            try { Show-FeatureWindow } catch { Write-Trace ('featwin error: ' + $_.Exception.Message) }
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
[void]$win.ShowDialog()