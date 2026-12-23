// ClaudePet for Windows: the parts that don't touch Windows APIs (reading chats, skills, connectors,
// the request headline, the hook settings and the palette). They build and test on any OS.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace ClaudePet;

public sealed record Tool(string Id, string Name, string Detail);

public sealed record Session(string Id, string Sid, string Name, string Folder, string Status, string? WaitingFor,
                             string? Host, DateTime Since, List<Tool> Pending, Tool? Activity, List<string> Skills,
                             List<Tool> Open); // Open: every tool call with no result yet

public sealed record SkillInfo(string Name, string Summary);

/// A permission request parked in ClaudePet until you answer it. Brief is the tool call as the transcript shows it.
public sealed record Held(int Id, string Sid, string Cwd, Tool Tool, DateTime Since, string Brief = "");

/// What ClaudePet has seen of a held request's chat so far.
public sealed class HeldWatch
{
    public bool SawWaiting;
    public string? ToolId;
}

/// Something a chat is waiting on you for: a held request (answerable here) or a prompt open in the chat.
public sealed record Ask(string Key, string Sid, string Chat, string Tool, string Title, string Detail, Held? Held, Session? Session);

public sealed record Headline(string Verb, string Key, bool Risky);

public enum Mood { Idle, Walk, Alert, Happy, Cool }

public static class Json
{
    public static string? Str(JsonNode? n) => n is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
    public static double? Num(JsonNode? n) => n is JsonValue v && v.TryGetValue<double>(out var d) ? d : null;
    public static bool True(JsonNode? n) => n is JsonValue v && v.TryGetValue<bool>(out var b) && b;

    public static JsonNode? Read(string path)
    {
        try { return JsonNode.Parse(File.ReadAllText(path)); } catch { return null; }
    }
}

public static class Paths
{
    public static string Home => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    public static string ClaudeDir =>
        Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") is { Length: > 0 } d ? d : Path.Combine(Home, ".claude");
    public static string SettingsFile => Path.Combine(ClaudeDir, "settings.json");
    public static string AppData => Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);

    /// Where the Claude desktop app keeps the skills it syncs.
    public static string DesktopSkills => OperatingSystem.IsWindows()
        ? Path.Combine(AppData, "Claude", "local-agent-mode-sessions")
        : Path.Combine(Home, "Library", "Application Support", "Claude", "local-agent-mode-sessions");

    public static string Tilde(string p) =>
        Home.Length > 0 && p.StartsWith(Home, StringComparison.OrdinalIgnoreCase) ? "~" + p[Home.Length..] : p;

    public static string LastPart(string p) =>
        p.TrimEnd('/', '\\').Split('/', '\\').LastOrDefault(x => x.Length > 0) ?? p;
}

// MARK: - Transcript tail

public sealed class Transcript
{
    readonly string path;
    long offset;
    public List<Tool> Open { get; } = new(); // tool calls with no result yet
    public List<string> Skills { get; } = new();
    public Tool? Last { get; private set; }

    public Transcript(string path) => this.path = path;

