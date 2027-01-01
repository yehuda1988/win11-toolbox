using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace Win11Toolbox
{
    internal static class Program
    {
        private const string ScriptResource = "Win11Toolbox.ps1";
        private const string HtmlResource = "ui.index.html";
        private const string AppTitle = "Windows 11 Toolbox";
        private static string dataDir = string.Empty;
        private static string logPath = string.Empty;
        private static Form mainForm;

        [STAThread]
        private static void Main(string[] args)
        {
            try { Application.EnableVisualStyles(); } catch { }
            try { Application.SetCompatibleTextRenderingDefault(false); } catch { }

            dataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Win11Toolbox");
            try { Directory.CreateDirectory(dataDir); } catch { }
            logPath = Path.Combine(dataDir, "launcher.log");
            Log("start " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " args=" + string.Join(" ", args));

            AppDomain.CurrentDomain.UnhandledException += delegate (object s, UnhandledExceptionEventArgs e) { Log("unhandled: " + e.ExceptionObject); };
            Application.ThreadException += delegate (object s, ThreadExceptionEventArgs e) { Log("thread: " + e.Exception); };

            bool reportMode = false;
            for (int i = 0; i < args.Length; i++)
            {
                string a = (args[i] ?? "").Trim().TrimStart('-', '/').ToLowerInvariant();
                if (a == "report" || a == "cli") { reportMode = true; }
            }

            string script, html;
            try { script = LoadLocalOrEmbedded("Win11Toolbox.ps1", ScriptResource); html = LoadLocalOrEmbedded(Path.Combine("ui", "index.html"), HtmlResource); }
            catch (Exception ex) { Fatal("The internal files of the tool are missing or damaged.", ex); return; }

            string outDir = Path.Combine(dataDir, "Reports");
            try { Directory.CreateDirectory(outDir); } catch { }
            Environment.SetEnvironmentVariable("WIN11TOOLBOX_OUTDIR", outDir);
            Environment.SetEnvironmentVariable("WIN11TOOLBOX_VERSION", AppVersion());
            if (reportMode) { Environment.SetEnvironmentVariable("WIN11TOOLBOX_MODE", "cli"); }

            if (reportMode)
            {
                // Report mode writes the HTML and exits. Running the script with the cli flag set
                // is what does that; the old path fell through to RunLegacy, which cleared the
                // flag and opened the legacy window instead.
                try { RunScript(script); return; }
                catch (Exception ex) { Log("report mode failed: " + ex); Fatal("The report could not be written.", ex); return; }
            }

            if (!reportMode)
            {
                try { EnsureWebViewLibs(); } catch (Exception ex) { Log("lib extract failed: " + ex); }
                try { RunWeb(script, html); return; }
                catch (Exception ex) { Log("web ui failed: " + ex); }
            }

            try { RunLegacy(script); return; }
            catch (Exception ex) { Log("legacy ui failed: " + ex); }
            Fatal("The interface could not be started on this machine.", null);
        }

        private static string LoadText(string name)
        {
            Assembly asm = Assembly.GetExecutingAssembly();
            using (Stream s = asm.GetManifestResourceStream(name))
            {
                if (s == null) { throw new InvalidOperationException("missing resource: " + name); }
                using (StreamReader r = new StreamReader(s, new UTF8Encoding(false), true)) { return r.ReadToEnd(); }
            }
        }

        private static bool DevMode()
        {
            string v = Environment.GetEnvironmentVariable("WIN11TOOLBOX_DEV");
            return !string.IsNullOrEmpty(v) && v != "0";
        }

        private static string LoadLocalOrEmbedded(string relativePath, string resourceName)
        {
            // Files next to the exe are only honoured in explicit dev mode, so a stray
            // Win11Toolbox.ps1 dropped beside the exe can never replace the embedded script.
            if (!DevMode()) { return LoadText(resourceName); }
            try
            {
                string p = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, relativePath);
                if (File.Exists(p))
                {
                    string text = File.ReadAllText(p, new UTF8Encoding(false));
                    if (!string.IsNullOrWhiteSpace(text))
                    {
                        Log("using local file: " + p);
                        return text;
                    }
                }
            }
            catch (Exception ex) { Log("local file failed (" + relativePath + "): " + ex.Message); }
            return LoadText(resourceName);
        }

        private static void HookLibDir(string dir)
        {
            try { SetDllDirectory(dir); } catch { }
            AppDomain.CurrentDomain.AssemblyResolve += delegate (object sender, ResolveEventArgs e)
            {
                try
                {
                    string simple = new AssemblyName(e.Name).Name + ".dll";
                    string p = Path.Combine(dir, simple);
                    if (File.Exists(p)) { return Assembly.LoadFrom(p); }
                }
                catch { }
                return null;
            };
        }

        private static string EnsureWebViewLibs()
        {
            string sideLib = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "lib");
            if (!DevMode()) { sideLib = string.Empty; }
            if (!string.IsNullOrEmpty(sideLib) && Directory.Exists(sideLib) && File.Exists(Path.Combine(sideLib, "Microsoft.Web.WebView2.Core.dll")))
            {
                Log("using side-by-side lib: " + sideLib);
                string sideLoader = Path.Combine(sideLib, "WebView2Loader.dll");
                if (!File.Exists(sideLoader))
                {
                    try
                    {
                        string want = "WebView2Loader.x64.dll";
                        if (!Environment.Is64BitProcess) { want = "WebView2Loader.x86.dll"; }
                        else if (Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") == "ARM64") { want = "WebView2Loader.arm64.dll"; }
                        using (Stream s2 = Assembly.GetExecutingAssembly().GetManifestResourceStream("lib." + want))
                        {
                            if (s2 != null) { using (FileStream fs2 = File.Create(sideLoader)) { s2.CopyTo(fs2); } }
                        }
                    }
                    catch (Exception ex) { Log("side loader extract failed: " + ex.Message); }
                }
                HookLibDir(sideLib);
                return sideLib;
            }

            string dir = Path.Combine(dataDir, "lib");
            Directory.CreateDirectory(dir);
            Assembly asm = Assembly.GetExecutingAssembly();
            string[] managed = { "Microsoft.Web.WebView2.Core.dll", "Microsoft.Web.WebView2.WinForms.dll" };
            foreach (string f in managed)
            {
                string target = Path.Combine(dir, f);
                if (!File.Exists(target) || new FileInfo(target).Length == 0)
                {
                    using (Stream s = asm.GetManifestResourceStream("lib." + f))
                    {
                        if (s == null) { throw new InvalidOperationException("missing lib: " + f); }
                        using (FileStream fs = File.Create(target)) { s.CopyTo(fs); }
                    }
                }
            }
            string loader = "WebView2Loader.x64.dll";
            if (!Environment.Is64BitProcess) { loader = "WebView2Loader.x86.dll"; }
            else if (Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") == "ARM64") { loader = "WebView2Loader.arm64.dll"; }
            string loaderPath = Path.Combine(dir, "WebView2Loader.dll");
            using (Stream s = asm.GetManifestResourceStream("lib." + loader))
            {
                if (s != null)
                {
                    using (FileStream fs = File.Create(loaderPath)) { s.CopyTo(fs); }
                }
            }
            HookLibDir(dir);
            return dir;
        }

        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        private static extern bool SetDllDirectory(string lpPathName);

        private static void Fatal(string message, Exception ex)
        {
            string text = message;
            if (ex != null) { text += "\r\n\r\n" + ex.Message; }
            text += "\r\n\r\nYou can also run Start.bat to open the window without the launcher.";
            text += "\r\nLog: " + logPath;
            Log("fatal: " + message + " " + (ex == null ? "" : ex.ToString()));
            try { MessageBox.Show(text, AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Error); } catch { }
        }

        private static void Log(string line)
        {
            try
            {
                if (string.IsNullOrEmpty(logPath)) { return; }
                File.AppendAllText(logPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + line + Environment.NewLine, new UTF8Encoding(true));
            }
            catch { }
        }

        private static void RunLegacy(string script)
        {
            // Reached after a WebView2 failure: the library flag must be cleared, otherwise the
            // script opens no window at all and the user is left with nothing.
            Environment.SetEnvironmentVariable("WIN11TOOLBOX_MODE", null);
            Log("starting legacy winforms ui (mode cleared)");
            RunScript(script);
        }

        private static string AppVersion()
        {
            // FileVersion carries the version.txt value. AssemblyVersion stays at 2.0.0.0 so the
            // binding identity does not move on every release, so it cannot be the source here.
            try
            {
                Assembly asm = Assembly.GetExecutingAssembly();
                string fv = null;
                try { fv = System.Diagnostics.FileVersionInfo.GetVersionInfo(asm.Location).FileVersion; } catch { }
                if (string.IsNullOrEmpty(fv))
                {
                    object[] attrs = asm.GetCustomAttributes(typeof(AssemblyFileVersionAttribute), false);
                    if (attrs != null && attrs.Length > 0) { fv = ((AssemblyFileVersionAttribute)attrs[0]).Version; }
                }
                if (!string.IsNullOrEmpty(fv))
                {
                    string[] parts = fv.Split('.');
                    if (parts.Length >= 2) { return parts[0] + "." + parts[1]; }
                }
            }
            catch { }
            return string.Empty;
        }

        private static void RunScript(string script)
        {
            InitialSessionState iss = InitialSessionState.CreateDefault2();
            iss.ThreadOptions = PSThreadOptions.ReuseThread;
            iss.ApartmentState = ApartmentState.STA;
            using (Runspace rs = RunspaceFactory.CreateRunspace(iss))
            {
                rs.Open();
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddScript(script, false);
                    ps.Invoke();
                }
            }
        }

        private static void RunWeb(string script, string html)
        {
            // Library mode: the script only defines functions and opens no WinForms window.
            // Without this flag two windows open (old and new) and the worker blocks inside ShowDialog.
            Environment.SetEnvironmentVariable("WIN11TOOLBOX_MODE", "lib");
            Log("mode=lib (script will only define functions)");

            mainForm = new Form();
            mainForm.Text = AppTitle + "  |  read-only";
            mainForm.Width = 1280;
            mainForm.Height = 820;
            mainForm.MinimumSize = new Size(900, 600);
            mainForm.StartPosition = FormStartPosition.CenterScreen;
            mainForm.RightToLeft = RightToLeft.Yes;
            mainForm.RightToLeftLayout = true;
            mainForm.BackColor = Color.FromArgb(13, 17, 23);
            mainForm.ShowIcon = false;

            WebView2 web = new WebView2();
            web.Dock = DockStyle.Fill;
            web.DefaultBackgroundColor = Color.FromArgb(13, 17, 23);
            mainForm.Controls.Add(web);

            // Splash layer above the browser: the window appears at once with text and the UI is
            // revealed once it has painted. The browser stays visible underneath so WebView2 initialises.
            Label splash = new Label();
            splash.Dock = DockStyle.Fill;
            splash.BackColor = Color.FromArgb(13, 17, 23);
            splash.ForeColor = Color.FromArgb(160, 175, 195);
            splash.TextAlign = ContentAlignment.MiddleCenter;
            splash.Font = new Font("Segoe UI", 11f);
            splash.Text = "Loading the interface...";
            mainForm.Controls.Add(splash);
            splash.BringToFront();

            PsWorker worker = new PsWorker(script, mainForm);
            bool started = false;
            bool sentData = false;

            mainForm.Shown += async delegate
            {
                try
                {
                    string profile = Path.Combine(dataDir, "wv2");
                    Directory.CreateDirectory(profile);
                    CoreWebView2Environment env = await CoreWebView2Environment.CreateAsync(null, profile);
                    await web.EnsureCoreWebView2Async(env);

                    try { Log("webview2 runtime " + web.CoreWebView2.Environment.BrowserVersionString); } catch { }
                    web.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
                    web.CoreWebView2.Settings.IsStatusBarEnabled = false;
                    web.CoreWebView2.Settings.AreDevToolsEnabled = false;
                    web.CoreWebView2.Settings.IsZoomControlEnabled = false;

                    web.CoreWebView2.WebMessageReceived += delegate (object s2, CoreWebView2WebMessageReceivedEventArgs e2)
                    {
                        OnWebMessage(worker, web, e2);
                    };
                    web.CoreWebView2.NavigationCompleted += delegate
                    {
                        if (splash != null) { splash.Visible = false; }
                        Log("ui painted");
                        if (sentData) { return; }
                        sentData = true;
                        StartCollection(worker, web);
                    };

                    web.CoreWebView2.NavigateToString(html);
                    worker.Start();
                    started = true;
                    Log("web ui started");
                }
                catch (Exception ex)
                {
                    Log("webview init failed: " + ex);
                    try { mainForm.Close(); } catch { }
                }
            };

            mainForm.ShowDialog();
            worker.Stop();
            if (!started) { throw new InvalidOperationException("webview2 unavailable"); }
        }

        // Each stage is pushed to the UI as soon as it is ready, so the cards fill in progressively.
        private static void StartCollection(PsWorker worker, WebView2 web)
        {
            worker.Enqueue("Start-Collect", null);
            string[] stages = new string[] { "system", "boot", "events", "storage", "hardware", "cooling", "network", "apps" };
            for (int i = 0; i < stages.Length; i++)
            {
                string stage = stages[i];
                bool last = (i == stages.Length - 1);
                string ps = "Collect-Stage " + stage + "; Build-ModelJson" + (last ? " -Ready" : "");
                worker.Enqueue(ps, delegate (string json)
                {
                    Log("model sent (" + stage + ") " + (json == null ? 0 : json.Length) + " chars");
                    SendJson(web, "data", "model", json);
                });
            }
        }

        private static void OnWebMessage(PsWorker worker, WebView2 web, CoreWebView2WebMessageReceivedEventArgs e)
        {
            string raw = "";
            try { raw = e.WebMessageAsJson ?? ""; } catch { }
            Log("msg " + raw);
            if (raw.IndexOf("\"live\"", StringComparison.Ordinal) >= 0)
            {
                worker.Enqueue("Build-LiveJson", delegate (string json) { SendJson(web, "live", "live", json); });
            }
            else if (raw.IndexOf("\"refresh\"", StringComparison.Ordinal) >= 0)
            {
                SendText(web, "busy", "text", "Scanning again...");
                StartCollection(worker, web);
            }
            else if (raw.IndexOf("\"report\"", StringComparison.Ordinal) >= 0)
            {
                SendText(web, "busy", "text", "Building the report...");
                worker.Enqueue("Save-Report", delegate (string path)
                {
                    try
                    {
                        string p = (path ?? "").Trim().Trim('"');
                        if (p.Length > 0 && File.Exists(p)) { Process.Start(p); SendText(web, "busy", "text", "The report opened in your browser"); }
                        else { SendText(web, "error", "text", "The report could not be written"); }
                    }
                    catch (Exception ex) { Log("open report: " + ex); }
                });
            }
            else if (raw.IndexOf("\"speedtest\"", StringComparison.Ordinal) >= 0)
            {
                SendText(web, "busy", "text", "Running the speed test...");
                worker.Enqueue("Invoke-SpeedTestJson", delegate (string json) { SendJson(web, "speed", "speed", json); });
            }
            else if (raw.IndexOf("\"reach\"", StringComparison.Ordinal) >= 0)
            {
                string hosts = "";
                System.Text.RegularExpressions.Match m = System.Text.RegularExpressions.Regex.Match(raw, "\"hosts\"\\s*:\\s*\"([a-z,]*)\"");
                if (m.Success) { hosts = m.Groups[1].Value; }
                SendText(web, "busy", "text", "Checking reachability...");
                worker.Enqueue("Invoke-ReachJson -Hosts '" + hosts + "'", delegate (string json) { SendJson(web, "reach", "reach", json); });
            }
            else if (raw.IndexOf("\"route\"", StringComparison.Ordinal) >= 0)
            {
                SendText(web, "busy", "text", "Checking the route...");
                worker.Enqueue("Get-RouteJson", delegate (string json) { SendJson(web, "route", "route", json); });
            }
        }

        private static void SendJson(WebView2 web, string type, string key, string json)
        {
            try
            {
                string payload = "{\"type\":\"" + type + "\",\"" + key + "\":" + (string.IsNullOrEmpty(json) ? "null" : json) + "}";
                web.CoreWebView2.PostWebMessageAsJson(payload);
            }
            catch (Exception ex) { Log("send json: " + ex); }
        }

        private static void SendText(WebView2 web, string type, string key, string text)
        {
            try
            {
                string payload = "{\"type\":\"" + type + "\",\"" + key + "\":\"" + (text ?? "").Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"}";
                web.CoreWebView2.PostWebMessageAsJson(payload);
            }
            catch (Exception ex) { Log("send text: " + ex); }
        }
    }

    internal sealed class PsWorker
    {
        private readonly BlockingCollection<Action<Runspace>> queue = new BlockingCollection<Action<Runspace>>();
        private readonly string script;
        private readonly Control ui;
        private readonly Thread thread;
        private volatile bool running;

        public PsWorker(string script, Control ui)
        {
            this.script = script;
            this.ui = ui;
            thread = new Thread(Loop);
            thread.IsBackground = true;
            thread.SetApartmentState(ApartmentState.STA);
        }

        public void Start() { running = true; thread.Start(); }

        public void Stop()
        {
            running = false;
            try { queue.CompleteAdding(); } catch { }
        }

        public void Enqueue(string ps, Action<string> onResult)
        {
            if (!running) { return; }
            if (queue.Count > 12)
            {
                Log("job dropped, queue full: " + (ps.Length > 60 ? ps.Substring(0, 60) : ps));
                return;
            }
            try
            {
                queue.Add(delegate (Runspace rs)
                {
                    Log("job start: " + (ps.Length > 80 ? ps.Substring(0, 80) : ps));
                    string result = RunOnce(rs, ps);
                    Log("job done: " + (result == null ? 0 : result.Length) + " chars");
                    if (onResult != null && ui != null)
                    {
                        try { ui.BeginInvoke(new Action(delegate { try { onResult(result); } catch { } })); } catch { }
                    }
                });
            }
            catch { }
        }

        private void Loop()
        {
            Runspace rs = null;
            try
            {
                rs = RunspaceFactory.CreateRunspace();
                rs.Open();
                Log("ps init: running script in mode=" + (Environment.GetEnvironmentVariable("WIN11TOOLBOX_MODE") ?? ""));
                string init = RunOnce(rs, script);
                Log("ps init done: " + (init == null ? 0 : init.Length) + " chars");
                if (!string.IsNullOrEmpty(init)) { Log("init output: " + init); }
            }
            catch (Exception ex) { Log("ps init failed: " + ex); }

            foreach (Action<Runspace> job in queue.GetConsumingEnumerable())
            {
                if (!running) { break; }
                try { job(rs); } catch (Exception ex) { Log("ps job failed: " + ex); }
            }
            try { if (rs != null) { rs.Close(); } } catch { }
        }

        private static string RunOnce(Runspace rs, string ps)
        {
            if (rs == null) { return ""; }
            using (PowerShell shell = PowerShell.Create())
            {
                shell.Runspace = rs;
                shell.AddScript(ps, false);
                var output = shell.Invoke();
                if (shell.Streams != null && shell.Streams.Error != null && shell.Streams.Error.Count > 0)
                {
                    foreach (var err in shell.Streams.Error) { Log("ps error: " + err); }
                }
                string last = "";
                foreach (var o in output)
                {
                    if (o == null) { continue; }
                    string s = o.BaseObject as string;
                    if (s == null) { s = o.ToString(); }
                    if (!string.IsNullOrEmpty(s)) { last = s; }
                }
                return last;
            }
        }

        private static void Log(string line)
        {
            try
            {
                string p = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Win11Toolbox", "launcher.log");
                File.AppendAllText(p, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + line + Environment.NewLine, new UTF8Encoding(true));
            }
            catch { }
        }
    }
}
