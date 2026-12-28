// ClaudePet for Windows: a small panel that floats over your other windows, never takes the keyboard from the chat
// you're typing in, and lets you answer every chat's permission requests without switching to it.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Microsoft.Win32;

namespace ClaudePet;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        if (args.Contains("--hook")) { Gate.RunHook(); return 0; }
        if (args.Contains("--check")) return Checks.Run();
        if (args.Contains("--dump")) { Dump(); return 0; }
        int snap = Array.IndexOf(args, "--snap");
        if (snap >= 0 && snap + 1 < args.Length) { Snap.Render(args[snap + 1], args.Contains("--mini")); return 0; }

        using var single = new Mutex(true, @"Local\ClaudePet", out bool first);
        if (!first) return 0; // already running

        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        app.DispatcherUnhandledException += (_, e) => { Log(e.Exception); e.Handled = true; };
        var prefs = Prefs.Load();
        var store = new Store();
        var panel = new SidePanel(store, prefs);
        Login.Sync(prefs.OpenAtLogin);
        panel.Problem = HookSetup(prefs.AnswerHere);
        Gate.Serve(Gate.PipeName, (o, pipe) => app.Dispatcher.InvokeAsync(() => store.Hold(o, pipe)));
        store.Start();
        app.Run();
        return 0;
    }

    /// Adds ClaudePet's hook to Claude's settings (or takes it out). Returns a problem to show, or null.
    public static string? HookSetup(bool on) => Hooks.Sync(on, Paths.SettingsFile, Environment.ProcessPath ?? "");

    static void Log(Exception e)
    {
        try
        {
            var dir = Path.Combine(Paths.AppData, "ClaudePet");
            Directory.CreateDirectory(dir);
            File.AppendAllText(Path.Combine(dir, "errors.log"), $"{DateTime.Now:u} {e}\n");
        }
        catch { }
    }

    static void Dump()
    {
        using var w = new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true };
        foreach (var s in new Engine().Snapshot())
        {
            w.WriteLine($"[{s.Status}{(s.WaitingFor != null ? ": " + s.WaitingFor : "")}] {s.Name} — {s.Folder}  host={s.Host ?? "-"}");
            foreach (var t in s.Pending) w.WriteLine($"    pending  {t.Name}: {t.Detail}");
            if (s.Activity is Tool a) w.WriteLine($"    activity {a.Name}: {a.Detail}");
            if (s.Skills.Count > 0) w.WriteLine("    skills   " + string.Join(", ", s.Skills));
        }
        w.WriteLine($"{Core.LoadSkills().Count} skills installed");
        w.WriteLine("connectors: " + string.Join(", ", Core.LoadConnectors()));
        var settings = Json.Read(Paths.SettingsFile) as JsonObject ?? new JsonObject();
        w.WriteLine("hook: " + (Hooks.With(settings, Environment.ProcessPath ?? "", true) == null ? "installed" : "not installed"));
    }
}

/// Your choices: kept in %APPDATA%\ClaudePet\prefs.json.
sealed class Prefs
{
    static string FilePath => Path.Combine(Paths.AppData, "ClaudePet", "prefs.json");
    public bool Mini, OpenAtLogin = true, AnswerHere = true;
    public double? Right, Top; // the top-right corner where you dropped the panel; null = the screen's corner

    public static Prefs Load()
    {
        var p = new Prefs();
        if (Json.Read(FilePath) is JsonObject o)
        {
            p.Mini = Json.True(o["mini"]);
            p.OpenAtLogin = o["openAtLogin"] == null || Json.True(o["openAtLogin"]);
            p.AnswerHere = o["answerHere"] == null || Json.True(o["answerHere"]);
            p.Right = Json.Num(o["right"]);
            p.Top = Json.Num(o["top"]);
        }
        return p;
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
            var o = new JsonObject { ["mini"] = Mini, ["openAtLogin"] = OpenAtLogin, ["answerHere"] = AnswerHere, ["right"] = Right, ["top"] = Top };
            File.WriteAllText(FilePath, o.ToJsonString());
        }
        catch { }
    }
}

/// Starts ClaudePet when you sign in to Windows, unless you switched it off in the panel's menu.
static class Login
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";

    public static void Sync(bool on)
    {
        try
        {
            using var k = Registry.CurrentUser.CreateSubKey(RunKey);
            var cmd = $"\"{Environment.ProcessPath}\"";
            if (on && k.GetValue("ClaudePet") as string != cmd) k.SetValue("ClaudePet", cmd);
            if (!on && k.GetValue("ClaudePet") != null) k.DeleteValue("ClaudePet");
        }
        catch { }
    }
}

static class Win
{
    public const int GWL_EXSTYLE = -20, WS_EX_NOACTIVATE = 0x08000000, WS_EX_TOOLWINDOW = 0x80;

    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int index);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int index, int value);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint count, INPUT[] inputs, int size);

    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    struct INPUT { public uint type; public InputUnion u; }

    [StructLayout(LayoutKind.Explicit)]
    struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }

    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }

    /// Types text into whatever has the keyboard, as if you typed it.
    public static void Type(string text)
    {
        const uint KEYBOARD = 1, UNICODE = 0x0004, KEYUP = 0x0002;
        var keys = new List<INPUT>();
        foreach (char ch in text)
            foreach (var flags in new[] { UNICODE, UNICODE | KEYUP })
                keys.Add(new INPUT { type = KEYBOARD, u = new InputUnion { ki = new KEYBDINPUT { wScan = ch, dwFlags = flags } } });
        SendInput((uint)keys.Count, keys.ToArray(), Marshal.SizeOf<INPUT>());
    }
}

static class ClaudeApp
{
    static Process? Desktop() => Process.GetProcessesByName("claude").FirstOrDefault(p => p.MainWindowHandle != IntPtr.Zero);

    /// The Claude app has a window open (Claude Code in a terminal has none).
    public static bool Running => Desktop() != null;

    static bool IsFront()
    {
        var h = Win.GetForegroundWindow();
        if (h == IntPtr.Zero) return false;
        Win.GetWindowThreadProcessId(h, out var pid);
        try
        {
            using var p = Process.GetProcessById((int)pid);
            return p.ProcessName.Equals("claude", StringComparison.OrdinalIgnoreCase);
        }
        catch { return false; }
    }

    /// Types text into the chat you're in. From another app, Claude comes forward first so it lands in the chat.
    public static void Insert(string text)
    {
        if (IsFront()) { Win.Type(text); return; }
        var p = Desktop();
        if (p == null)
        {
            try { Clipboard.SetText(text); } catch { } // no Claude window: paste it yourself
            return;
        }
        var h = p.MainWindowHandle;
        if (Win.IsIconic(h)) Win.ShowWindow(h, 9 /* SW_RESTORE */);
        Win.SetForegroundWindow(h);
        Task.Delay(350).ContinueWith(_ => Win.Type(text));
    }

    public static void Open(Session? s)
    {
        // "continue" opens any chat by its id ("needs-input" only finds chats Claude itself counts as waiting)
        var url = s?.Host is string h ? $"claude://code/continue?session={Uri.EscapeDataString(h)}&source=dock_menu" : "claude://";
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch { }
    }
}

// MARK: - Store: chats, held requests and auto-allow (UI thread)