    /// Reads only the bytes appended since last time, up to the last complete line.
    public void Update()
    {
        try
        {
            using var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            long size = f.Length;
            if (size < offset) { offset = 0; Open.Clear(); Skills.Clear(); Last = null; }
            if (size <= offset) return;
            f.Seek(offset, SeekOrigin.Begin);
            var buf = new byte[size - offset];
            int n = 0;
            while (n < buf.Length)
            {
                int r = f.Read(buf, n, buf.Length - n);
                if (r <= 0) break;
                n += r;
            }
            if (n == 0) return;
            int nl = Array.LastIndexOf(buf, (byte)'\n', n - 1);
            if (nl < 0) return;
            offset += nl + 1;
            int start = 0;
            for (int i = 0; i <= nl; i++)
            {
                if (buf[i] != '\n') continue;
                Parse(buf.AsSpan(start, i - start));
                start = i + 1;
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    static readonly byte[] UseTag = Encoding.UTF8.GetBytes("\"tool_use\"");
    static readonly byte[] ResultTag = Encoding.UTF8.GetBytes("\"tool_result\"");
    static readonly byte[] UserTag = Encoding.UTF8.GetBytes("\"type\":\"user\"");

    void Parse(ReadOnlySpan<byte> line)
    {
        if (line.IndexOf(UseTag) < 0 && line.IndexOf(ResultTag) < 0 && line.IndexOf(UserTag) < 0) return;
        JsonNode? node;
        try { node = JsonNode.Parse(line); } catch (JsonException) { return; }
        if (node is not JsonObject o || Json.True(o["isSidechain"]) || o["message"] is not JsonObject msg) return;
        var content = msg["content"] as JsonArray ?? new JsonArray();
        // A fresh prompt from you means every earlier call is settled or abandoned.
        if (Json.Str(o["type"]) == "user" && !Json.True(o["isMeta"])
            && !content.Any(i => Json.Str(i?["type"]) == "tool_result"))
        {
            Open.Clear();
            return;
        }
        foreach (var item in content)
        {
            if (item is not JsonObject it) continue;
            switch (Json.Str(it["type"]))
            {
                case "tool_use":
                    var id = Json.Str(it["id"]);
                    var name = Json.Str(it["name"]);
                    if (id == null || name == null) continue;
                    var input = it["input"] as JsonObject ?? new JsonObject();
                    var t = new Tool(id, ShortName(name), Detail(name, input));
                    Open.Add(t);
                    Last = t;
                    if (name == "Skill" && Json.Str(input["skill"]) is string s && !Skills.Contains(s)) Skills.Add(s);
                    break;
                case "tool_result":
                    if (Json.Str(it["tool_use_id"]) is string rid) Open.RemoveAll(x => x.Id == rid);
                    break;
            }
        }
    }

    public static string ShortName(string name) => name.StartsWith("mcp__") ? name.Split("__").Last() : name;

    /// `full` is for approvals: keeps line breaks and adds what a Write/Edit would change.
    public static string Detail(string name, JsonObject i, bool full = false)
    {
        string? S(string k) => Json.Str(i[k]);
        string? text = name switch
        {
            "Bash" => S("command"),
            "Write" or "Edit" or "MultiEdit" or "Read" or "NotebookEdit" =>
                (S("file_path") ?? S("notebook_path")) is string p ? Paths.Tilde(p) : null,
            "AskUserQuestion" => (i["questions"] as JsonArray)?.FirstOrDefault() is JsonObject q ? Json.Str(q["question"]) : null,
            "ExitPlanMode" => "Plan is ready for your review",
            "Skill" => S("skill"),
            "Agent" or "Task" => S("description"),
            "WebFetch" => S("url"),
            "WebSearch" => S("query"),
            _ => ConnectorText(i, full), // connector tools: every text field when approving ("to: team · subject: …")
        };
        if (full)
        {
            var t = text ?? "";
            if (name == "Write" && S("content") is string c) t += "\n" + c;
            if (name == "Edit" && S("old_string") is string was && S("new_string") is string now) t += "\n− " + was + "\n+ " + now;
            return t.Length > 1500 ? t[..1500] + "\n…" : t;
        }
        var flat = string.Join(" ⏎ ", (text ?? "").Split('\n', '\r').Where(x => x.Length > 0));
        return flat.Length > 220 ? flat[..220] + "…" : flat;
    }

    static string? ConnectorText(JsonObject i, bool full)
    {
        var fields = i.Where(kv => Json.Str(kv.Value) != null).OrderBy(kv => kv.Key, StringComparer.Ordinal)
                      .Select(kv => (kv.Key, Value: Json.Str(kv.Value)!)).ToList();
        if (fields.Count == 0) return null;
        return full ? string.Join(" · ", fields.Select(f => $"{f.Key}: {f.Value}")) : fields[0].Value;
    }
}

// MARK: - Open chats (Claude Code keeps a small file per running session)

public sealed class Engine
{
    readonly Dictionary<string, Transcript> transcripts = new();

    public List<Session> Snapshot()
    {
        var list = new List<Session>();
        var live = new HashSet<string>();
        string[] files;
        try { files = Directory.GetFiles(Path.Combine(Paths.ClaudeDir, "sessions"), "*.json"); }
        catch { files = Array.Empty<string>(); }
        foreach (var f in files)
        {
            if (Json.Read(f) is not JsonObject o
                || Json.Str(o["sessionId"]) is not string sid
                || Json.Num(o["pid"]) is not double pid
                || !Alive((int)pid)
                || (Json.Str(o["entrypoint"]) ?? "").StartsWith("sdk")) // background SDK workers
                continue;
            live.Add(sid);
            var t = TranscriptFor(sid);
            t?.Update();
            var cwd = Json.Str(o["cwd"]) ?? "";
            var status = Json.Str(o["status"]) ?? "idle";
            var ms = Json.Num(o["statusUpdatedAt"]) ?? Json.Num(o["updatedAt"]) ?? 0;
            var name = Json.Str(o["name"]);
            list.Add(new Session(
                Id: $"{(int)pid}-{sid}",
                Sid: sid,
                Name: string.IsNullOrWhiteSpace(name) ? Paths.LastPart(cwd) : name,
                Folder: Paths.Tilde(cwd),
                Status: status,
                WaitingFor: Json.Str(o["waitingFor"]),
                Host: Json.Str(o["hostSessionId"]),
                Since: DateTimeOffset.FromUnixTimeMilliseconds((long)ms).LocalDateTime,
                Pending: status == "waiting" ? new List<Tool>(t?.Open ?? new()) : new(),
                Activity: status == "busy" ? (t?.Open.LastOrDefault() ?? t?.Last) : null,
                Skills: new List<string>(t?.Skills ?? new()),
                Open: new List<Tool>(t?.Open ?? new())));
        }
        foreach (var gone in transcripts.Keys.Where(k => !live.Contains(k)).ToList()) transcripts.Remove(gone);
        return list.OrderByDescending(s => s.Since).ToList();
    }

    static bool Alive(int pid)
    {
        try
        {
            using var p = Process.GetProcessById(pid);
            try { return !p.HasExited; } catch { return true; } // someone else's process: it exists
        }
        catch (ArgumentException) { return false; }
        catch { return true; }
    }

    Transcript? TranscriptFor(string sid)
    {
        if (transcripts.TryGetValue(sid, out var t)) return t;
        try
        {
            foreach (var dir in Directory.GetDirectories(Path.Combine(Paths.ClaudeDir, "projects")))
            {
                var f = Path.Combine(dir, sid + ".jsonl");
                if (!File.Exists(f)) continue;
                t = new Transcript(f);
                transcripts[sid] = t;
                return t;
            }
        }
        catch { }
        return null;
    }
}

public static class Core
{
    public static string Reason(Session s)
    {
        if (s.Pending.Any(t => t.Name == "AskUserQuestion")) return "Has a question for you";
        if (s.Pending.Any(t => t.Name == "ExitPlanMode")) return "Plan ready for approval";
        if (s.WaitingFor == "permission prompt") return "Needs your permission";
        var w = s.WaitingFor ?? "needs input";
        return w.Length == 0 ? "Needs input" : char.ToUpper(w[0]) + w[1..];
    }

    /// Claude shows its own prompt in the chat while the hook waits, and ignores the hook once you answer there.
    /// So a held request is settled elsewhere when its chat leaves the waiting state, when its tool call gets a
    /// result in the transcript, or when the chat closes.
    public static bool SettledElsewhere(Held h, Session? s, HeldWatch w, DateTime now)
    {
        if (s == null) return (now - h.Since).TotalSeconds > 3; // the chat closed
        w.ToolId ??= s.Open.LastOrDefault(t => t.Name == h.Tool.Name && (h.Brief.Length == 0 || t.Detail == h.Brief))?.Id;
        if (s.Status == "waiting") w.SawWaiting = true;
        if (w.SawWaiting && s.Status != "waiting") return true;
        return w.ToolId != null && !s.Open.Any(t => t.Id == w.ToolId);
    }

    public static string Ago(DateTime d)
    {
        var s = (int)Math.Max(0, (DateTime.Now - d).TotalSeconds);
        return s < 60 ? $"{s}s" : s < 3600 ? $"{s / 60}m" : s < 86400 ? $"{s / 3600}h" : $"{s / 86400}d";
    }

    // MARK: Installed skills

    public static List<SkillInfo> LoadSkills()
    {
        var seen = new HashSet<string>();
        var list = new List<SkillInfo>();

        void Add(string file)
        {
            string text;
            try { text = File.ReadAllText(file); } catch { return; }
            var (name, desc) = Frontmatter(text);
            var skillDir = Path.GetDirectoryName(file)!;
            var skillsDir = Path.GetDirectoryName(skillDir);
            var full = name ?? Path.GetFileName(skillDir);
            if (skillsDir != null && Path.GetFileName(skillsDir) == "skills"
                && Json.Read(Path.Combine(Path.GetDirectoryName(skillsDir)!, ".claude-plugin", "plugin.json")) is JsonObject pj
                && Json.Str(pj["name"]) is string plugin)
                full = $"{plugin}:{full}";
            if (seen.Add(full)) list.Add(new SkillInfo(full, desc ?? ""));
        }

        // Personal skills (entries may be links, so no recursive walk here).
        try
        {
            foreach (var dir in Directory.GetDirectories(Path.Combine(Paths.ClaudeDir, "skills")))
            {
                var f = Path.Combine(dir, "SKILL.md");
                if (File.Exists(f)) Add(f);
            }
        }
        catch { }
        // Plugin skills: CLI plugin cache + skills the desktop app syncs.
        var walk = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true };
        foreach (var root in new[] { Path.Combine(Paths.ClaudeDir, "plugins", "cache"), Paths.DesktopSkills })
        {
            if (!Directory.Exists(root)) continue;
            try { foreach (var f in Directory.EnumerateFiles(root, "SKILL.md", walk)) Add(f); } catch { }
        }
        return list.OrderBy(k => k.Name, StringComparer.OrdinalIgnoreCase).ToList();
    }

    public static (string? Name, string? Desc) Frontmatter(string text)
    {
        var lines = text.Replace("\r\n", "\n").Split('\n').Take(80).ToList();
        if (lines.Count == 0 || lines[0].Trim() != "---") return (null, null);
        static string Clean(string s) => s.Trim().Trim('"', '\'');
        string? name = null, desc = null;
        bool folded = false;
        foreach (var raw in lines.Skip(1))
        {
            if (raw.Trim() == "---") break;
            if (folded && (raw.StartsWith(' ') || raw.StartsWith('\t')))
            {
                desc = (desc ?? "") + " " + raw.Trim();
                continue;
            }
            folded = false;
            if (raw.StartsWith("name:")) name = Clean(raw[5..]);
            else if (raw.StartsWith("description:"))
            {
                var v = Clean(raw[12..]);
                if (v is ">" or "|" or ">-" or "|-" or "") { folded = true; desc = ""; }
                else desc = v;
            }
        }
        return (name, desc?.Trim());
    }

    // MARK: Connectors (MCP servers from Claude's config, enabled plugins and claude.ai)

    public static List<string> LoadConnectors()
    {
        static IEnumerable<string> Keys(JsonNode? o) =>
            o is JsonObject j ? j.Select(kv => kv.Key).OrderBy(k => k, StringComparer.Ordinal) : Enumerable.Empty<string>();
        var names = new List<string>();
        if (Json.Read(Path.Combine(Paths.Home, ".claude.json")) is JsonObject o)
        {
            names.AddRange(Keys(o["mcpServers"]));
            if (o["projects"] is JsonObject projects)
                foreach (var p in projects) names.AddRange(Keys(p.Value?["mcpServers"]));
            if (o["claudeAiMcpEverConnected"] is JsonArray ever)
                names.AddRange(ever.Select(Json.Str).OfType<string>().Select(n => n.StartsWith("claude.ai ") ? n[10..] : n));
        }
        if (Json.Read(Paths.SettingsFile)?["enabledPlugins"] is JsonObject plugins)
        {
            foreach (var (id, on) in plugins)
            {
                if (!Json.True(on)) continue;
                var p = id.Split('@');
                if (p.Length != 2) continue;
                var dir = Path.Combine(Paths.ClaudeDir, "plugins", "cache", p[1], p[0]);
                string[] versions;
                try { versions = Directory.GetDirectories(dir).Select(Path.GetFileName).OfType<string>().ToArray(); }
                catch { continue; }
                foreach (var v in versions.OrderByDescending(v => v, new NumericOrder()))
                {
                    if (Json.Read(Path.Combine(dir, v, ".mcp.json")) is not JsonObject m) continue;
                    names.AddRange(Keys(m["mcpServers"] ?? m).Select(k => $"{p[0]}:{k}"));
                    break;
                }
            }
        }
        return names.Distinct().ToList();
    }

    sealed class NumericOrder : IComparer<string>
    {
        public int Compare(string? a, string? b)
        {
            var x = (a ?? "").Split('.', '-');
            var y = (b ?? "").Split('.', '-');
            for (int i = 0; i < Math.Max(x.Length, y.Length); i++)
            {
                var p = i < x.Length ? x[i] : "";
                var q = i < y.Length ? y[i] : "";
                int c = int.TryParse(p, out var m) && int.TryParse(q, out var n) ? m.CompareTo(n) : string.CompareOrdinal(p, q);
                if (c != 0) return c;
            }
            return 0;
        }
    }

    // MARK: Headline: the few words that say what a request is about

    // ponytail: word lists drive the highlight only; nothing is allowed or blocked because of them.
    static readonly HashSet<string> TwoWordTools = new() { "git", "npm", "npx", "yarn", "pnpm", "bun", "docker", "kubectl", "brew",
        "pip", "pip3", "cargo", "go", "gh", "swift", "uv", "make", "winget", "choco", "dotnet" };
    static readonly HashSet<string> RiskyHeads = new() { "rm", "rmdir", "del", "erase", "rd", "sudo", "dd", "mkfs", "format",
        "chmod", "chown", "kill", "killall", "pkill", "taskkill", "shutdown", "reboot", "curl", "wget", "Remove-Item",
        "Stop-Process", "Invoke-WebRequest", "iwr", "git push", "git reset", "git clean", "git rebase", "npm publish",
        "docker rm", "kubectl delete", "brew uninstall", "winget uninstall" };
    static readonly string[] RiskyToolWords = { "delete", "remove", "trash", "send", "forward", "publish", "share", "drop", "push" };

    /// Words of one command, quoted text kept whole: `R="a b" mkdir x` → [`R="a b"`, `mkdir`, `x`]
    public static List<string> ShellWords(string s)
    {
        var words = new List<string>();
        var cur = new StringBuilder();
        char? quote = null;
        foreach (char ch in s)
        {
            if (quote is char q)
            {
                cur.Append(ch);
                if (ch == q) quote = null;
            }
            else if (ch is '"' or '\'')
            {
                quote = ch;
                cur.Append(ch);
            }
            else if (char.IsWhiteSpace(ch))
            {
                if (cur.Length > 0) { words.Add(cur.ToString()); cur.Clear(); }
            }
            else cur.Append(ch);
        }
        if (cur.Length > 0) words.Add(cur.ToString());
        return words;
    }

    /// `cd x && git add . && git commit -m "a && b" | tee log` → ["git add", "git commit", "tee"]
    public static List<string> CommandHeads(string command)
    {
        var parts = new List<string>();
        var cur = new StringBuilder();
        char? quote = null;
        var c = command.Replace(" ⏎ ", "\n");
        for (int i = 0; i < c.Length; i++)
        {
            char ch = c[i];
            if (quote is char q)
            {
                if (ch == q) quote = null;
                cur.Append(ch);
            }
            else if (ch is '"' or '\'')
            {
                quote = ch;
                cur.Append(ch);
            }
            else if (ch is '\n' or ';' or '|' || (ch == '&' && i + 1 < c.Length && c[i + 1] == '&'))
            {
                parts.Add(cur.ToString());
                cur.Clear();
                if (i + 1 < c.Length && c[i + 1] == ch) i++; // && and ||
            }
            else cur.Append(ch);
        }
        parts.Add(cur.ToString());
        var heads = new List<string>();
        foreach (var p in parts)
        {
            var words = ShellWords(p);
            while (words.Count > 0 && words[0].Contains('=') && !words[0].StartsWith('-')) words.RemoveAt(0); // FOO=1 cmd
            if (words.Count == 0) continue;
            var head = Paths.LastPart(words[0].Trim('"', '\''));
            if (head is "cd" or "Set-Location") continue;
            var rest = words.Skip(1).ToList();
            if (head == "sudo" && rest.Count > 0)
            {
                head += " " + Paths.LastPart(rest[0]);
                rest = rest.Skip(1).ToList();
            }
            if (TwoWordTools.Contains(head))
            {
                bool skip = false;
                foreach (var w in rest)
                {
                    if (skip) { skip = false; continue; }
                    if (w is "-C" or "-c") { skip = true; continue; } // git -C <dir> status
                    if (w.StartsWith('-')) continue;
                    head += " " + w;
                    break;
                }
            }
            if (!heads.Contains(head)) heads.Add(head);
        }
        return heads;
    }

    public static Headline Headline(string tool, string detail)
    {
        var first = detail.Split('\n')[0].Split(" ⏎ ")[0];
        var file = Paths.LastPart(first);
        static string Cap(string s) => s.Length > 36 ? s[..35] + "…" : s;
        switch (tool)
        {
            case "Bash":
            case "PowerShell":
                var heads = CommandHeads(detail);
                bool risky = heads.Any(h => RiskyHeads.Contains(h) || RiskyHeads.Contains(h.Split(' ')[0]))
                             || detail.Contains("--force") || detail.Contains(" -rf") || detail.Contains("-Force");
                return new Headline("Run", Cap(heads.Count == 0 ? first : string.Join(" · ", heads)), risky);
            case "Write": return new Headline("Write", Cap(file), false);
            case "Edit" or "MultiEdit" or "NotebookEdit": return new Headline("Edit", Cap(file), false);
            case "Read": return new Headline("Read", Cap(file), false);
            case "WebFetch":
                return new Headline("Open", Cap(Uri.TryCreate(first, UriKind.Absolute, out var u) ? u.Host : first), false);
            case "WebSearch": return new Headline("Search", Cap(first), false);
            case "Skill": return new Headline("Use skill", Cap(first), false);
            case "Agent" or "Task": return new Headline("Start agent", Cap(first), false);
            case "AskUserQuestion": return new Headline("Question", "", false);
            case "ExitPlanMode": return new Headline("Review", "plan", false);
            case "": return new Headline("", "", false);
            default: // connector tools, e.g. send_message
                return new Headline("Use", Cap(tool.Replace('_', ' ')), RiskyToolWords.Any(w => tool.ToLowerInvariant().Contains(w)));
        }
    }
}

// MARK: - Hook setup (~/.claude/settings.json)

public static class Hooks
{
    public const string Message = "Waiting for your answer in ClaudePet";

    static bool Ours(JsonNode? h)
    {
        var c = Json.Str(h?["command"]);
        if (c == null || !(c.Contains("ClaudePet") || c.Contains("PulseBar"))) return false; // PulseBar: its old name
        return c.EndsWith(" --hook") || (h?["args"] is JsonArray a && a.Any(x => Json.Str(x) == "--hook"));
    }

    /// A day: a request keeps its Allow / Deny however long you are away.
    public const int Timeout = 86400;

    /// The hook in exec form (program + args, no shell), so the path needs no quoting in Git Bash or PowerShell.
    public static JsonObject Entry(string exe) => new()
    {
        ["type"] = "command",
        ["command"] = exe,
        ["args"] = new JsonArray("--hook"),
        ["timeout"] = Timeout,
        ["statusMessage"] = Message,
    };

    /// `settings` with ClaudePet's PermissionRequest hook in place (pointing at `exe`), or without it when `on` is false.
    /// Every other setting and hook is kept, in its order. Returns null when nothing needs to change.
    public static JsonObject? With(JsonObject settings, string exe, bool on)
    {
        var mine = Entry(exe);
        var groups = settings["hooks"]?["PermissionRequest"] as JsonArray;
        var found = groups?.SelectMany(g => g?["hooks"] as JsonArray ?? new JsonArray()).Where(Ours).ToList() ?? new();
        if (on && found.Count == 1 && JsonNode.DeepEquals(found[0], mine)) return null; // already right
        if (!on && found.Count == 0) return null;
        var outObj = (JsonObject)settings.DeepClone();
        var hooks = outObj["hooks"] as JsonObject;
        if (hooks == null)
        {
            hooks = new JsonObject();
            outObj["hooks"] = hooks;
        }
        var kept = new JsonArray();
        foreach (var g in hooks["PermissionRequest"] as JsonArray ?? new JsonArray())
        {
            if (g is not JsonObject group) continue;
            var hs = group["hooks"] as JsonArray;
            if (hs == null || !hs.Any(Ours))
            {
                kept.Add(group.DeepClone());
                continue;
            }
            var rest = hs.Where(h => !Ours(h)).Select(h => h?.DeepClone()).ToArray();
            if (rest.Length == 0) continue;
            var copy = (JsonObject)group.DeepClone();
            copy["hooks"] = new JsonArray(rest);
            kept.Add(copy);
        }
        if (on) kept.Add(new JsonObject { ["matcher"] = "*", ["hooks"] = new JsonArray(mine) });
        if (kept.Count == 0) hooks.Remove("PermissionRequest");
        else hooks["PermissionRequest"] = kept;
        if (hooks.Count == 0) outObj.Remove("hooks");
        return outObj;
    }

    /// Adds ClaudePet's hook to Claude's settings (or takes it out), so requests reach ClaudePet with no setup.
    /// Returns a problem to show in the panel, or null.
    public static string? Sync(bool on, string file, string exe)
    {
        try
        {
            var path = new FileInfo(file).ResolveLinkTarget(true)?.FullName ?? file; // a linked dotfile stays linked
            var old = File.Exists(path) ? File.ReadAllText(path) : "";
            JsonObject settings;
            if (old.Trim().Length == 0) settings = new JsonObject();
            else if (JsonNode.Parse(old) is JsonObject parsed) settings = parsed;
            else return Unreadable;
            var updated = With(settings, exe, on);
            if (updated == null) return null;
            var backup = path + ".bak-claudepet"; // your settings from before ClaudePet first touched them
            if (old.Length > 0 && !File.Exists(backup)) File.WriteAllText(backup, old);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var text = updated.ToJsonString(new JsonSerializerOptions
            {
                WriteIndented = true,
                Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
            }) + "\n";
            var tmp = path + ".claudepet-tmp";
            File.WriteAllText(tmp, text);
            File.Move(tmp, path, overwrite: true);
            return null;
        }
        catch (JsonException) { return Unreadable; }
        catch (Exception e) { return "Couldn't update ~/.claude/settings.json: " + e.Message; }
    }

    const string Unreadable =
        "Couldn't read ~/.claude/settings.json, so ClaudePet couldn't connect to Claude. The README shows how to add the hook by hand.";
}

// MARK: - Palette (zinc neutrals, one warm accent; red and green only mean risky and allow)

public static class Palette
{
    public const string Base = "#09090B", Surface = "#18181B", Raised = "#27272A", Control = "#3F3F46";
    public const string Text = "#FAFAFA", Muted = "#A1A1AA";
    public const string Accent = "#FDBA74", AccentFill = "#A8532E";
    public const string Risk = "#FCA5A5", RiskFill = "#B91C1C", AllowFill = "#15803D", Working = "#86EFAC";

    /// Chat identity dots: light enough to read on the dark surfaces; no two open chats share one.
    public static readonly string[] Chats = { "#7DD3FC", "#6EE7B7", "#FCD34D", "#FDA4AF", "#BEF264", "#5EEAD4", "#F9A8D4", "#D6D3D1" };

    public static (byte R, byte G, byte B) Rgb(string hex) =>
        (Convert.ToByte(hex.Substring(1, 2), 16), Convert.ToByte(hex.Substring(3, 2), 16), Convert.ToByte(hex.Substring(5, 2), 16));

    /// WCAG contrast ratio, for the self-check that keeps every text/fill pair readable.
    public static double Contrast(string a, string b)
    {
        static double Lum(string hex)
        {
            var (r, g, bl) = Rgb(hex);
            static double Ch(byte v)
            {
                var x = v / 255.0;
                return x <= 0.03928 ? x / 12.92 : Math.Pow((x + 0.055) / 1.055, 2.4);
            }
            return 0.2126 * Ch(r) + 0.7152 * Ch(g) + 0.0722 * Ch(bl);
        }
        double p = Lum(a), q = Lum(b);
        return (Math.Max(p, q) + 0.05) / (Math.Min(p, q) + 0.05);
    }
}

// MARK: - The pet (13x11 pixels)

public static class Pet
{
    static readonly string[] Base =
    {
        "......S......",
        "......O......",
        "...OOOOOOO...",
        "..OOOOOOOOO..",
        ".OOOOOOOOOOO.",
        ".OOWEOOOWEOO.",
        ".OOEEOOOEEOO.",
        ".OPOOOOOOOPO.",
        ".OOOOOOOOOOO.",
        "..OOOOOOOOO..",
        "..O.O...O.O..",
    };

    public static readonly Dictionary<char, string> Colors = new()
    {
        ['O'] = "#D97857", // Claude orange
        ['E'] = "#1F1C1A",
        ['W'] = "#FFFFFF",
        ['P'] = "#F2A18C",
        ['S'] = "#FFE6B3",
        ['R'] = "#FF4D4D",
        ['K'] = "#0F0F10",
    };

    public static string[] Sprite(Mood mood, int f)
    {
        var r = (string[])Base.Clone();
        switch (mood)
        {
            case Mood.Idle:
                if (f % 18 == 17) r[5] = ".OOOOOOOOOOO."; // blink
                break;
            case Mood.Walk:
                if (f % 2 == 1) r[10] = "...O.O.O.O...";
                if (f % 24 == 23) r[5] = ".OOOOOOOOOOO.";
                break;
            case Mood.Alert:
                r[0] = f % 2 == 0 ? "......R......" : "......S......"; // antenna flashes
                r[8] = ".OOOOOEOOOOO.";
                if (f % 2 == 1) r[10] = "...O.O.O.O...";
                break;
            case Mood.Happy:
                r[5] = ".OOEOOOOOEOO.";
                r[6] = ".OEOEOOOEOEO.";
                r[8] = ".OOOEOOOEOOO.";
                r[9] = "..OOOEEEOOO..";
                break;
            case Mood.Cool: // sunglasses: auto-allow is on, you're out
                r[5] = ".KKKKKKKKKKK.";
                r[6] = ".OKKKOOOKKKO.";
                r[8] = ".OOOEOOOEOOO.";
                r[9] = "..OOOEEEOOO..";
                break;
        }
        return r;
    }
}

// MARK: - Self-check for everything above (`ClaudePet --check` on Windows, `dotnet run` in check/ anywhere)

public static class CoreCheck
{
    static void Check(bool ok, string what)
    {
        if (!ok) throw new Exception("check failed: " + what);
    }

    public static void Run()
    {
        var tmp = Path.Combine(Path.GetTempPath(), "claudepet-check-" + Environment.ProcessId);
        Directory.CreateDirectory(tmp);
        try { Run(tmp); }
        finally { try { Directory.Delete(tmp, true); } catch { } }
    }

    static string Line(JsonObject o) => o.ToJsonString() + "\n";

    static void Run(string tmp)
    {
        // transcript: open calls, skills, and a fresh prompt clearing what was open
        var jl = Path.Combine(tmp, "t.jsonl");
        JsonObject Use(string id, string name, JsonObject input) => new()
        {
            ["type"] = "assistant",
            ["message"] = new JsonObject { ["content"] = new JsonArray(new JsonObject { ["type"] = "tool_use", ["id"] = id, ["name"] = name, ["input"] = input }) },
        };
        File.WriteAllText(jl, Line(Use("t1", "Bash", new JsonObject { ["command"] = "git status" }))
                              + Line(Use("t2", "Skill", new JsonObject { ["skill"] = "pdf" }))
                              + Line(new JsonObject
                              {
                                  ["type"] = "user",
                                  ["message"] = new JsonObject { ["content"] = new JsonArray(new JsonObject { ["type"] = "tool_result", ["tool_use_id"] = "t2" }) },
                              })
                              + "{\"type\":\"user\",\"message\":{\"con"); // half-written line is left for later
        var t = new Transcript(jl);
        t.Update();
        Check(t.Open.Count == 1 && t.Open[0].Detail == "git status", "open tool call");
        Check(t.Skills.SequenceEqual(new[] { "pdf" }), "skills used");
        File.AppendAllText(jl, "tent\":\"thanks\"}}\n");
        t.Update();
        Check(t.Open.Count == 0, "a new prompt settles open calls");

        // a running chat is found and shows what it's waiting on
        var claude = Path.Combine(tmp, "claude");
        Directory.CreateDirectory(Path.Combine(claude, "sessions"));
        Directory.CreateDirectory(Path.Combine(claude, "projects", "p"));
        File.WriteAllText(Path.Combine(claude, "projects", "p", "abc.jsonl"), Line(Use("w1", "Write", new JsonObject { ["file_path"] = "/x/notes.md" })));
        File.WriteAllText(Path.Combine(claude, "sessions", "1.json"), new JsonObject
        {
            ["pid"] = Environment.ProcessId, ["sessionId"] = "abc", ["cwd"] = "/x/demo", ["status"] = "waiting", ["waitingFor"] = "permission prompt",
        }.ToJsonString());
        File.WriteAllText(Path.Combine(claude, "sessions", "2.json"), new JsonObject
        {
            ["pid"] = int.MaxValue - 7, ["sessionId"] = "gone", ["cwd"] = "/x/old", ["status"] = "idle",
        }.ToJsonString());
        var before = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR");
        Environment.SetEnvironmentVariable("CLAUDE_CONFIG_DIR", claude);
        try
        {
            var snap = new Engine().Snapshot();
            Check(snap.Count == 1 && snap[0].Name == "demo" && snap[0].Pending.Count == 1 && snap[0].Pending[0].Name == "Write",
                  "session registry");
            Check(Core.Reason(snap[0]) == "Needs your permission", "reason");
        }
        finally { Environment.SetEnvironmentVariable("CLAUDE_CONFIG_DIR", before); }

        // a request answered in the chat itself is dropped as soon as the chat moves on
        var call = new Tool("t9", "Bash", "git push");
        var sibling = new Tool("t8", "Bash", "ls");
        Session Chat(string status, params Tool[] open) =>
            new("1", "s", "c", "~", status, null, null, DateTime.Now, new(), null, new(), open.ToList());
        var held = new Held(1, "s", "/", new Tool("held-1", "Bash", "git push"), DateTime.Now, "git push");
        var w = new HeldWatch();
        Check(!Core.SettledElsewhere(held, Chat("busy", sibling, call), w, DateTime.Now) && w.ToolId == "t9", "finds its own tool call");
        Check(!Core.SettledElsewhere(held, Chat("waiting", sibling, call), w, DateTime.Now), "still waiting");
        Check(Core.SettledElsewhere(held, Chat("busy", sibling, call), w, DateTime.Now), "answered in the chat: the chat moved on");
        var w2 = new HeldWatch();
        Core.SettledElsewhere(held, Chat("busy", sibling, call), w2, DateTime.Now);
        Check(!Core.SettledElsewhere(held, Chat("busy", call), w2, DateTime.Now), "another call finishing doesn't settle it");
        Check(Core.SettledElsewhere(held, Chat("busy"), w2, DateTime.Now), "its own call got a result");
        Check(!Core.SettledElsewhere(held, null, w2, held.Since.AddSeconds(1)) && Core.SettledElsewhere(held, null, w2, held.Since.AddSeconds(5)),
              "chat closed");

        // skill frontmatter, and what an Edit approval shows
        Check(Core.Frontmatter("---\nname: x\ndescription: >\n  hello\n  world\n---\nbody") == ("x", "hello world"), "frontmatter");
        Check(Transcript.Detail("Edit", new JsonObject { ["file_path"] = "/a/b.sh", ["old_string"] = "set -e", ["new_string"] = "set -eu" }, true)
              == "/a/b.sh\n− set -e\n+ set -eu", "edit detail");
        Check(Transcript.Detail("send_message", new JsonObject { ["to"] = "team", ["subject"] = "Weekly" }, true) == "subject: Weekly · to: team",
              "connector detail");

        // headline
        Check(Core.CommandHeads("cd /r && git add -A && git commit -m \"a && b\" && git push").SequenceEqual(new[] { "git add", "git commit", "git push" }),
              "command heads");
        Check(Core.CommandHeads("FOO=1 npm run build 2>&1 | tee log ⏎ git -C /repo status").SequenceEqual(new[] { "npm run", "tee", "git status" }),
              "command heads with env and -C");
        Check(Core.CommandHeads("R=\"$HOME/B-roll/2026 recap\" ⏎ mkdir -p \"$R/more\"; mv \"a b.mov\" \"$R/more/\"").SequenceEqual(new[] { "mkdir", "mv" }),
              "a quoted folder name is not a command");
        Check(Hooks.Entry("C:\\x\\ClaudePet.exe")["timeout"]?.GetValue<int>() == Hooks.Timeout && Hooks.Timeout >= 3600,
              "a held request waits long enough for you to come back");
        Check(Core.Headline("Bash", "sudo rm -rf /tmp/x") == new Headline("Run", "sudo rm", true), "sudo rm is risky");
        Check(!Core.Headline("Bash", "ls -la").Risky && Core.Headline("Bash", "git push").Risky, "risk");
        Check(Core.Headline("Bash", "Remove-Item C:\\x -Recurse").Risky, "PowerShell delete is risky");
        Check(Core.Headline("Write", "~/x/NOTES.md\n# hi").Key == "NOTES.md", "write key");
        Check(Core.Headline("Write", "C:\\Users\\a\\NOTES.md").Key == "NOTES.md", "windows path key");
        Check(Core.Headline("send_message", "to: team") == new Headline("Use", "send message", true), "connector headline");

        // the hook goes in once, keeps everything else, follows the app and comes out cleanly
        var other = new JsonObject { ["type"] = "command", ["command"] = "afplay ding.aiff" };
        var start = new JsonObject
        {
            ["theme"] = "dark",
            ["hooks"] = new JsonObject
            {
                ["PreToolUse"] = new JsonArray(new JsonObject { ["matcher"] = "Bash", ["hooks"] = new JsonArray(other.DeepClone()) }),
                ["PermissionRequest"] = new JsonArray(new JsonObject { ["matcher"] = "Bash", ["hooks"] = new JsonArray(other.DeepClone()) }),
            },
        };
        var on1 = Hooks.With(start, @"C:\a\ClaudePet.exe", true)!;
        Check(Hooks.With(on1, @"C:\a\ClaudePet.exe", true) == null, "adding twice changes nothing");
        var moved = Hooks.With(on1, @"D:\b\ClaudePet.exe", true)!;
        var pr = (JsonArray)moved["hooks"]!["PermissionRequest"]!;
        Check(pr.Count == 2 && Json.Str(pr[1]!["hooks"]![0]!["command"]) == @"D:\b\ClaudePet.exe", "follows a moved app");
        Check(JsonNode.DeepEquals(Hooks.With(moved, @"D:\b\ClaudePet.exe", false), start), "removes cleanly");
        var mac = new JsonObject { ["hooks"] = new JsonObject { ["PermissionRequest"] = new JsonArray(new JsonObject
        {
            ["matcher"] = "*", ["hooks"] = new JsonArray(new JsonObject { ["type"] = "command", ["command"] = "/Apps/PulseBar.app/Contents/MacOS/PulseBar --hook" }),
        }) } };
        Check(Hooks.With(mac, @"C:\a\ClaudePet.exe", false)!.Count == 0, "recognises the shell-form entry and the old name");
        Check(Hooks.With(new JsonObject { ["theme"] = "dark" }, "x", false) == null, "nothing to remove");

        var settings = Path.Combine(tmp, "settings.json");
        File.WriteAllText(settings, "{\n  \"theme\": \"dark\",\n  \"env\": {\"A\": \"1\"}\n}");
        Check(Hooks.Sync(true, settings, @"C:\a\ClaudePet.exe") == null, "sync on");
        var written = (JsonObject)JsonNode.Parse(File.ReadAllText(settings))!;
        Check(written.First().Key == "theme" && written["hooks"] != null, "keeps other settings, in order");
        Check(File.Exists(settings + ".bak-claudepet"), "backup");
        Check(Hooks.Sync(false, settings, @"C:\a\ClaudePet.exe") == null && JsonNode.Parse(File.ReadAllText(settings))!["hooks"] == null, "sync off");
        File.WriteAllText(settings, "{ not json");
        Check(Hooks.Sync(true, settings, @"C:\a\ClaudePet.exe") != null && File.ReadAllText(settings) == "{ not json", "never clobbers");

        // every text colour on the fill it sits on stays readable (WCAG AA, 4.5:1)
        foreach (var (fg, bg) in new[] { (Palette.Text, Palette.AccentFill), (Palette.Text, Palette.AllowFill), (Palette.Text, Palette.RiskFill),
                                         (Palette.Text, Palette.Control), (Palette.Text, Palette.Raised), (Palette.Muted, Palette.Surface),
                                         (Palette.Accent, Palette.Surface), (Palette.Risk, Palette.Surface), (Palette.Working, Palette.Surface) })
            Check(Palette.Contrast(fg, bg) >= 4.5, $"contrast {fg} on {bg}");
        Check(Palette.Chats.All(c => Palette.Contrast(c, Palette.Surface) >= 3), "chat dots");

        foreach (Mood m in Enum.GetValues<Mood>())
            for (int f = 0; f < 24; f++)
            {
                var s = Pet.Sprite(m, f);
                Check(s.Length == 11 && s.All(r => r.Length == 13 && r.All(ch => ch == '.' || Pet.Colors.ContainsKey(ch))), "pet sprite");
            }
    }
}
