using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("工具面板")]
[assembly: AssemblyProduct("ToolsPanel")]
[assembly: AssemblyDescription("零常驻的磁贴式工具启动器")]
[assembly: AssemblyCompany("MedianiGray")]
[assembly: AssemblyCopyright("MIT (c) 2026 MedianiGray")]
[assembly: AssemblyVersion("1.13.0.0")]
[assembly: AssemblyFileVersion("1.13.0.0")]

internal static class Launcher
{
    private const string ScriptResource = "panel.ps1";

    private static Process _ps;
    private static readonly DateTime StartAt = DateTime.Now;

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    internal static void Log(string msg)
    {
        try
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ToolsPanel");
            Directory.CreateDirectory(dir);
            File.AppendAllText(Path.Combine(dir, "launcher.log"),
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + msg + Environment.NewLine,
                new UTF8Encoding(false));
        }
        catch { }
    }

    [STAThread]
    private static void Main()
    {
        try { SetProcessDPIAware(); }
        catch { }

        // 已经有一份在跑就立刻退，不弹过场动画：
        // 面板自己也会抢同名锁（拿不到就退），这里先探一次是为了不让用户
        // 双击第二次时先看到一屏"正在启动"、几十秒后才发现什么都没发生。
        try
        {
            bool free;
            using (var probe = new Mutex(false, "Local\\ToolsPanelSingleInstance"))
            {
                free = probe.WaitOne(0);
                if (free) probe.ReleaseMutex();
            }
            if (!free)
            {
                Log("another instance is running, exit");
                return;
            }
        }
        catch (Exception ex) { Log("mutex probe failed " + ex.Message); }

        // 事件名带进程号：上一次实例遗留的“已就绪”事件会让新窗口刚出来就把动画关掉
        string readyName = "Local\\ToolsPanelReady_" + Process.GetCurrentProcess().Id;
        EventWaitHandle ready = null;
        try { ready = new EventWaitHandle(false, EventResetMode.ManualReset, readyName); }
        catch (Exception ex) { Log("ready event failed " + ex.Message); }
        try { Environment.SetEnvironmentVariable("TOOLSPANEL_READY", readyName); }
        catch { }

        // ---- 先起 PowerShell，再显示动画：这一步只有几十毫秒，不会挡住窗口 ----
        try
        {
            Thread t = new Thread(LaunchPowerShell);
            t.IsBackground = true;
            t.Start();
        }
        catch (Exception ex) { Log("thread start failed " + ex.Message); }

        SplashForm splash = new SplashForm();

        Thread waiter = new Thread(() =>
        {
            try
            {
                int limit = 45000;
                int elapsed = 0;
                while (elapsed < limit)
                {
                    if (ready != null && ready.WaitOne(60)) { Log("ready signal after " + elapsed + "ms"); break; }
                    if (_ps != null && _ps.HasExited) { Log("powershell exited early"); break; }
                    elapsed += 60;
                }
                if (elapsed >= limit) Log("ready timeout");
            }
            catch (Exception ex) { Log("waiter " + ex.Message); }
            try { splash.BeginInvoke((Action)(() => splash.CloseSplash())); }
            catch { }
        });
        waiter.IsBackground = true;
        waiter.Start();

        Application.Run(splash);
    }

    private static void LaunchPowerShell()
    {
        try
        {
            string exe = Assembly.GetExecutingAssembly().Location;
            string exeDir = Path.GetDirectoryName(exe);

            byte[] embed = ReadResource();
            string runDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "ToolsPanel", "runtime");
            Directory.CreateDirectory(runDir);
            string scriptPath = Path.Combine(runDir, "panel.ps1");

            // 只有内嵌脚本变了才重写，避免每次启动都动磁盘
            if (!Same(scriptPath, embed))
            {
                File.WriteAllBytes(scriptPath, embed);
                Log("script refreshed -> " + scriptPath);
            }

            // 配置跟着 exe 走：用户在 exe 旁边编辑 config.json
            Environment.SetEnvironmentVariable("TOOLSPANEL_HOME", exeDir);
            Environment.SetEnvironmentVariable("TOOLSPANEL_EXE", exe);

            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
                @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(psi.FileName)) psi.FileName = "powershell.exe";
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + scriptPath + "\"";
            psi.WorkingDirectory = exeDir;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            _ps = Process.Start(psi);
            Log("started pid=" + (_ps == null ? 0 : _ps.Id) + "  t=" + (DateTime.Now - StartAt).TotalMilliseconds.ToString("0") + "ms");
        }
        catch (Exception ex)
        {
            Log("FATAL " + ex);
        }
    }

    private static byte[] ReadResource()
    {
        Assembly asm = Assembly.GetExecutingAssembly();
        using (Stream s = asm.GetManifestResourceStream(ScriptResource))
        {
            if (s == null) throw new InvalidOperationException("内嵌脚本缺失: " + ScriptResource);
            using (MemoryStream ms = new MemoryStream())
            {
                s.CopyTo(ms);
                return ms.ToArray();
            }
        }
    }

    private static bool Same(string path, byte[] data)
    {
        try
        {
            if (!File.Exists(path)) return false;
            FileInfo fi = new FileInfo(path);
            if (fi.Length != data.Length) return false;
            byte[] have = File.ReadAllBytes(path);
            for (int i = 0; i < have.Length; i++) if (have[i] != data[i]) return false;
            return true;
        }
        catch { return false; }
    }
}