sealed class Store
{
    readonly Dispatcher ui = Dispatcher.CurrentDispatcher;
    readonly Engine engine = new();
    readonly Dictionary<int, NamedPipeServerStream> conns = new();
    readonly Dictionary<string, int> colorIndex = new();
    readonly Dictionary<int, HeldWatch> watches = new();
    readonly List<FileSystemWatcher> fileWatchers = new();
    bool polling, again;
    int nextHeld;

    public List<Session> Sessions = new();
    public List<SkillInfo> Skills = new();
    public List<string> Connectors = new();
    public readonly List<Held> HeldList = new(); // permission requests parked here for your Allow / Deny
    public readonly Dictionary<string, DateTime> Auto = new(); // chat → auto-allow until; memory only, gone on quit
    public readonly Dictionary<string, int> AutoCount = new();
    public event Action? Changed;

    void Fire() => Changed?.Invoke();

    public void Start()
    {
        Poll();
        Reload();
        WatchFiles();
        // The file watch catches every change at once; this also notices a chat whose process quit.
        Every(TimeSpan.FromSeconds(1), Poll);
        Every(TimeSpan.FromMinutes(1), Reload);
    }

    static void Every(TimeSpan interval, Action a)
    {
        var t = new DispatcherTimer { Interval = interval };
        t.Tick += (_, _) => a();
        t.Start();
    }

    void Reload() =>
        Task.Run(() => (Core.LoadSkills(), Core.LoadConnectors())).ContinueWith(t =>
        {
            if (t.IsCompletedSuccessfully) ui.InvokeAsync(() => { (Skills, Connectors) = t.Result; Fire(); });
        });

    /// Re-reads the chats the moment Claude writes a session file or a transcript line.
    void WatchFiles()
    {
        foreach (var (dir, deep) in new[] { (Path.Combine(Paths.ClaudeDir, "sessions"), false), (Path.Combine(Paths.ClaudeDir, "projects"), true) })
        {
            if (!Directory.Exists(dir)) continue;
            try
            {
                var w = new FileSystemWatcher(dir)
                {
                    IncludeSubdirectories = deep,
                    NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size,
                    InternalBufferSize = 64 * 1024,
                };
                w.Changed += (_, _) => ui.InvokeAsync(Poll);
                w.Created += (_, _) => ui.InvokeAsync(Poll);
                w.Deleted += (_, _) => ui.InvokeAsync(Poll);
                w.Renamed += (_, _) => ui.InvokeAsync(Poll);
                w.EnableRaisingEvents = true;
                fileWatchers.Add(w);
            }
            catch { }
        }
    }

    void Poll()
    {
        var now = DateTime.Now;
        foreach (var k in Auto.Where(kv => kv.Value <= now).Select(kv => kv.Key).ToList()) Auto.Remove(k);
        if (polling)
        {
            again = true;
            return;
        }
        polling = true;
        Task.Run(() => engine.Snapshot()).ContinueWith(t => ui.InvokeAsync(() =>
        {
            polling = false;
            if (t.IsCompletedSuccessfully) Sessions = t.Result;
            Settle();
            Fire();
            if (again) // catch up on what changed meanwhile, at most ten times a second
            {
                again = false;
                Task.Delay(100).ContinueWith(_ => ui.InvokeAsync(Poll));
            }
        }));
    }

    /// Drops held requests you already answered in the chat, so ClaudePet never shows a stale Allow / Deny.
    void Settle()
    {
        var now = DateTime.Now;
        foreach (var h in HeldList.ToList())
        {
            if (!watches.TryGetValue(h.Id, out var w)) watches[h.Id] = w = new HeldWatch();
            if (Core.SettledElsewhere(h, Sessions.FirstOrDefault(s => s.Sid == h.Sid), w, now)) Answer(h, null);
        }
        foreach (var id in watches.Keys.Where(id => HeldList.All(h => h.Id != id)).ToList()) watches.Remove(id);
    }

    public List<Ask> Asks()
    {
        var list = HeldList.Select(h =>
        {
            var s = Sessions.FirstOrDefault(x => x.Sid == h.Sid);
            return new Ask("h" + h.Id, h.Sid, s?.Name ?? Paths.LastPart(h.Cwd), h.Tool.Name, "wants to use " + h.Tool.Name, h.Tool.Detail, h, s);
        }).ToList();
        var ids = HeldList.Select(h => h.Sid).ToHashSet();
        foreach (var s in Sessions.Where(s => s.Status == "waiting" && !ids.Contains(s.Sid)))
        {
            var t = s.Pending.FirstOrDefault();
            list.Add(new Ask($"s{s.Id}|{t?.Id}", s.Sid, s.Name, t?.Name ?? "", Core.Reason(s), t?.Detail ?? "Open the chat to answer", null, s));
        }
        return list;
    }

    public void Hold(JsonObject o, NamedPipeServerStream pipe)
    {
        var sid = Json.Str(o["session_id"]) ?? "";
        if (sid.Length > 0 && Auto.TryGetValue(sid, out var until) && until > DateTime.Now)
        {
            AutoCount[sid] = AutoCount.GetValueOrDefault(sid) + 1;
            Task.Run(() => Gate.Reply(pipe, "allow"));
            Fire();
            return;
        }
        int id = ++nextHeld;
        var name = Json.Str(o["tool"]) ?? "Tool";
        var h = new Held(id, sid, Json.Str(o["cwd"]) ?? "", new Tool("held-" + id, Transcript.ShortName(name), Json.Str(o["detail"]) ?? ""),
                         DateTime.Now, Json.Str(o["brief"]) ?? "");
        conns[id] = pipe;
        HeldList.Add(h);
        // The hook going away (its timeout, or the turn was stopped) closes the pipe: drop the request.
        Gate.WaitForHangUp(pipe).ContinueWith(_ => ui.InvokeAsync(() => Answer(h, null)));
        System.Media.SystemSounds.Asterisk.Play(); // Claude's own alert is held back too, so make a sound
        Fire();
    }

    /// "allow", "deny", "pass" (show Claude's normal prompt), or null when the hook is already gone.
    public void Answer(Held h, string? reply)
    {
        if (!conns.Remove(h.Id, out var pipe)) return;
        HeldList.RemoveAll(x => x.Id == h.Id);
        if (reply != null) Task.Run(() => Gate.Reply(pipe, reply));
        else pipe.Dispose();
        Fire();
    }

    /// Auto-allow a chat's requests for a while (TimeSpan.MaxValue = until you stop it), or null to stop.
    /// Switching it on also allows what that chat is already waiting on here.
    public void SetAuto(string sid, TimeSpan? duration)
    {
        if (sid.Length == 0) return;
        if (duration is not TimeSpan d)
        {
            Auto.Remove(sid);
            Fire();
            return;
        }
        Auto[sid] = d == TimeSpan.MaxValue ? DateTime.MaxValue : DateTime.Now + d;
        AutoCount[sid] = 0;
        foreach (var h in HeldList.Where(h => h.Sid == sid).ToList())
        {
            Answer(h, "allow");
            AutoCount[sid]++;
        }
        Fire();
    }

    /// One colour per chat, kept for the app's run and not shared with another open chat.
    public string ColorFor(string sid)
    {
        if (colorIndex.TryGetValue(sid, out var i)) return Palette.Chats[i];
        var open = Sessions.Select(s => s.Sid).Concat(HeldList.Select(h => h.Sid)).ToHashSet();
        var taken = colorIndex.Where(kv => open.Contains(kv.Key)).Select(kv => kv.Value).ToHashSet();
        i = Enumerable.Range(0, Palette.Chats.Length).Where(n => !taken.Contains(n)).DefaultIfEmpty(colorIndex.Count % Palette.Chats.Length).First();
        colorIndex[sid] = i;
        return Palette.Chats[i];
    }
}

