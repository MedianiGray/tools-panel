using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;

[assembly: AssemblyTitle("工具面板")]
[assembly: AssemblyProduct("ToolsPanel")]
[assembly: AssemblyDescription("零常驻的磁贴式工具启动器")]
[assembly: AssemblyCompany("MedianiGray")]
[assembly: AssemblyCopyright("MIT (c) 2026 MedianiGray")]
[assembly: AssemblyVersion("1.2.0.0")]
[assembly: AssemblyFileVersion("1.2.0.0")]

internal static class Launcher
{
    private const string ScriptResource = "panel.ps1";

    private static void Log(string msg)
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
            Process p = Process.Start(psi);
            Log("started pid=" + (p == null ? 0 : p.Id));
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