/// <summary>
/// 启动动画。只用 GDI+ 自绘，不加载 WPF，所以从双击到看见它约 0.1 秒。
/// </summary>
internal sealed class SplashForm : Form
{
    private readonly System.Windows.Forms.Timer _timer;
    private readonly int _started;
    private float _phase;
    private bool _closing;

    private static readonly Color Bg = Color.FromArgb(19, 19, 23);
    private static readonly Color Line = Color.FromArgb(42, 42, 54);
    private static readonly Color TextMain = Color.FromArgb(221, 221, 230);
    private static readonly Color TextMuted = Color.FromArgb(123, 123, 138);
    private static readonly Color TextFaint = Color.FromArgb(67, 67, 79);
    private static readonly Color Track = Color.FromArgb(36, 36, 48);
    private static readonly Color Accent = Color.FromArgb(76, 141, 255);
    private static readonly Color[] Tiles =
    {
        Color.FromArgb(76, 141, 255),
        Color.FromArgb(140, 107, 255),
        Color.FromArgb(255, 138, 61),
        Color.FromArgb(47, 212, 160)
    };

    public SplashForm()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                 ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        BackColor = Bg;
        ClientSize = new Size(440, 178);

        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        Location = new Point(wa.Left + (wa.Width - Width) / 2, wa.Top + (wa.Height - Height) / 2);

        using (GraphicsPath p = Round(new RectangleF(0, 0, Width, Height), 18f))
            Region = new Region(p);