// MARK: - Small UI helpers

static class Ui
{
    public static readonly FontFamily Sans = new("Segoe UI Variable Text, Segoe UI");
    public static readonly FontFamily Mono = new("Cascadia Mono, Consolas");
    public static readonly FontFamily Icons = new("Segoe Fluent Icons, Segoe MDL2 Assets");

    public static Color C(string hex, double alpha = 1)
    {
        var (r, g, b) = Palette.Rgb(hex);
        return Color.FromArgb((byte)Math.Round(alpha * 255), r, g, b);
    }

    public static SolidColorBrush B(string hex, double alpha = 1)
    {
        var b = new SolidColorBrush(C(hex, alpha));
        b.Freeze();
        return b;
    }

    public static TextBlock T(string text, double size, string color, FontWeight? weight = null, bool mono = false,
                              bool trim = false, bool wrap = false) => new()
    {
        Text = text,
        FontSize = size,
        Foreground = B(color),
        FontWeight = weight ?? FontWeights.Normal,
        FontFamily = mono ? Mono : Sans,
        TextTrimming = trim ? TextTrimming.CharacterEllipsis : TextTrimming.None,
        TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
        VerticalAlignment = VerticalAlignment.Center,
    };

    public static TextBlock Glyph(string glyph, double size, string color) => new()
    {
        Text = glyph,
        FontFamily = Icons,
        FontSize = size,
        Foreground = B(color),
        VerticalAlignment = VerticalAlignment.Center,
        HorizontalAlignment = HorizontalAlignment.Center,
    };

    public static FrameworkElement Label(string? glyph, string text, string color, double size = 12)
    {
        var p = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        if (glyph != null)
        {
            var g = Glyph(glyph, size - 2, color);
            g.Margin = new Thickness(0, 1, 5, 0);
            p.Children.Add(g);
        }
        p.Children.Add(T(text, size, color, FontWeights.SemiBold));
        return p;
    }

    public static Border Dot(string hex, double size = 8) => new()
    {
        Width = size,
        Height = size,
        CornerRadius = new CornerRadius(size / 2),
        Background = B(hex),
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(0, 0, 7, 0),
    };

    /// A flat button that presses in when clicked. It never takes the keyboard from other apps.
    public static Border Btn(FrameworkElement content, Brush fill, Action click, double radius = 13, Thickness? pad = null,
                             string? tip = null, double? width = null, bool center = true)
    {
        var scale = new ScaleTransform(1, 1);
        var b = new Border
        {
            Background = fill,
            CornerRadius = new CornerRadius(radius),
            Padding = pad ?? new Thickness(11, 5, 11, 6),
            Child = content,
            Cursor = Cursors.Hand,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = scale,
        };
        if (tip != null) b.ToolTip = tip;
        if (width is double w) b.Width = w;
        if (center) content.HorizontalAlignment = HorizontalAlignment.Center;
        b.MouseEnter += (_, _) => b.Opacity = 0.86;
        b.MouseLeave += (_, _) => b.Opacity = 1;
        b.MouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true;
            b.CaptureMouse();
            Press(scale, 0.95);
        };
        b.MouseLeftButtonUp += (_, e) =>
        {
            e.Handled = true;
            var p = e.GetPosition(b);
            bool over = p.X >= 0 && p.Y >= 0 && p.X <= b.ActualWidth && p.Y <= b.ActualHeight;
            b.ReleaseMouseCapture();
            Press(scale, 1);
            if (over) click();
        };
        return b;
    }

    static void Press(ScaleTransform s, double to)
    {
        var a = new DoubleAnimation(to, TimeSpan.FromMilliseconds(90));
        s.BeginAnimation(ScaleTransform.ScaleXProperty, a);
        s.BeginAnimation(ScaleTransform.ScaleYProperty, a);
    }

    public static MenuItem Item(string text, Action a)
    {
        var i = new MenuItem { Header = text };
        i.Click += (_, _) => a();
        return i;
    }

    public static MenuItem Toggle(string text, bool on, Action<bool> a)
    {
        var i = new MenuItem { Header = text, IsCheckable = true, IsChecked = on };
        i.Click += (_, _) => a(i.IsChecked);
        return i;
    }
}

static class Sprites
{
    static readonly Dictionary<string, BitmapSource> cache = new();

    public static BitmapSource Get(Mood mood, int f)
    {
        var rows = Pet.Sprite(mood, f);
        var key = string.Concat(rows);
        if (cache.TryGetValue(key, out var bmp)) return bmp;
        var px = new byte[13 * 11 * 4];
        for (int y = 0; y < 11; y++)
            for (int x = 0; x < 13; x++)
            {
                if (!Pet.Colors.TryGetValue(rows[y][x], out var hex)) continue;
                var (r, g, b) = Palette.Rgb(hex);
                int i = (y * 13 + x) * 4;
                px[i] = b;
                px[i + 1] = g;
                px[i + 2] = r;
                px[i + 3] = 255;
            }
        bmp = BitmapSource.Create(13, 11, 96, 96, PixelFormats.Bgra32, null, px, 13 * 4);
        bmp.Freeze();
        return cache[key] = bmp;
    }
}

// MARK: - The panel

sealed class SidePanel : Window
{
    const string Allow = "\uE8FB", Cancel = "\uE711", Clock = "\uE823", OpenIn = "\uE8A7", Minus = "\uE738";

    readonly Store store;
    readonly Prefs prefs;
    readonly Border card;
    readonly StackPanel stack = new();
    readonly ScrollViewer scroll;
    readonly List<(TextBlock Text, DateTime Since)> ages = new();
    Image? pet;
    string sig = "";
    HashSet<string> seen = new();
    int tab; // Chats, Skills, Connectors
    // Built once and never taken out of the window, so typing in the search box survives every refresh.
    readonly ContentControl headerHost = new(), problemHost = new(), asksHost = new(), tabsHost = new(), listHost = new();
    readonly Border searchBox;
    readonly TextBox search = new();
    readonly TextBlock searchHint = Ui.T("", 12, Palette.Muted);
    IntPtr hadKeyboard; // the window you were typing in before you clicked the search box
    bool shown, dragging;
    DateTime entered = DateTime.MinValue, happyUntil = DateTime.MinValue;
    int frame;
    DispatcherTimer? hideTimer;
    string? problem;
    public bool Animate = true;

    public string? Problem
    {
        get => problem;
        set { problem = value; Render(true); }
    }

