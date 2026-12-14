#requires -version 5.1
<#
    ToolsPanel —— 零常驻的磁贴式工具启动器
    纯 PowerShell + WPF，不安装任何依赖，关掉即释放全部资源。

    配置：同目录 config.json（首次运行自动生成）
    启动：launch.vbs（无窗口）或直接 powershell -File panel.ps1
    参数：-ClearCache  清空图标缓存（换了快捷方式图标后跑一次）
#>

param(
    [switch]$ClearCache
)

Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase,System.Drawing

$ErrorActionPreference = 'Stop'

$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$cfgPath = Join-Path $here 'config.json'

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
        window      = [ordered]@{ width = 880; height = 646; cornerRadius = 18; maxScreenRatio = 0.92 }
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
$script:logPath = Join-Path $here 'panel.log'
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

function New-Brush([string]$hex) {
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
    $b.Freeze()
    return $b
}

$wshell = New-Object -ComObject WScript.Shell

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
    </Window.Resources>

  <Border CornerRadius="@@R@@" Background="@@BG@@" BorderBrush="@@BD@@" BorderThickness="1">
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
        <Border x:Name="CloseBtn" Grid.Column="2" Width="28" Height="28" CornerRadius="7" Background="Transparent"
                VerticalAlignment="Center" Cursor="Hand">
          <TextBlock x:Name="CloseGlyph" Text="✕" FontSize="13" Foreground="@@MUTED@@"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
      </Grid>

      <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Margin="26,0,12,0" Padding="0,0,10,0">
        <StackPanel x:Name="Body"/>
      </ScrollViewer>

      <TextBlock Grid.Row="2" Text="@@FOOT@@" FontFamily="Microsoft YaHei UI"
                 FontSize="10.5" Foreground="@@FAINT@@" Margin="28,8,0,14"/>
    </Grid>
  </Border>
</Window>
'@

$xaml = $xamlTemplate
$map = [ordered]@{
    '@@W@@'     = [string]$winCfg.width
    '@@H@@'     = [string]$winCfg.height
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
    '@@FOOT@@'  = [string]$cfg.footer
}
foreach ($k in $map.Keys) { $xaml = $xaml.Replace($k, $map[$k]) }

$win    = [Windows.Markup.XamlReader]::Parse($xaml)
$body   = $win.FindName('Body')
$search = $win.FindName('Search')
$hint   = $win.FindName('Hint')
$countText = $win.FindName('CountText')
$closeBtn  = $win.FindName('CloseBtn')
$closeGlyph= $win.FindName('CloseGlyph')
$header    = $win.FindName('Header')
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

$groupDirs = @()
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

foreach ($dir in $groupDirs) {
    $files = @()
    if ($fileMap.ContainsKey($dir.FullName)) { $files = @($fileMap[$dir.FullName] | Sort-Object Name) }
    if ($files.Count -eq 0 -and $cfg.hideEmpty) { continue }
    if ($files.Count -eq 0) { continue }

    $gname = $dir.Name
    $color = if ($colorMap.ContainsKey($gname)) { $colorMap[$gname] } else { $theme.accent }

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

        $img = New-Object System.Windows.Controls.Image
        $img.Width = $tileCfg.icon
        $img.Height = $tileCfg.icon
        $img.Margin = '0,0,0,6'
        [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, [System.Windows.Media.BitmapScalingMode]::HighQuality)
        $src = Get-TileIcon $f.FullName
        if ($src) {
            $img.Source = $src
        } else {
            $img.Width = 0; $img.Height = 0; $img.Margin = '0,0,0,2'
        }
        $inner.Children.Add($img) | Out-Null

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
        $tile.Add_MouseLeftButtonUp({ param($s, $e) try { Start-Process -FilePath $s.Tag } catch { } })

        $wrap.Children.Add($tile) | Out-Null
        $entry = [pscustomobject]@{ Tile = $tile; Name = "$rawName $name" }
        [void]$script:allTiles.Add($entry)
        [void]$ginfo.Tiles.Add($entry)
        $total++
    }

    $gsp.Children.Add($wrap) | Out-Null
    $body.Children.Add($gsp) | Out-Null
    [void]$script:groups.Add($ginfo)
    Write-Trace ("group {0}: {1} items" -f $gname, $files.Count)
}

$countText.Text = [string]$total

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
    $hint.Visibility = if ($q.Length -eq 0) { 'Visible' } else { 'Collapsed' }
    $any = $false
    foreach ($g in $script:groups) {
        $n = 0
        foreach ($it in $g.Tiles) {
            $vis = ($q.Length -eq 0) -or ($it.Name -like "*$q*")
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

$header.Add_MouseLeftButtonDown({ param($s, $e) $win.DragMove() })
$closeBtn.Add_MouseLeftButtonUp({ $win.Close() })
$closeBtn.Add_MouseEnter({ $closeBtn.Background = New-Brush $theme.danger; $closeGlyph.Foreground = New-Brush '#FFFFFF' })
$closeBtn.Add_MouseLeave({ $closeBtn.Background = New-Brush '#00FFFFFF'; $closeGlyph.Foreground = New-Brush $theme.muted })

$win.Add_PreviewKeyDown({
    param($s, $e)
    $inSearch = $search.IsKeyboardFocusWithin
    # 搜索框里有文字时，左右键留给光标编辑；没文字时照常切换磁贴
    $editText = $inSearch -and ($search.Text.Length -gt 0)
    switch ($e.Key) {
        'Escape' {
            if ($search.Text.Length -gt 0) { $search.Text = '' } else { $win.Close() }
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
                if ($i -lt $vt.Count) {
                    try { Start-Process -FilePath $vt[$i].Tile.Tag } catch { }
                }
            }
            $e.Handled = $true
        }
    }
})

# ---------------------------------------------------------------- 尺寸与位置

$wa = [System.Windows.SystemParameters]::WorkArea
$win.Height = [Math]::Min($win.Height, $wa.Height * $winCfg.maxScreenRatio)
$win.Width  = [Math]::Min($win.Width,  $wa.Width  * $winCfg.maxScreenRatio)
$win.Left = $wa.Left + ($wa.Width  - $win.Width)  / 2
$win.Top  = $wa.Top  + ($wa.Height - $win.Height) / 2

$win.Add_ContentRendered({
    $search.Focus() | Out-Null
    $win.Activate() | Out-Null
    # 从快捷方式 / wscript 等后台方式启动时，Windows 的前台锁定会挡住 Activate()，
    # 窗口会开在其它窗口下面，看起来像"点了没反应"。用 Topmost 闪一下把窗口提到最前再解除。
    $win.Topmost = $true
    $win.Topmost = $false
    # 渲染后才知道每行能放几个，方向键换行要用这个数
    if ($script:firstWrap -and $script:firstWrap.ActualWidth -gt 0) {
        $slot = [double]$tileCfg.width + 8
        $script:cols = [Math]::Max(1, [int][Math]::Floor(($script:firstWrap.ActualWidth - 2) / $slot))
    }
})
Write-Trace ("showing (icon cache: hit={0} miss={1})" -f $script:iconHits, $script:iconMiss)
[void]$win.ShowDialog()