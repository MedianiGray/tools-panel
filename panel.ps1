#requires -version 5.1
<#
    ToolsPanel —— 零常驻的磁贴式工具启动器
    纯 PowerShell + WPF，不安装任何依赖，关掉即释放全部资源。

    配置：同目录 config.json（首次运行自动生成）
    启动：launch.vbs（无窗口）或直接 powershell -File panel.ps1
#>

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

$cfg = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json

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

function Get-TileIcon([string]$filePath) {
    $cands = @()
    if ([IO.Path]::GetExtension($filePath) -eq '.lnk') {
        try {
            $sc = $wshell.CreateShortcut($filePath)
            if ($sc.TargetPath) { $cands += $sc.TargetPath }
            if ($sc.IconLocation) {
                $ip = ($sc.IconLocation -split ',')[0]
                if ($ip -and (Test-Path -LiteralPath $ip)) { $cands += $ip }
            }
        } catch { }
    }
    $cands += $filePath

    foreach ($t in $cands) {
        if (-not $t) { continue }
        try {
            if (-not (Test-Path -LiteralPath $t)) { continue }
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

$script:allTiles = New-Object System.Collections.ArrayList
$total = 0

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

foreach ($dir in $groupDirs) {
    $files = @(Get-ChildItem -LiteralPath $dir.FullName -File -ErrorAction SilentlyContinue |
               Where-Object { $exts -contains $_.Extension.ToLower() } | Sort-Object Name)
    if ($files.Count -eq 0 -and $cfg.hideEmpty) { continue }
    if ($files.Count -eq 0) { continue }

    $gname = $dir.Name
    $color = if ($colorMap.ContainsKey($gname)) { $colorMap[$gname] } else { $theme.accent }

    $gsp = New-Object System.Windows.Controls.StackPanel
    $gsp.Margin = '0,4,0,10'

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

        $tile.Add_MouseEnter({ param($s, $e) $s.Background = $bgCardHover; $s.BorderBrush = $bdCardHover })
        $tile.Add_MouseLeave({ param($s, $e) $s.Background = $bgCard; $s.BorderBrush = $bdCard })
        $tile.Add_MouseLeftButtonUp({ param($s, $e) try { Start-Process -FilePath $s.Tag } catch { } })

        $wrap.Children.Add($tile) | Out-Null
        [void]$script:allTiles.Add([pscustomobject]@{ Tile = $tile; Name = "$rawName $name" })
        $total++
    }

    $gsp.Children.Add($wrap) | Out-Null
    $body.Children.Add($gsp) | Out-Null
    Write-Trace ("group {0}: {1} items" -f $gname, $files.Count)
}

$countText.Text = [string]$total

# ---------------------------------------------------------------- 交互

$search.Add_TextChanged({
    $q = $search.Text.Trim()
    $hint.Visibility = if ($q.Length -eq 0) { 'Visible' } else { 'Collapsed' }
    foreach ($it in $script:allTiles) {
        $it.Tile.Visibility = if ($q.Length -eq 0 -or $it.Name -like "*$q*") { 'Visible' } else { 'Collapsed' }
    }
})

$header.Add_MouseLeftButtonDown({ param($s, $e) $win.DragMove() })
$closeBtn.Add_MouseLeftButtonUp({ $win.Close() })
$closeBtn.Add_MouseEnter({ $closeBtn.Background = New-Brush $theme.danger; $closeGlyph.Foreground = New-Brush '#FFFFFF' })
$closeBtn.Add_MouseLeave({ $closeBtn.Background = New-Brush '#00FFFFFF'; $closeGlyph.Foreground = New-Brush $theme.muted })
$win.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $win.Close() } })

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
})
Write-Trace 'showing'
[void]$win.ShowDialog()