    public SidePanel(Store store, Prefs prefs)
    {
        this.store = store;
        this.prefs = prefs;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        SizeToContent = SizeToContent.WidthAndHeight;
        Title = "ClaudePet";
        FontFamily = Ui.Sans;
        UseLayoutRounding = true;
        Opacity = 0;
        scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Hidden,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            MaxHeight = Math.Max(300, SystemParameters.WorkArea.Height - 150),
        };
        card = new Border
        {
            Width = 330,
            CornerRadius = new CornerRadius(16),
            Background = Ui.B(Palette.Base, 0.97),
            BorderBrush = Ui.B("#FFFFFF", 0.1),
            BorderThickness = new Thickness(1),
            Margin = new Thickness(12),
            Child = stack,
            Effect = new DropShadowEffect { BlurRadius = 24, ShadowDepth = 6, Direction = 270, Opacity = 0.45, Color = Colors.Black },
        };
        searchBox = SearchBox();
        stack.Children.Add(headerHost);
        stack.Children.Add(problemHost);
        stack.Children.Add(new Border { Height = 1, Background = Ui.B("#FFFFFF", 0.08) });
        stack.Children.Add(scroll);
        var body = new StackPanel { Margin = new Thickness(12, 12, 12, 4) };
        foreach (var e in new FrameworkElement[] { asksHost, tabsHost, searchBox, listHost }) body.Children.Add(e);
        foreach (var c in new[] { headerHost, problemHost, asksHost, tabsHost, listHost }) c.Focusable = c.IsTabStop = false;
        scroll.Content = body;
        // Clicks work, but the panel never becomes the active window, so your chat keeps the keyboard.
        // The one exception: you click the search box to type in it.
        SourceInitialized += (_, _) => NoActivate(true);
        Deactivated += (_, _) => NoActivate(true); // you clicked back into your chat
        SizeChanged += (_, _) => Place();
        store.Changed += () => Render();
        var t = new DispatcherTimer(DispatcherPriority.Render) { Interval = TimeSpan.FromMilliseconds(42) };
        t.Tick += (_, _) => Tick();
        t.Start();
    }

    public void Render(bool force = false)
    {
        var asks = store.Asks();
        var keys = asks.Select(a => a.Key).ToHashSet();
        var fresh = keys.Where(k => !seen.Contains(k)).ToHashSet();
        if (fresh.Count > 0) entered = DateTime.Now; // a new request: the pet walks in
        seen = keys;
        Visible(store.Sessions.Count > 0 || asks.Count > 0 || problem != null || ClaudeApp.Running); // there while Claude is open
        var s = Signature(asks);
        if (!force && s == sig) return;
        sig = s;
        Build(asks, Animate ? fresh : new HashSet<string>());
    }

    /// For the screenshot in the self-test: lay everything out without showing the window.
    public void Compose() => Build(store.Asks(), new HashSet<string>());

    string Signature(List<Ask> asks)
    {
        var sb = new System.Text.StringBuilder();
        sb.Append(prefs.Mini).Append('|').Append(tab).Append('|').Append(problem).Append('|');
        foreach (var a in asks) sb.Append(a.Key).Append(a.Chat).Append(a.Detail).Append(';');
        foreach (var s in store.Sessions)
            sb.Append(s.Sid).Append(s.Status).Append(s.Name).Append(s.Activity?.Name).Append(s.Activity?.Detail)
              .Append(string.Join(",", s.Skills)).Append(';');
        foreach (var kv in store.Auto) sb.Append(kv.Key).Append(kv.Value.Ticks).Append(store.AutoCount.GetValueOrDefault(kv.Key)).Append(';');
        sb.Append(store.Skills.Count).Append('|').Append(store.Connectors.Count);
        return sb.ToString();
    }

    // Shows while a chat is open; fades away a few seconds after the last one closes.
    void Visible(bool want)
    {
        if (want)
        {
            hideTimer?.Stop();
            hideTimer = null;
            Fade(true);
            return;
        }
        if (!shown || hideTimer != null) return;
        hideTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
        hideTimer.Tick += (_, _) =>
        {
            hideTimer?.Stop();
            hideTimer = null;
            if (store.Sessions.Count == 0 && store.Asks().Count == 0 && problem == null) Fade(false);
        };
        hideTimer.Start();
    }

    void Fade(bool on)
    {
        if (on == shown) return;
        shown = on;
        if (on) Show();
        var a = new DoubleAnimation(on ? 1 : 0, TimeSpan.FromMilliseconds(220));
        if (!on) a.Completed += (_, _) => { if (!shown) Hide(); };
        BeginAnimation(OpacityProperty, a);
    }

    /// Hangs from its top-right corner (where you dropped it, or the screen's corner), kept on screen.
    void Place()
    {
        if (dragging || ActualWidth <= 0) return;
        var wa = SystemParameters.WorkArea;
        double right = prefs.Right ?? wa.Right, top = prefs.Top ?? wa.Top;
        double vl = SystemParameters.VirtualScreenLeft, vt = SystemParameters.VirtualScreenTop;
        double vr = vl + SystemParameters.VirtualScreenWidth, vb = vt + SystemParameters.VirtualScreenHeight;
        Left = Math.Max(vl, Math.Min(right - ActualWidth, vr - ActualWidth));
        Top = Math.Max(vt, Math.Min(top, vb - ActualHeight));
    }

    /// Follows the mouse while you drag the header or the bubble and remembers where you let go.
    /// A press that doesn't move is a click.
    void BeginDrag(MouseButtonEventArgs e, FrameworkElement el, Action? click)
    {
        e.Handled = true;
        Win.GetCursorPos(out var p0);
        double left0 = Left, top0 = Top;
        bool moved = false;
        var m = PresentationSource.FromVisual(this)?.CompositionTarget?.TransformFromDevice ?? Matrix.Identity;

        void Move(object sender, MouseEventArgs ev)
        {
            Win.GetCursorPos(out var p);
            var d = m.Transform(new Vector(p.X - p0.X, p.Y - p0.Y));
            if (!moved && Math.Abs(d.X) + Math.Abs(d.Y) < 4) return;
            moved = true;
            dragging = true;
            Left = left0 + d.X;
            Top = top0 + d.Y;
        }
        void End(bool released)
        {
            el.MouseMove -= Move;
            el.MouseLeftButtonUp -= Up;
            el.LostMouseCapture -= Lost;
            dragging = false;
            if (moved)
            {
                prefs.Right = Left + ActualWidth;
                prefs.Top = Top;
                prefs.Save();
                Place();
            }
            else if (released) click?.Invoke();
        }
        void Up(object sender, MouseButtonEventArgs ev)
        {
            ev.Handled = true;
            el.LostMouseCapture -= Lost;
            el.ReleaseMouseCapture();
            End(true);
        }
        void Lost(object sender, MouseEventArgs ev) => End(false);

        el.MouseMove += Move;
        el.MouseLeftButtonUp += Up;
        el.LostMouseCapture += Lost;
        el.CaptureMouse();
    }

    void SetMini(bool on)
    {
        prefs.Mini = on;
        prefs.Save();
        Render(true);
    }

    ContextMenu Menu()
    {
        var m = new ContextMenu();
        m.Items.Add(Ui.Item(prefs.Mini ? "Open ClaudePet" : "Minimise", () => SetMini(!prefs.Mini)));
        m.Items.Add(Ui.Item("Move back to the corner", () =>
        {
            prefs.Right = null;
            prefs.Top = null;
            prefs.Save();
            Place();
        }));
        m.Items.Add(Ui.Toggle("Answer requests in ClaudePet", prefs.AnswerHere, on =>
        {
            prefs.AnswerHere = on;
            prefs.Save();
            Problem = Program.HookSetup(on);
        }));
        m.Items.Add(Ui.Toggle("Open at login", prefs.OpenAtLogin, on =>
        {
            prefs.OpenAtLogin = on;
            prefs.Save();
            Login.Sync(on);
        }));
        m.Items.Add(new Separator());
        m.Items.Add(Ui.Item("Quit ClaudePet", () => Application.Current.Shutdown()));
        return m;
    }

    void Build(List<Ask> asks, HashSet<string> fresh)
    {
        ages.Clear();
        if (prefs.Mini)
        {
            Content = Bubble(asks.Count);
            return;
        }
        var offset = scroll.VerticalOffset;
        headerHost.Content = Header(asks.Count);
        problemHost.Content = problem == null ? null : new Border
        {
            Background = Ui.B(Palette.RiskFill, 0.18),
            Padding = new Thickness(12, 8, 12, 8),
            Child = Ui.T(problem, 11.5, Palette.Risk, wrap: true),
        };
        asksHost.Content = asks.Count > 0 ? Section("Needs you", asks.Count, asks.Select(a => AskCard(a, fresh.Contains(a.Key)))) : null;
        var held = store.HeldList.Select(h => h.Sid).ToHashSet();
        var working = store.Sessions.Where(s => s.Status == "busy" && !held.Contains(s.Sid)).ToList();
        var idle = store.Sessions.Where(s => s.Status == "idle" && !held.Contains(s.Sid)).ToList();
        var counts = new[] { working.Count + idle.Count, store.Skills.Count, store.Connectors.Count };
        tabsHost.Content = Tabs(counts[0]);
        searchBox.Visibility = counts[tab] > 0 ? Visibility.Visible : Visibility.Collapsed;
        searchHint.Text = new[] { "Search chats", "Search skills", "Search connectors" }[tab];
        var list = new StackPanel();
        switch (tab)
        {
            case 1: list.Children.Add(SkillsList()); break;
            case 2: list.Children.Add(ConnectorsList()); break;
            default:
                if (asks.Count == 0 && working.Count == 0 && idle.Count == 0) list.Children.Add(Empty());
                var w = working.Where(Matches).ToList();
                var y = idle.Where(Matches).ToList();
                if (counts[0] > 0 && w.Count == 0 && y.Count == 0) list.Children.Add(NoMatch("chats"));
                if (w.Count > 0) list.Children.Add(Section("Working", w.Count, w.Select(ChatRow)));
                if (y.Count > 0) list.Children.Add(Section("Your turn", y.Count, y.Select(ChatRow)));
                break;
        }
        listHost.Content = list;
        if (Content != card) Content = card;
        scroll.ScrollToVerticalOffset(offset);
    }

    FrameworkElement PetBox()
    {
        pet = new Image
        {
            Width = 39,
            Height = 33,
            VerticalAlignment = VerticalAlignment.Bottom,
            RenderTransform = new TranslateTransform(),
            Source = Sprites.Get(Mood.Idle, 0),
        };
        RenderOptions.SetBitmapScalingMode(pet, BitmapScalingMode.NearestNeighbor);
        return new Border { Width = 40, Height = 40, ClipToBounds = true, Child = pet, VerticalAlignment = VerticalAlignment.Center };
    }

    FrameworkElement Header(int asks)
    {
        int working = store.Sessions.Count(s => s.Status == "busy");
        int n = store.Sessions.Count;
        var g = new Grid
        {
            Margin = new Thickness(12, 8, 12, 8),
            Background = Brushes.Transparent,
            Cursor = Cursors.SizeAll,
            ToolTip = "Drag to move. Right-click for options.",
        };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.Children.Add(PetBox());
        var titles = new StackPanel { Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        var title = asks == 1 ? "1 chat needs you" : asks > 1 ? $"{asks} chats need you" : working > 0 ? $"{working} working" : "All quiet";
        titles.Children.Add(Ui.T(title, 13, asks > 0 ? Palette.Accent : Palette.Text, FontWeights.SemiBold));
        titles.Children.Add(Ui.T($"{n} open {(n == 1 ? "chat" : "chats")}", 11, Palette.Muted, mono: true));
        Grid.SetColumn(titles, 1);
        g.Children.Add(titles);
        var min = Ui.Btn(Ui.Glyph(Minus, 10, Palette.Muted), Ui.B(Palette.Raised), () => SetMini(true), radius: 13,
                         pad: new Thickness(0), tip: "Minimise to a bubble", width: 26);
        min.Height = 26;
        min.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(min, 2);
        g.Children.Add(min);
        g.MouseLeftButtonDown += (_, e) => BeginDrag(e, g, null);
        g.ContextMenu = Menu();
        return g;
    }

    static FrameworkElement Section(string title, int n, IEnumerable<FrameworkElement> items)
    {
        var p = new StackPanel { Margin = new Thickness(0, 0, 0, 8) };
        var h = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 8) };
        h.Children.Add(Ui.T(title, 11, Palette.Muted, FontWeights.SemiBold));
        var count = Ui.T(n.ToString(), 11, Palette.Muted, mono: true);
        count.Margin = new Thickness(6, 0, 0, 0);
        count.Opacity = 0.7;
        h.Children.Add(count);
        p.Children.Add(h);
        foreach (var i in items)
        {
            i.Margin = new Thickness(0, 0, 0, 8);
            p.Children.Add(i);
        }
        return p;
    }

    FrameworkElement AskCard(Ask a, bool fresh)
    {
        var hl = Core.Headline(a.Tool, a.Detail);
        var tint = hl.Risky ? Palette.Risk : Palette.Accent;
        var v = new StackPanel();

        var top = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
        if (a.Held != null)
        {
            var age = Ui.T(Core.Ago(a.Held.Since), 11, Palette.Muted, mono: true);
            DockPanel.SetDock(age, Dock.Right);
            top.Children.Add(age);
            ages.Add((age, a.Held.Since));
        }
        var dot = Ui.Dot(store.ColorFor(a.Sid));
        DockPanel.SetDock(dot, Dock.Left);
        top.Children.Add(dot);
        top.Children.Add(Ui.T(a.Chat, 13, Palette.Text, FontWeights.SemiBold, trim: true));
        v.Children.Add(top);

        var what = new WrapPanel { Margin = new Thickness(0, 0, 0, 8) };
        what.Children.Add(Ui.T(a.Tool.Length == 0 ? a.Title : hl.Verb, 12, Palette.Muted, FontWeights.Medium));
        if (hl.Key.Length > 0)
            what.Children.Add(new Border
            {
                Background = Ui.B(tint, 0.16),
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(6, 1, 6, 2),
                Margin = new Thickness(6, 0, 0, 0),
                Child = Ui.T(hl.Key, 12, tint, FontWeights.Bold, mono: true),
            });
        v.Children.Add(what);

        var detail = Ui.T(a.Detail, 11.5, Palette.Muted, mono: true, wrap: true);
        detail.MaxHeight = 96;
        detail.TextTrimming = TextTrimming.CharacterEllipsis;
        detail.ToolTip = a.Detail;
        v.Children.Add(new Border
        {
            Background = Ui.B(Palette.Base, 0.7),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8),
            Margin = new Thickness(0, 0, 0, 10),
            Child = detail,
        });

        var buttons = new DockPanel { LastChildFill = false };
        if (a.Held is Held h)
        {
            var open = Ui.Btn(Ui.Glyph(OpenIn, 12, Palette.Text), Ui.B(Palette.Raised), () =>
            {
                store.Answer(h, "pass"); // hand it to the chat's own prompt
                ClaudeApp.Open(a.Session);
            }, pad: new Thickness(9, 6, 9, 6), tip: "Answer in the chat instead");
            DockPanel.SetDock(open, Dock.Right);
            buttons.Children.Add(open);
            buttons.Children.Add(Spaced(Ui.Btn(Ui.Label(Allow, "Allow", Palette.Text), Ui.B(Palette.AllowFill), () =>
            {
                happyUntil = DateTime.Now.AddSeconds(1.2);
                store.Answer(h, "allow");
            })));
            buttons.Children.Add(Spaced(Ui.Btn(Ui.Label(Cancel, "Deny", Palette.Text), Ui.B(Palette.RiskFill), () => store.Answer(h, "deny"))));
            buttons.Children.Add(Ui.Btn(Ui.Label(Clock, "Allow 1h", Palette.Text), Ui.B(Palette.Control), () =>
            {
                happyUntil = DateTime.Now.AddSeconds(1.5);
                store.SetAuto(h.Sid, TimeSpan.FromHours(1));
            }, tip: "Allow this and every request from this chat for the next hour"));
        }
        else
        {
            var open = Ui.Btn(Ui.Label(OpenIn, "Open chat", Palette.Text), Ui.B(Palette.AccentFill), () => ClaudeApp.Open(a.Session));
            DockPanel.SetDock(open, Dock.Right);
            buttons.Children.Add(open);
            buttons.Children.Add(Ui.T("Answer this in the chat", 11.5, Palette.Muted));
        }
        v.Children.Add(buttons);

        var edge = new SolidColorBrush(Ui.C(tint, 0.15));
        var box = new Border
        {
            Background = Ui.B(Palette.Surface),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12),
            BorderThickness = new Thickness(1),
            BorderBrush = edge,
            Child = v,
        };
        if (Animate)
            edge.BeginAnimation(SolidColorBrush.ColorProperty,
                new ColorAnimation(Ui.C(tint, 0.55), TimeSpan.FromSeconds(1.3)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever });
        if (fresh) // slides in from the right
        {
            var slide = new TranslateTransform(28, 0);
            box.RenderTransform = slide;
            box.Opacity = 0;
            slide.BeginAnimation(TranslateTransform.XProperty,
                new DoubleAnimation(0, TimeSpan.FromMilliseconds(380)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } });
            box.BeginAnimation(OpacityProperty, new DoubleAnimation(1, TimeSpan.FromMilliseconds(300)));
        }
        return box;
    }

    static FrameworkElement Spaced(FrameworkElement e)
    {
        e.Margin = new Thickness(0, 0, 6, 0);
        return e;
    }

    FrameworkElement Tabs(int chats)
    {
        var counts = new[] { chats, store.Skills.Count, store.Connectors.Count };
        var names = new[] { "Chats", "Skills", "Connectors" };
        var g = new UniformGrid { Columns = 3 };
        for (int i = 0; i < 3; i++)
        {
            int k = i;
            var label = new StackPanel { Orientation = Orientation.Horizontal };
            label.Children.Add(Ui.T(names[i], 12, tab == i ? Palette.Text : Palette.Muted, FontWeights.SemiBold));
            var c = Ui.T(" " + counts[i], 11, Palette.Muted, mono: true);
            c.Opacity = 0.8;
            label.Children.Add(c);
            g.Children.Add(Ui.Btn(label, tab == i ? Ui.B(Palette.Control) : Brushes.Transparent, () =>
            {
                tab = k;
                search.Text = "";
                Render(true);
            }, pad: new Thickness(4, 5, 4, 6)));
        }
        return new Border
        {
            Background = Ui.B(Palette.Surface),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(3),
            Margin = new Thickness(0, 0, 0, 12),
            Child = g,
        };
    }

    FrameworkElement ChatRow(Session s)
    {
        var v = new StackPanel();
        var top = new DockPanel();
        bool auto = store.Auto.TryGetValue(s.Sid, out var until);
        if (!auto)
        {
            Border? clock = null;
            clock = Ui.Btn(Ui.Glyph(Clock, 11, Palette.Muted), Brushes.Transparent, () =>
            {
                if (clock?.ContextMenu is ContextMenu m)
                {
                    m.PlacementTarget = clock;
                    m.IsOpen = true;
                }
            }, pad: new Thickness(6, 2, 0, 2), tip: "Auto-allow this chat");
            clock.ContextMenu = AutoMenu(s.Sid);
            DockPanel.SetDock(clock, Dock.Right);
            top.Children.Add(clock);
        }
        var age = Ui.T(Core.Ago(s.Since), 11, Palette.Muted, mono: true);
        age.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(age, Dock.Right);
        top.Children.Add(age);
        ages.Add((age, s.Since));
        if (s.Status == "busy")
        {
            var dots = WorkingDots();
            DockPanel.SetDock(dots, Dock.Right);
            top.Children.Add(dots);
        }
        var dot = Ui.Dot(store.ColorFor(s.Sid));
        DockPanel.SetDock(dot, Dock.Left);
        top.Children.Add(dot);
        top.Children.Add(Ui.T(s.Name, 12.5, Palette.Text, FontWeights.Medium, trim: true));
        v.Children.Add(top);

        var line = s.Status == "busy" ? (s.Activity is Tool t ? $"{t.Name}: {t.Detail}" : "Thinking") : "Replied. Your turn.";
        var lt = Ui.T(line, 11, Palette.Muted, mono: true, trim: true);
        lt.Margin = new Thickness(15, 4, 0, 0);
        v.Children.Add(lt);

        if (auto)
        {
            var strip = new DockPanel();
            var stop = Ui.Btn(Ui.T("Stop", 11, Palette.Risk, FontWeights.SemiBold), Brushes.Transparent,
                              () => store.SetAuto(s.Sid, null), pad: new Thickness(6, 0, 0, 0));
            DockPanel.SetDock(stop, Dock.Right);
            strip.Children.Add(stop);
            int n = store.AutoCount.GetValueOrDefault(s.Sid);
            var text = (until == DateTime.MaxValue ? "Auto-allow on" : $"Auto-allow until {until:t}") + (n > 0 ? $" · {n} allowed" : "");
            strip.Children.Add(Ui.Label(Clock, text, Palette.Accent, 11));
            v.Children.Add(new Border
            {
                Background = Ui.B(Palette.Accent, 0.12),
                CornerRadius = new CornerRadius(11),
                Padding = new Thickness(8, 3, 8, 3),
                Margin = new Thickness(0, 7, 0, 0),
                Child = strip,
            });
        }

        var row = new Border
        {
            Background = Ui.B(Palette.Surface, 0.8),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(10, 8, 10, 8),
            Child = v,
            Cursor = Cursors.Hand,
            ToolTip = "Open this chat",
        };
        row.MouseLeftButtonUp += (_, _) => ClaudeApp.Open(s);
        return row;
    }

    ContextMenu AutoMenu(string sid)
    {
        var m = new ContextMenu();
        m.Items.Add(new MenuItem { Header = "Allow every request from this chat", IsEnabled = false });
        m.Items.Add(Ui.Item("For 1 hour", () => store.SetAuto(sid, TimeSpan.FromHours(1))));
        m.Items.Add(Ui.Item("For 4 hours", () => store.SetAuto(sid, TimeSpan.FromHours(4))));
        m.Items.Add(Ui.Item("Until I stop it", () => store.SetAuto(sid, TimeSpan.MaxValue)));
        return m;
    }

    FrameworkElement WorkingDots()
    {
        var p = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
        for (int i = 0; i < 3; i++)
        {
            var d = new Border
            {
                Width = 4,
                Height = 4,
                CornerRadius = new CornerRadius(2),
                Background = Ui.B(Palette.Working),
                Margin = new Thickness(1.5, 0, 1.5, 0),
                Opacity = Animate ? 0.3 : 0.8,
            };
            if (Animate)
                d.BeginAnimation(OpacityProperty, new DoubleAnimation(0.3, 1, TimeSpan.FromMilliseconds(500))
                {
                    AutoReverse = true,
                    RepeatBehavior = RepeatBehavior.Forever,
                    BeginTime = TimeSpan.FromMilliseconds(i * 160),
                });
            p.Children.Add(d);
        }
        return p;
    }

    /// Every word in the search box appears somewhere in `fields`, ignoring case.
    bool Found(params string?[] fields)
    {
        var text = string.Join(" ", fields).ToLowerInvariant();
        return search.Text.ToLowerInvariant().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).All(text.Contains);
    }

    bool Matches(Session s) => Found(s.Name, s.Folder, s.Activity?.Detail);

    FrameworkElement NoMatch(string what)
    {
        var t = Ui.T($"No {what} match \u201C{search.Text}\u201D", 11.5, Palette.Muted);
        t.HorizontalAlignment = HorizontalAlignment.Center;
        t.Margin = new Thickness(0, 4, 0, 10);
        return t;
    }

    /// Click to type; Esc clears it, Esc again hands the keyboard back to your chat.
    Border SearchBox()
    {
        search.Background = Brushes.Transparent;
        search.BorderThickness = new Thickness(0);
        search.Foreground = Ui.B(Palette.Text);
        search.CaretBrush = Ui.B(Palette.Text);
        search.SelectionBrush = Ui.B(Palette.Accent, 0.4);
        search.FontFamily = Ui.Sans;
        search.FontSize = 12;
        search.Padding = new Thickness(0);
        search.VerticalContentAlignment = VerticalAlignment.Center;
        searchHint.IsHitTestVisible = false;
        searchHint.Margin = new Thickness(2, 0, 0, 0);
        var clear = Ui.Btn(Ui.Glyph(Cancel, 9, Palette.Muted), Brushes.Transparent, () => search.Text = "",
                           pad: new Thickness(6, 2, 2, 2), tip: "Clear");
        clear.Visibility = Visibility.Collapsed;
        var glass = Ui.Glyph("\uE721", 11, Palette.Muted);
        glass.Margin = new Thickness(0, 0, 7, 0);
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.Children.Add(glass);
        var field = new Grid();
        field.Children.Add(searchHint);
        field.Children.Add(search);
        Grid.SetColumn(field, 1);
        g.Children.Add(field);
        Grid.SetColumn(clear, 2);
        g.Children.Add(clear);
        var box = new Border
        {
            Background = Ui.B(Palette.Surface),
            BorderBrush = Ui.B("#FFFFFF", 0.08),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(9, 0, 6, 0),
            Height = 28,
            Margin = new Thickness(0, 0, 0, 12),
            Cursor = Cursors.IBeam,
            Child = g,
        };
        box.PreviewMouseLeftButtonDown += (_, _) => TakeKeyboard();
        search.TextChanged += (_, _) =>
        {
            searchHint.Visibility = search.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            clear.Visibility = search.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            Render(true);
        };
        search.GotKeyboardFocus += (_, _) => box.BorderBrush = Ui.B(Palette.Accent, 0.55);
        search.LostKeyboardFocus += (_, _) => box.BorderBrush = Ui.B("#FFFFFF", 0.08);
        search.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.Escape) return;
            e.Handled = true;
            if (search.Text.Length > 0) search.Text = "";
            else GiveBackKeyboard();
        };
        return box;
    }

    void NoActivate(bool on)
    {
        var h = new WindowInteropHelper(this).Handle;
        if (h == IntPtr.Zero) return;
        int style = Win.GetWindowLong(h, Win.GWL_EXSTYLE) | Win.WS_EX_TOOLWINDOW;
        Win.SetWindowLong(h, Win.GWL_EXSTYLE, on ? style | Win.WS_EX_NOACTIVATE : style & ~Win.WS_EX_NOACTIVATE);
    }

    /// The one time the panel takes the keyboard: you clicked the search box to type.
    void TakeKeyboard()
    {
        if (IsActive) return;
        var front = Win.GetForegroundWindow();
        if (front != new WindowInteropHelper(this).Handle) hadKeyboard = front;
        NoActivate(false);
        Activate();
        search.Focus();
    }

    void GiveBackKeyboard()
    {
        Keyboard.ClearFocus();
        NoActivate(true);
        if (hadKeyboard != IntPtr.Zero) Win.SetForegroundWindow(hadKeyboard);
        hadKeyboard = IntPtr.Zero;
    }

    static TextBlock Hint(string text)
    {
        var t = Ui.T(text, 11, Palette.Muted);
        t.Margin = new Thickness(0, 0, 0, 8);
        return t;
    }

    FrameworkElement Empty()
    {
        var p = new StackPanel { Margin = new Thickness(0, 6, 0, 12) };
        var a = Ui.T("No chats running", 13, Palette.Text, FontWeights.SemiBold);
        a.HorizontalAlignment = HorizontalAlignment.Center;
        var b = Ui.T("Start a chat in Claude and it shows up here, with anything it needs from you.", 11.5, Palette.Muted, wrap: true);
        b.TextAlignment = TextAlignment.Center;
        b.Margin = new Thickness(0, 4, 0, 0);
        p.Children.Add(a);
        p.Children.Add(b);
        return p;
    }

    static FrameworkElement Chip(string text, bool lit, string tip, Action tap)
    {
        var t = Ui.T(text, 11.5, lit ? Palette.Accent : Palette.Text, lit ? FontWeights.SemiBold : FontWeights.Normal, mono: true, trim: true);
        var b = Ui.Btn(t, lit ? Ui.B(Palette.Accent, 0.14) : Ui.B(Palette.Surface), tap, radius: 7, pad: new Thickness(8, 5, 8, 6), tip: tip, center: false);
        b.Margin = new Thickness(0, 0, 6, 6);
        return b;
    }

    /// Every installed skill, the ones your open chats use first. Click to type `/name ` into the chat.
    FrameworkElement SkillsList()
    {
        var inUse = store.Sessions.SelectMany(s => s.Skills).ToHashSet();
        var p = new StackPanel();
        p.Children.Add(Hint(store.Skills.Count == 0 ? "No skills found" : "Click one to type it into your chat"));
        var g = new UniformGrid { Columns = 2 };
        var shown = store.Skills.Where(k => Found(k.Name, k.Summary)).ToList();
        if (store.Skills.Count > 0 && shown.Count == 0) { p.Children.Clear(); p.Children.Add(NoMatch("skills")); }
        foreach (var k in shown.OrderBy(k => inUse.Contains(k.Name) ? 0 : 1).ThenBy(k => k.Name, StringComparer.OrdinalIgnoreCase))
            g.Children.Add(Chip("/" + k.Name.Split(':').Last(), inUse.Contains(k.Name),
                                k.Summary.Length == 0 ? k.Name : k.Name + "\n" + k.Summary, () => ClaudeApp.Insert("/" + k.Name + " ")));
        p.Children.Add(g);
        return p;
    }

    FrameworkElement ConnectorsList()
    {
        var p = new StackPanel();
        p.Children.Add(Hint(store.Connectors.Count == 0 ? "No connectors found" : "Click one to type its name into your chat"));
        var shown = store.Connectors.Where(c => Found(c)).ToList();
        if (store.Connectors.Count > 0 && shown.Count == 0) { p.Children.Clear(); p.Children.Add(NoMatch("connectors")); }
        foreach (var c in shown) p.Children.Add(Chip(c, false, c, () => ClaudeApp.Insert(c + " ")));
        return p;
    }

    /// Minimised: just the pet, with a count when something needs you. Click to open, drag to move.
    FrameworkElement Bubble(int n)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(PetBox());
        if (n > 0)
            row.Children.Add(new Border
            {
                Background = Ui.B(Palette.AccentFill),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(7, 1, 7, 2),
                Margin = new Thickness(4, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = Ui.T(n.ToString(), 12, Palette.Text, FontWeights.Bold, mono: true),
            });
        var b = new Border
        {
            Height = 48,
            CornerRadius = new CornerRadius(24),
            Padding = new Thickness(8, 0, 10, 0),
            Background = Ui.B(Palette.Base, 0.97),
            BorderBrush = n > 0 ? Ui.B(Palette.Accent, 0.6) : Ui.B("#FFFFFF", 0.1),
            BorderThickness = new Thickness(1),
            Margin = new Thickness(12),
            Child = row,
            Cursor = Cursors.Hand,
            ToolTip = n == 0 ? "Open ClaudePet" : n == 1 ? "1 chat needs you. Click to open" : $"{n} chats need you. Click to open",
            Effect = new DropShadowEffect { BlurRadius = 18, ShadowDepth = 4, Direction = 270, Opacity = 0.45, Color = Colors.Black },
        };
        b.MouseLeftButtonDown += (_, e) => BeginDrag(e, b, () => SetMini(false));
        b.ContextMenu = Menu();
        return b;
    }

    void Tick()
    {
        frame++;
        if (frame % 24 == 0)
            foreach (var (text, since) in ages) text.Text = Core.Ago(since);
        if (frame % 48 == 0) Render(); // every 2s: show up when Claude opens, step away when it quits
        if (pet == null || !shown) return;
        var now = DateTime.Now;
        double t = (now - entered).TotalSeconds;
        bool walkIn = t >= 0 && t < 1;
        bool waiting = store.HeldList.Count > 0 || store.Sessions.Any(s => s.Status == "waiting");
        var mood = now < happyUntil ? Mood.Happy : walkIn ? Mood.Walk : waiting ? Mood.Alert
                 : store.Auto.Count > 0 ? Mood.Cool : store.Sessions.Any(s => s.Status == "busy") ? Mood.Walk : Mood.Idle;
        double secs = now.TimeOfDay.TotalSeconds;
        int fps = mood == Mood.Walk ? 8 : mood == Mood.Alert ? 6 : 3;
        pet.Source = Sprites.Get(mood, (int)(secs * fps));
        double lift = mood == Mood.Alert ? Math.Abs(Math.Sin(secs * 7)) * 5 : mood == Mood.Happy ? Math.Abs(Math.Sin(secs * 11)) * 6 : 0;
        if (pet.RenderTransform is TranslateTransform tr)
        {
            tr.Y = -lift;
            tr.X = walkIn ? -44 * (1 - t) : 0;
        }
    }
}

