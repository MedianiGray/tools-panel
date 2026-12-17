# 生成图标并编译单文件 exe
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File build\build.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root 'build'
$dist = Join-Path $root 'dist'
$ico = Join-Path $build 'app.ico'
$exe = Join-Path $dist 'ToolsPanel.exe'
$script = Join-Path $root 'panel.ps1'

Add-Type -AssemblyName System.Drawing

# ---------------------------------------------------------------- 画图标
function New-IconPng {
    param([int]$size)
    $bmp = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)

    $pad = [Math]::Max(1, [int]($size * 0.04))
    $r = [Math]::Max(2, [int]($size * 0.22))
    $rect = New-Object System.Drawing.Rectangle($pad, $pad, ($size - 2 * $pad), ($size - 2 * $pad))
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc($rect.X, $rect.Y, $d, $d, 180, 90)
    $path.AddArc($rect.Right - $d, $rect.Y, $d, $d, 270, 90)
    $path.AddArc($rect.Right - $d, $rect.Bottom - $d, $d, $d, 0, 90)
    $path.AddArc($rect.X, $rect.Bottom - $d, $d, $d, 90, 90)
    $path.CloseFigure()

    $bg = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, [System.Drawing.ColorTranslator]::FromHtml('#1B1B26'), [System.Drawing.ColorTranslator]::FromHtml('#101014'), 90)
    $g.FillPath($bg, $path)
    $pen = New-Object System.Drawing.Pen([System.Drawing.ColorTranslator]::FromHtml('#2E2E3E'), [Math]::Max(1, $size / 64))
    $g.DrawPath($pen, $path)

    $colors = @('#4C8DFF', '#8C6BFF', '#FF8A3D', '#2FD4A0')
    $inner = [int]($size * 0.20)
    $gap = [Math]::Max(1, [int]($size * 0.05))
    $cell = [int](($size - 2 * $inner - $gap) / 2)
    $tileR = [Math]::Max(1, [int]($cell * 0.28))
    for ($i = 0; $i -lt 4; $i++) {
        $cx = $inner + ($i % 2) * ($cell + $gap)
        $cy = $inner + [int]($i / 2) * ($cell + $gap)
        $tr = New-Object System.Drawing.Rectangle($cx, $cy, $cell, $cell)
        $tp = New-Object System.Drawing.Drawing2D.GraphicsPath
        $td = $tileR * 2
        $tp.AddArc($tr.X, $tr.Y, $td, $td, 180, 90)
        $tp.AddArc($tr.Right - $td, $tr.Y, $td, $td, 270, 90)
        $tp.AddArc($tr.Right - $td, $tr.Bottom - $td, $td, $td, 0, 90)
        $tp.AddArc($tr.X, $tr.Bottom - $td, $td, $td, 90, 90)
        $tp.CloseFigure()
        $br = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml($colors[$i]))
        $g.FillPath($br, $tp)
        $br.Dispose(); $tp.Dispose()
    }
    $g.Dispose()
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return ,$ms.ToArray()
}

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$pngs = @()
foreach ($s in $sizes) { $pngs += , (New-IconPng -size $s) }

$ms = New-Object System.IO.MemoryStream
$bw = New-Object System.IO.BinaryWriter($ms)
$bw.Write([UInt16]0); $bw.Write([UInt16]1); $bw.Write([UInt16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $s = $sizes[$i]; $data = $pngs[$i]
    $bw.Write([byte]($(if ($s -ge 256) { 0 } else { $s })))
    $bw.Write([byte]($(if ($s -ge 256) { 0 } else { $s })))
    $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([UInt16]1); $bw.Write([UInt16]32)
    $bw.Write([UInt32]$data.Length); $bw.Write([UInt32]$offset)
    $offset += $data.Length
}
foreach ($d in $pngs) { $bw.Write($d) }
$bw.Flush()
[IO.File]::WriteAllBytes($ico, $ms.ToArray())
$bw.Dispose(); $ms.Dispose()
Write-Host ("icon: {0} ({1} bytes)" -f $ico, (Get-Item $ico).Length)

# ---------------------------------------------------------------- 编译
if (-not (Test-Path $dist)) { New-Item -ItemType Directory -Path $dist | Out-Null }
if (Test-Path $exe) { Remove-Item -LiteralPath $exe -Force }

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw 'csc.exe 未找到（需要 .NET Framework 4.x）' }

$args = @(
    '/nologo', '/target:winexe', '/platform:anycpu', '/optimize+', '/codepage:65001',
    ('/out:' + $exe),
    ('/win32icon:' + $ico),
    ('/resource:' + $script + ',panel.ps1'),
    ('/reference:System.dll'),
    ('/reference:System.Drawing.dll'),
    ('/reference:System.Windows.Forms.dll'),
    (Join-Path $build 'Launcher.cs')
)
$out = & $csc $args 2>&1
$code = $LASTEXITCODE
$out | ForEach-Object { Write-Host $_ }
if ($code -ne 0) { throw "编译失败，exit=$code" }

$item = Get-Item $exe
Write-Host ("exe: {0}  {1:N1} KB  {2}" -f $item.FullName, ($item.Length / 1KB), $item.LastWriteTime)

# ---------------------------------------------------------------- 壁纸
# 系统切换用到的五张壁纸不内嵌（一张几百 KB，塞进去 exe 就十兆了），
# 跟着 exe 放在 wallpapers\ 下。panel.ps1 读 $configRoot\wallpapers，
# 而 TOOLSPANEL_HOME 就是 exe 所在目录，所以路径天然对上。
$wallSrc = Join-Path $root 'wallpapers'
$wallDst = Join-Path $dist 'wallpapers'
if (Test-Path -LiteralPath $wallSrc) {
    if (-not (Test-Path -LiteralPath $wallDst)) { New-Item -ItemType Directory -Path $wallDst | Out-Null }
    Copy-Item -Path (Join-Path $wallSrc '*') -Destination $wallDst -Force
    Write-Host ("wallpapers: {0} files -> {1}" -f (Get-ChildItem -LiteralPath $wallDst -File).Count, $wallDst)
} else {
    Write-Host 'wallpapers: 源目录不存在，跳过（系统切换只换配色不换壁纸）'
}