        _started = Environment.TickCount;
        _timer = new System.Windows.Forms.Timer();
        _timer.Interval = 16;
        _timer.Tick += (s, e) =>
        {
            _phase += 0.010f;
            if (_phase > 1f) _phase -= 1f;
            Invalidate();
        };
        _timer.Start();
    }

    public void CloseSplash()
    {
        if (_closing) return;
        _closing = true;
        Launcher.Log("splash closing at " + (Environment.TickCount - _started) + "ms");
        try { _timer.Stop(); } catch { }
        // 直接 Close 会"啪"一下消失；200ms 淡出更顺，也盖住面板最后一帧的抖动
        System.Windows.Forms.Timer fade = new System.Windows.Forms.Timer();
        fade.Interval = 16;
        int t0 = Environment.TickCount;
        fade.Tick += (s, e) =>
        {
            double p = (Environment.TickCount - t0) / 200.0;
            if (p >= 1.0)
            {
                fade.Stop();
                fade.Dispose();
                try { Close(); } catch { }
                return;
            }
            try { Opacity = 1.0 - p; } catch { }
        };
        try { fade.Start(); }
        catch { try { Close(); } catch { } }
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        // 高 DPI 下按字体缩放会把窗口撑大，构造时算出来的尺寸和位置就都不准了，
        // 这里按实际尺寸重新居中和切圆角
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        Location = new Point(wa.Left + (wa.Width - Width) / 2, wa.Top + (wa.Height - Height) / 2);
        float rad = 18f * (Width / 440f);
        using (GraphicsPath p = Round(new RectangleF(0, 0, Width, Height), rad))
            Region = new Region(p);
        Launcher.Log("splash shown at " + (Environment.TickCount - _started) + "ms  size=" + Width + "x" + Height);
    }

    private static GraphicsPath Round(RectangleF r, float rad)
    {
        GraphicsPath p = new GraphicsPath();
        float d = rad * 2f;
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
        g.Clear(Color.Transparent);

        RectangleF outer = new RectangleF(0.5f, 0.5f, Width - 1.5f, Height - 1.5f);
        using (GraphicsPath path = Round(outer, 18f))
        {
            using (SolidBrush b = new SolidBrush(Bg)) g.FillPath(b, path);
            using (Pen pen = new Pen(Line, 1f)) g.DrawPath(pen, path);
        }

        // 2x2 磁贴，呼吸式缩放，每块错开相位
        int cell = 26, gap = 6, lx = 30, ly = 52;
        for (int i = 0; i < 4; i++)
        {
            double ang = _phase * Math.PI * 2 + i * 0.8;
            float scale = 1f + 0.07f * (float)Math.Sin(ang);
            float size = cell * scale;
            float cx = lx + (i % 2) * (cell + gap) + (cell - size) / 2f;
            float cy = ly + (i / 2) * (cell + gap) + (cell - size) / 2f;
            using (GraphicsPath tp = Round(new RectangleF(cx, cy, size, size), 7f))
            using (SolidBrush b = new SolidBrush(Tiles[i]))
                g.FillPath(b, tp);
        }

        int elapsed = Environment.TickCount - _started;
        string stage = elapsed < 1500 ? "正在启动运行环境" : (elapsed < 4000 ? "正在构建界面" : "正在加载图标");

        using (Font f = new Font("Microsoft YaHei UI", 22f, FontStyle.Regular, GraphicsUnit.Pixel))
        using (SolidBrush b = new SolidBrush(TextMain))
            g.DrawString("工具面板", f, b, 112f, 56f);

        using (Font f = new Font("Microsoft YaHei UI", 13f, FontStyle.Regular, GraphicsUnit.Pixel))
        using (SolidBrush b = new SolidBrush(TextMuted))
            g.DrawString(stage + "…", f, b, 113f, 88f);

        // 底部跑马灯进度条
        RectangleF track = new RectangleF(30f, 138f, Width - 60f, 4f);
        using (GraphicsPath tp = Round(track, 2f))
        using (SolidBrush b = new SolidBrush(Track))
            g.FillPath(b, tp);

        float blockW = track.Width * 0.30f;
        float x = track.X + (_phase * (track.Width + blockW)) - blockW;
        float left = Math.Max(track.X, x);
        float right = Math.Min(track.Right, x + blockW);
        if (right > left)
        {
            using (GraphicsPath bp = Round(new RectangleF(left, track.Y, right - left, track.Height), 2f))
            {
                using (LinearGradientBrush lb = new LinearGradientBrush(
                    new RectangleF(track.X, track.Y, track.Width, track.Height),
                    Color.FromArgb(90, Accent), Accent, 0f))
                    g.FillPath(lb, bp);
            }
        }

        using (Font f = new Font("Microsoft YaHei UI", 11f, FontStyle.Regular, GraphicsUnit.Pixel))
        using (SolidBrush b = new SolidBrush(TextFaint))
        {
            string v = "v" + Assembly.GetExecutingAssembly().GetName().Version.ToString(3);
            SizeF sz = g.MeasureString(v, f);
            g.DrawString(v, f, b, Width - 30f - sz.Width, 156f);
        }
    }
}