// MARK: - Self-test pieces that need Windows

/// Renders the panel (or the bubble) with made-up chats to a PNG, without showing a window.
static class Snap
{
    public static void Render(string path, bool mini)
    {
        _ = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        var store = new Store();
        var now = DateTime.Now;
        store.Sessions = new List<Session>
        {
            new("1-a", "a", "Merge request review", "~/code/api", "busy", null, null, now.AddMinutes(-3), new(), new Tool("x", "Bash", "npm test -- --watch=false"), new(), new()),
            new("2-b", "b", "Landing page copy", "~/site", "idle", null, null, now.AddMinutes(-12), new(), null, new() { "frontend-design" }, new()),
            new("3-c", "c", "Stock scanner", "~/scan", "idle", null, null, now.AddMinutes(-41), new(), null, new(), new()),
        };
        store.Skills = new() { new("frontend-design", "Distinctive UI"), new("pdf", "PDFs"), new("docx", ""), new("xlsx", ""), new("pptx", "") };
        store.Connectors = new() { "github", "slack" };
        store.HeldList.Add(new Held(1, "a", @"C:\code\api",
            new Tool("h1", "Bash", "git add -A && git commit -m \"perf: cache insights\" && git push origin main"), now.AddSeconds(-40)));
        store.HeldList.Add(new Held(2, "z", @"C:\Users\me\story",
            new Tool("h2", "Write", "~\\story\\palette.json\n{\"primary\": \"#A8532E\"}"), now.AddSeconds(-8)));
        store.Auto["c"] = now.AddHours(1);
        store.AutoCount["c"] = 3;

        var panel = new SidePanel(store, new Prefs { Mini = mini }) { Animate = false };
        panel.Compose();
        var content = (FrameworkElement)panel.Content;
        panel.Content = null;
        var host = new Border { Background = Ui.B("#2B3A2E"), Padding = new Thickness(8), Child = content };
        host.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        host.Arrange(new Rect(host.DesiredSize));
        host.UpdateLayout();
        var bmp = new RenderTargetBitmap((int)Math.Ceiling(host.ActualWidth * 2), (int)Math.Ceiling(host.ActualHeight * 2), 192, 192, PixelFormats.Pbgra32);
        bmp.Render(host);
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(bmp));
        using var f = File.Create(path);
        png.Save(f);
    }
}

static class Checks
{
    public static int Run()
    {
        using var w = new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true };
        try
        {
            CoreCheck.Run();

            // A real hook process asks this process over a real pipe, and both sides check each other.
            var name = "claudepet-check-" + Environment.ProcessId;
            Gate.Serve(name, (o, pipe) => Task.Run(() => Gate.Reply(pipe, Json.Str(o["tool"]) == "Bash" ? "allow" : "deny")));
            Expect(Hook(name, "Bash").Contains("\"behavior\":\"allow\""), "allow reaches the hook");
            Expect(Hook(name, "Write").Contains("\"behavior\":\"deny\""), "deny reaches the hook");
            Expect(Hook(name, "AskUserQuestion").Length == 0, "questions go to the chat");
            var clock = Stopwatch.StartNew();
            Expect(Hook(name + "-nobody", "Bash").Length == 0 && clock.Elapsed < TimeSpan.FromSeconds(10), "no app running: Claude asks as usual");
            w.WriteLine("ok");
            return 0;
        }
        catch (Exception e)
        {
            w.WriteLine(e.ToString());
            return 1;
        }
    }

    static void Expect(bool ok, string what)
    {
        if (!ok) throw new Exception("check failed: " + what);
    }

    static string Hook(string pipe, string tool)
    {
        var psi = new ProcessStartInfo(Environment.ProcessPath!, "--hook")
        {
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.Environment["CLAUDEPET_PIPE"] = pipe;
        psi.Environment.Remove("CLAUDE_CODE_ENTRYPOINT");
        using var p = Process.Start(psi)!;
        p.StandardInput.Write(new JsonObject
        {
            ["session_id"] = "s1",
            ["cwd"] = @"C:\code\api",
            ["tool_name"] = tool,
            ["tool_input"] = new JsonObject { ["command"] = "git push" },
        }.ToJsonString());
        p.StandardInput.Close();
        var output = p.StandardOutput.ReadToEnd();
        p.WaitForExit(30000);
        return output.Trim();
    }
}
