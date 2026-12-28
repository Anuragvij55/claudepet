import SwiftUI
import AppKit
import ApplicationServices
import Combine
import ServiceManagement

// ClaudePet: Claude on the Touch Bar. Reads Claude Code's live session registry (~/.claude/sessions/<pid>.json:
// name, status, waitingFor), tails each transcript for pending tool calls and skills used, and answers
// permission requests through a PermissionRequest hook.

let home = FileManager.default.homeDirectoryForCurrentUser
let claudeDir = home.appendingPathComponent(".claude")

func tilde(_ p: String) -> String { p.hasPrefix(home.path) ? "~" + p.dropFirst(home.path.count) : p }

// MARK: - Model

struct Tool: Hashable, Identifiable {
    let id: String
    let name: String
    let detail: String
}

struct Session: Identifiable, Equatable {
    let id: String
    let sid: String
    let name: String
    let folder: String
    let status: String // "waiting" | "idle" | "busy"
    let waitingFor: String?
    let host: String? // desktop chat id; nil for terminal sessions
    let since: Date
    let pending: [Tool]
    let open: [Tool] // every tool call with no result yet
    let activity: Tool?
    let skills: [String]
}

struct SkillInfo: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let summary: String
}

// MARK: - Transcript tail

final class Transcript {
    let url: URL
    private var offset: UInt64 = 0
    private(set) var open: [Tool] = [] // tool calls with no result yet
    private(set) var skills: [String] = []
    private(set) var last: Tool?

    init(url: URL) { self.url = url }

    // Reads only the bytes appended since last time, up to the last complete line.
    func update() {
        guard let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return }
        if size < offset { offset = 0; open = []; skills = []; last = nil }
        guard size > offset else { return }
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), let nl = data.lastIndex(of: 0x0A) else { return }
        offset += UInt64(nl - data.startIndex + 1)
        for line in data[data.startIndex..<nl].split(separator: 0x0A) { parse(Data(line)) }
    }

    private static let useTag = Data("\"tool_use\"".utf8)
    private static let resultTag = Data("\"tool_result\"".utf8)
    private static let userTag = Data("\"type\":\"user\"".utf8)

    private func parse(_ line: Data) {
        guard line.range(of: Self.useTag) != nil || line.range(of: Self.resultTag) != nil || line.range(of: Self.userTag) != nil,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["isSidechain"] as? Bool != true,
              let msg = obj["message"] as? [String: Any] else { return }
        let content = msg["content"] as? [[String: Any]] ?? []
        // A fresh prompt from you means every earlier call is settled or abandoned.
        if obj["type"] as? String == "user", obj["isMeta"] as? Bool != true,
           !content.contains(where: { $0["type"] as? String == "tool_result" }) {
            open.removeAll()
            return
        }
        for item in content {
            switch item["type"] as? String {
            case "tool_use":
                guard let id = item["id"] as? String, let name = item["name"] as? String else { continue }
                let input = item["input"] as? [String: Any] ?? [:]
                let short = name.hasPrefix("mcp__") ? (name.components(separatedBy: "__").last ?? name) : name
                let t = Tool(id: id, name: short, detail: Self.detail(name, input))
                open.append(t)
                last = t
                if name == "Skill", let s = input["skill"] as? String, !skills.contains(s) { skills.append(s) }
            case "tool_result":
                if let id = item["tool_use_id"] as? String { open.removeAll { $0.id == id } }
            default: break
            }
        }
    }

    /// `full` is for approvals: keeps line breaks and adds what a Write/Edit would change.
    static func detail(_ name: String, _ i: [String: Any], full: Bool = false) -> String {
        let s = { (k: String) in i[k] as? String }
        var text: String?
        switch name {
        case "Bash": text = s("command")
        case "Write", "Edit", "MultiEdit", "Read", "NotebookEdit": text = (s("file_path") ?? s("notebook_path")).map(tilde)
        case "AskUserQuestion": text = (i["questions"] as? [[String: Any]])?.first?["question"] as? String
        case "ExitPlanMode": text = "Plan is ready for your review"
        case "Skill": text = s("skill")
        case "Agent", "Task": text = s("description")
        case "WebFetch": text = s("url")
        case "WebSearch": text = s("query")
        default: // connector tools: every text field when approving ("to: team · subject: …"), else the first
            let fields = i.sorted { $0.key < $1.key }.compactMap { k, v in (v as? String).map { (k, $0) } }
            text = full ? fields.map { "\($0.0): \($0.1)" }.joined(separator: " · ") : fields.first?.1
        }
        if full {
            var t = text ?? ""
            if name == "Write", let c = s("content") { t += "\n" + c }
            if name == "Edit", let o = s("old_string"), let n = s("new_string") { t += "\n− " + o + "\n+ " + n }
            return t.count > 1500 ? String(t.prefix(1500)) + "\n…" : t
        }
        let flat = (text ?? "").split(whereSeparator: \.isNewline).joined(separator: " ⏎ ")
        return flat.count > 220 ? String(flat.prefix(220)) + "…" : flat
    }
}

// MARK: - Engine (runs on a background queue)

final class Engine {
    private var transcripts: [String: Transcript] = [:]

    func snapshot() -> [Session] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: claudeDir.appendingPathComponent("sessions"), includingPropertiesForKeys: nil)) ?? []
        var out: [Session] = []
        var live = Set<String>()
        for f in files where f.pathExtension == "json" {
            guard let d = try? Data(contentsOf: f),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let sid = o["sessionId"] as? String,
                  let pid = o["pid"] as? Int,
                  kill(pid_t(pid), 0) == 0 || errno == EPERM, // process still alive
                  !((o["entrypoint"] as? String) ?? "").hasPrefix("sdk") // skip background SDK workers
            else { continue }
            live.insert(sid)
            let t = transcript(for: sid)
            t?.update()
            let cwd = o["cwd"] as? String ?? ""
            let status = o["status"] as? String ?? "idle"
            let ms = (o["statusUpdatedAt"] as? Double) ?? (o["updatedAt"] as? Double) ?? 0
            out.append(Session(
                id: "\(pid)-\(sid)",
                sid: sid,
                name: (o["name"] as? String) ?? URL(fileURLWithPath: cwd).lastPathComponent,
                folder: tilde(cwd),
                status: status,
                waitingFor: o["waitingFor"] as? String,
                host: o["hostSessionId"] as? String,
                since: Date(timeIntervalSince1970: ms / 1000),
                pending: status == "waiting" ? (t?.open ?? []) : [],
                open: t?.open ?? [],
                activity: status == "busy" ? (t?.open.last ?? t?.last) : nil,
                skills: t?.skills ?? []))
        }
        transcripts = transcripts.filter { live.contains($0.key) }
        return out.sorted { $0.since > $1.since }
    }

    private func transcript(for sid: String) -> Transcript? {
        if let t = transcripts[sid] { return t }
        let projects = claudeDir.appendingPathComponent("projects")
        for dir in (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            let f = dir.appendingPathComponent("\(sid).jsonl")
            if FileManager.default.fileExists(atPath: f.path) {
                let t = Transcript(url: f)
                transcripts[sid] = t
                return t
            }
        }
        return nil
    }
}

// MARK: - Installed skills

func loadSkills() -> [SkillInfo] {
    let fm = FileManager.default
    var seen = Set<String>()
    var out: [SkillInfo] = []

    func add(_ file: URL) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        let (name, desc) = frontmatter(text)
        let skillDir = file.deletingLastPathComponent()
        let skillsDir = skillDir.deletingLastPathComponent()
        var full = name ?? skillDir.lastPathComponent
        if skillsDir.lastPathComponent == "skills",
           let pd = try? Data(contentsOf: skillsDir.deletingLastPathComponent().appendingPathComponent(".claude-plugin/plugin.json")),
           let pj = try? JSONSerialization.jsonObject(with: pd) as? [String: Any],
           let plugin = pj["name"] as? String {
            full = "\(plugin):\(full)"
        }
        if seen.insert(full).inserted { out.append(SkillInfo(name: full, summary: desc ?? "")) }
    }

    // Personal skills (entries may be symlinks, so no recursive walk here).
    let personal = claudeDir.appendingPathComponent("skills")
    for dir in (try? fm.contentsOfDirectory(at: personal, includingPropertiesForKeys: nil)) ?? [] {
        let f = dir.appendingPathComponent("SKILL.md")
        if fm.fileExists(atPath: f.path) { add(f) }
    }
    // Plugin skills: CLI plugin cache + skills the desktop app syncs.
    for root in [claudeDir.appendingPathComponent("plugins/cache"),
                 home.appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions")] {
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
        for case let url as URL in e where url.lastPathComponent == "SKILL.md" { add(url) }
    }
    return out.sorted { $0.name.lowercased() < $1.name.lowercased() }
}

func frontmatter(_ text: String) -> (String?, String?) {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(80)
    guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return (nil, nil) }
    func clean(_ s: Substring) -> String {
        s.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
    var name: String?, desc: String?, folded = false
    for raw in lines.dropFirst() {
        if raw.trimmingCharacters(in: .whitespaces) == "---" { break }
        if folded, raw.hasPrefix(" ") || raw.hasPrefix("\t") {
            desc = (desc ?? "") + " " + raw.trimmingCharacters(in: .whitespaces)
            continue
        }
        folded = false
        if raw.hasPrefix("name:") { name = clean(raw.dropFirst(5)) }
        else if raw.hasPrefix("description:") {
            let v = clean(raw.dropFirst(12))
            if [">", "|", ">-", "|-", ""].contains(v) { folded = true; desc = "" } else { desc = v }
        }
    }
    return (name, desc?.trimmingCharacters(in: .whitespaces))
}

// MARK: - Approval gate (PermissionRequest hook <-> Touch Bar app)
//
// The hook (`ClaudePet --hook`) hands a permission request to the running app over a
// Unix socket and blocks for the answer. Both ends check that the other side is a process running
// this very binary, and the app only answers "allow" when you tap Allow, so a script writing to
// the socket can't approve anything. No answer / no app running = Claude's normal prompt.
// Auto-allow lives only in the app's memory (never on disk), so no session can switch it on for itself.

let gateDir = home.appendingPathComponent(".claudepet")
let gatePath = gateDir.appendingPathComponent("gate.sock").path
let hookTimeout = 86400 // a day: a request keeps its Allow / Deny however long you are away
let hookWait = TimeInterval(hookTimeout - 10) // just under the hook's timeout, so the hook never errors out

struct Held: Identifiable, Equatable {
    let id: Int
    let sid: String
    let cwd: String
    let tool: Tool
    let since: Date
    var brief = "" // the tool call as the transcript shows it, to find it there
}

/// What ClaudePet has seen of a held request's chat so far.
struct HeldWatch: Equatable {
    var sawWaiting = false
    var toolId: String?
}

/// Claude shows its own prompt in the chat while the hook waits, and ignores the hook once you answer there.
/// So a held request is settled elsewhere when its chat leaves the waiting state, when its tool call gets a
/// result in the transcript, or when the chat closes.
func settledElsewhere(_ h: Held, _ s: Session?, _ w: inout HeldWatch, now: Date = Date()) -> Bool {
    guard let s else { return now.timeIntervalSince(h.since) > 3 } // the chat closed
    if w.toolId == nil {
        w.toolId = s.open.last { $0.name == h.tool.name && (h.brief.isEmpty || $0.detail == h.brief) }?.id
    }
    if s.status == "waiting" { w.sawWaiting = true }
    if w.sawWaiting && s.status != "waiting" { return true }
    if let id = w.toolId, !s.open.contains(where: { $0.id == id }) { return true }
    return false
}

func withAddr<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &a.sun_path) { buf in
        for (i, b) in path.utf8.prefix(buf.count - 1).enumerated() { buf[i] = b }
    }
    return withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

func exePath(_ pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}

func peerIsSelf(_ fd: Int32) -> Bool {
    var pid: pid_t = 0
    var len = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0, let peer = exePath(pid) else { return false }
    return peer == exePath(getpid())
}

func setTimeout(_ fd: Int32, _ seconds: TimeInterval) {
    var tv = timeval(tv_sec: Int(seconds), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

func readLine(_ fd: Int32, max: Int = 1 << 20) -> Data? {
    var out = Data()
    var b: UInt8 = 0
    while out.count < max {
        guard read(fd, &b, 1) == 1 else { return nil }
        if b == 0x0A { return out }
        out.append(b)
    }
    return nil
}

func writeLine(_ fd: Int32, _ data: Data) {
    (data + [0x0A]).withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
}

func gateListen(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    unlink(path)
    guard withAddr(path, { bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0 else { close(fd); return nil }
    chmod(path, 0o600)
    return fd
}

/// Hook side: hand the request to the app and wait. nil = let Claude show its normal prompt.
func gateAsk(_ path: String, _ request: [String: Any], wait: TimeInterval) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    guard withAddr(path, { connect(fd, $0, $1) }) == 0, peerIsSelf(fd),
          let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
    writeLine(fd, body)
    setTimeout(fd, wait)
    return readLine(fd).map { String(decoding: $0, as: UTF8.self) }
}

func runHook() {
    guard !(ProcessInfo.processInfo.environment["CLAUDE_CODE_ENTRYPOINT"] ?? "").hasPrefix("sdk"), // background workers
          let o = try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as? [String: Any],
          let tool = o["tool_name"] as? String,
          !["AskUserQuestion", "ExitPlanMode"].contains(tool) // need a real answer, not allow/deny
    else { return }
    let request: [String: Any] = [
        "session_id": o["session_id"] as? String ?? "",
        "cwd": o["cwd"] as? String ?? "",
        "tool": tool,
        "detail": Transcript.detail(tool, o["tool_input"] as? [String: Any] ?? [:], full: true),
        "brief": Transcript.detail(tool, o["tool_input"] as? [String: Any] ?? [:]),
    ]
    let decision: [String: Any]
    switch gateAsk(gatePath, request, wait: hookWait) {
    case "allow": decision = ["behavior": "allow"]
    case "deny": decision = ["behavior": "deny", "message": "Denied from the Touch Bar."]
    default: return
    }
    let out: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: out))
}

// MARK: - Connectors (MCP servers from Claude's config, enabled plugins and claude.ai)

func loadConnectors() -> [String] {
    func json(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    func keys(_ o: Any?) -> [String] { (o as? [String: Any]).map { $0.keys.sorted() } ?? [] }
    var names: [String] = []
    if let o = json(home.appendingPathComponent(".claude.json")) {
        names += keys(o["mcpServers"])
        for p in (o["projects"] as? [String: Any] ?? [:]).values { names += keys((p as? [String: Any])?["mcpServers"]) }
        names += (o["claudeAiMcpEverConnected"] as? [String] ?? []).map { $0.hasPrefix("claude.ai ") ? String($0.dropFirst(10)) : $0 }
    }
    let plugins = json(claudeDir.appendingPathComponent("settings.json"))?["enabledPlugins"] as? [String: Any] ?? [:]
    for (id, on) in plugins where on as? Bool == true {
        let p = id.split(separator: "@").map(String.init)
        guard p.count == 2 else { continue }
        let dir = claudeDir.appendingPathComponent("plugins/cache/\(p[1])/\(p[0])")
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for v in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
            guard let m = json(dir.appendingPathComponent("\(v)/.mcp.json")) else { continue }
            names += keys(m["mcpServers"] ?? m).map { "\(p[0]):\($0)" }
            break
        }
    }
    var seen = Set<String>()
    return names.filter { seen.insert($0).inserted }
}

// MARK: - Headline: the few words that say what a request is about

struct Headline: Equatable {
    let verb: String
    let key: String
    let risky: Bool
}

// ponytail: word lists drive the highlight only; nothing is allowed or blocked because of them.
let twoWordTools: Set<String> = ["git", "npm", "npx", "yarn", "pnpm", "bun", "docker", "kubectl", "brew", "pip", "pip3",
                                 "cargo", "go", "gh", "swift", "uv", "make"]
let riskyHeads: Set<String> = ["rm", "rmdir", "sudo", "dd", "mkfs", "chmod", "chown", "kill", "killall", "pkill", "shutdown",
                               "reboot", "curl", "wget", "git push", "git reset", "git clean", "git rebase", "npm publish",
                               "docker rm", "kubectl delete", "brew uninstall"]
let riskyToolWords = ["delete", "remove", "trash", "send", "forward", "publish", "share", "drop", "push"]

/// Words of one command, quoted text kept whole: `R="a b" mkdir x` → [`R="a b"`, `mkdir`, `x`]
func shellWords(_ s: String) -> [String] {
    var out: [String] = [], cur = "", quote: Character?
    for ch in s {
        if let q = quote {
            cur.append(ch)
            if ch == q { quote = nil }
        } else if ch == "\"" || ch == "'" {
            quote = ch
            cur.append(ch)
        } else if ch.isWhitespace {
            if !cur.isEmpty { out.append(cur); cur = "" }
        } else {
            cur.append(ch)
        }
    }
    if !cur.isEmpty { out.append(cur) }
    return out
}

/// `cd x && git add . && git commit -m "a && b" | tee log` → ["git add", "git commit", "tee"]
func commandHeads(_ command: String) -> [String] {
    var parts: [String] = [], cur = "", quote: Character?
    let c = Array(command.replacingOccurrences(of: " ⏎ ", with: "\n"))
    var i = 0
    while i < c.count {
        let ch = c[i]
        if let q = quote {
            if ch == q { quote = nil }
            cur.append(ch)
        } else if ch == "\"" || ch == "'" {
            quote = ch
            cur.append(ch)
        } else if ch == "\n" || ch == ";" || ch == "|" || (ch == "&" && i + 1 < c.count && c[i + 1] == "&") {
            parts.append(cur)
            cur = ""
            if i + 1 < c.count, c[i + 1] == ch { i += 1 } // && and ||
        } else {
            cur.append(ch)
        }
        i += 1
    }
    parts.append(cur)
    var heads: [String] = []
    for p in parts {
        var words = shellWords(p)
        while let w = words.first, w.contains("="), !w.hasPrefix("-") { words.removeFirst() } // FOO=1 cmd
        guard var head = words.first.map({ ($0.trimmingCharacters(in: ["\"", "'"]) as NSString).lastPathComponent }),
              head != "cd" else { continue }
        var rest = words.dropFirst()
        if head == "sudo", let next = rest.first {
            head += " " + (next as NSString).lastPathComponent
            rest = rest.dropFirst()
        }
        if twoWordTools.contains(head) {
            var skip = false
            for w in rest {
                if skip { skip = false; continue }
                if w == "-C" || w == "-c" { skip = true; continue } // git -C <dir> status
                if w.hasPrefix("-") { continue }
                head += " " + w
                break
            }
        }
        if !heads.contains(head) { heads.append(head) }
    }
    return heads
}

func headline(_ tool: String, _ detail: String) -> Headline {
    let first = detail.components(separatedBy: "\n").first?.components(separatedBy: " ⏎ ").first ?? detail
    let file = (first as NSString).lastPathComponent
    func cap(_ s: String) -> String { s.count > 36 ? String(s.prefix(35)) + "…" : s }
    switch tool {
    case "Bash":
        let heads = commandHeads(detail)
        let risky = heads.contains { riskyHeads.contains($0) || riskyHeads.contains(String($0.split(separator: " ")[0])) }
            || detail.contains("--force") || detail.contains(" -rf")
        return Headline(verb: "Run", key: cap(heads.isEmpty ? first : heads.joined(separator: " · ")), risky: risky)
    case "Write": return Headline(verb: "Write", key: cap(file), risky: false)
    case "Edit", "MultiEdit", "NotebookEdit": return Headline(verb: "Edit", key: cap(file), risky: false)
    case "Read": return Headline(verb: "Read", key: cap(file), risky: false)
    case "WebFetch": return Headline(verb: "Open", key: cap(URL(string: first)?.host ?? first), risky: false)
    case "WebSearch": return Headline(verb: "Search", key: cap(first), risky: false)
    case "Skill": return Headline(verb: "Use skill", key: cap(first), risky: false)
    case "Agent", "Task": return Headline(verb: "Start agent", key: cap(first), risky: false)
    case "AskUserQuestion": return Headline(verb: "Question", key: "", risky: false)
    case "ExitPlanMode": return Headline(verb: "Review", key: "plan", risky: false)
    case "": return Headline(verb: "", key: "", risky: false)
    default: // connector tools, e.g. send_message
        return Headline(verb: "Use", key: cap(tool.replacingOccurrences(of: "_", with: " ")),
                        risky: riskyToolWords.contains { tool.lowercased().contains($0) })
    }
}

// MARK: - Store

/// Something a chat is waiting on you for: a held request (answerable here) or a prompt open in the chat.
struct Ask {
    let key: String
    let sid: String
    let chat: String
    let tool: String
    let title: String
    let detail: String
    let held: Held?
    let session: Session?
}

func reason(_ s: Session) -> String {
    if s.pending.contains(where: { $0.name == "AskUserQuestion" }) { return "Has a question for you" }
    if s.pending.contains(where: { $0.name == "ExitPlanMode" }) { return "Plan ready for approval" }
    if s.waitingFor == "permission prompt" { return "Needs your permission" }
    let w = s.waitingFor ?? "needs input"
    return w.prefix(1).uppercased() + w.dropFirst()
}

@MainActor
final class Store: ObservableObject {
    @Published var sessions: [Session] = []
    @Published var skills: [SkillInfo] = []
    @Published var connectors: [String] = []
    @Published var held: [Held] = [] // permission requests parked here for your Allow / Deny
    @Published var auto: [String: Date] = [:] // chat → auto-allow until; memory only, gone on quit
    @Published var autoCount: [String: Int] = [:] // requests auto-allowed since it was switched on
    @Published var seenAt = Date()

    private let engine = Engine()
    private let io = DispatchQueue(label: "claudepet.io")
    private var polling = false
    private var again = false // something changed while a poll was running
    private var watches: [Int: HeldWatch] = [:]
    private var stream: FSEventStreamRef?
    private var heldConns: [Int: (fd: Int32, src: DispatchSourceRead)] = [:]
    private var nextHeld = 0

    var heldIds: Set<String> { Set(held.map(\.sid)) }
    var working: [Session] { let ids = heldIds; return sessions.filter { $0.status == "busy" && !ids.contains($0.sid) } }
    var unread: Int { let ids = heldIds; return sessions.filter { $0.status == "idle" && !ids.contains($0.sid) && $0.since > seenAt }.count }

    var asks: [Ask] {
        var out = held.map { h in
            let s = sessions.first { $0.sid == h.sid }
            return Ask(key: "h\(h.id)", sid: h.sid, chat: s?.name ?? URL(fileURLWithPath: h.cwd).lastPathComponent,
                       tool: h.tool.name, title: "wants to use \(h.tool.name)", detail: h.tool.detail, held: h, session: s)
        }
        let ids = heldIds
        for s in sessions where s.status == "waiting" && !ids.contains(s.sid) {
            let t = s.pending.first
            out.append(Ask(key: "s\(s.id)|\(t?.id ?? "")", sid: s.sid, chat: s.name, tool: t?.name ?? "", title: reason(s),
                           detail: t?.detail ?? "Open the chat to answer", held: nil, session: s))
        }
        return out
    }

    init() {
        poll()
        reloadLists()
        startGate()
        watchFiles()
        // The file watch catches every change at once; this also notices a chat whose process quit.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func poll() {
        let now = Date()
        if auto.values.contains(where: { $0 <= now }) { auto = auto.filter { $0.value > now } }
        guard !polling else { again = true; return }
        polling = true
        let engine = engine
        io.async {
            let snap = engine.snapshot()
            Task { @MainActor in
                self.polling = false
                if snap != self.sessions { self.sessions = snap }
                self.settleHeld()
                if self.again { // catch up on what changed meanwhile, at most ten times a second
                    self.again = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self.poll() } }
                }
            }
        }
    }

    /// Drops held requests you already answered in the chat, so ClaudePet never shows a stale Allow / Deny.
    private func settleHeld() {
        for h in held {
            var w = watches[h.id] ?? HeldWatch()
            let gone = settledElsewhere(h, sessions.first { $0.sid == h.sid }, &w)
            watches[h.id] = w
            if gone { answer(h, nil) }
        }
        watches = watches.filter { id, _ in held.contains { $0.id == id } }
    }

    /// Re-reads the chats the moment Claude writes a session file or a transcript line.
    private func watchFiles() {
        let paths = [claudeDir.appendingPathComponent("sessions").path, claudeDir.appendingPathComponent("projects").path] as CFArray
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let store = Unmanaged<Store>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { store.poll() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, callback, &ctx, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, flags)
        else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    func reloadLists() {
        io.async {
            let s = loadSkills(), c = loadConnectors()
            Task { @MainActor in self.skills = s; self.connectors = c }
        }
    }

    private func startGate() {
        try? FileManager.default.createDirectory(at: gateDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard let server = gateListen(gatePath) else { return }
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(server, nil, nil)
                if c < 0 { if errno == EINTR { continue } else { break } }
                setTimeout(c, 2) // a client that never sends can't stall the loop
                guard peerIsSelf(c), let line = readLine(c),
                      let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { close(c); continue }
                Task { @MainActor in self?.hold(c, o) }
            }
        }
    }

    private func hold(_ fd: Int32, _ o: [String: Any]) {
        let sid = o["session_id"] as? String ?? ""
        if !sid.isEmpty, let until = auto[sid], until > Date() {
            autoCount[sid, default: 0] += 1
            writeLine(fd, Data("allow".utf8))
            close(fd)
            return
        }
        nextHeld += 1
        let name = o["tool"] as? String ?? "Tool"
        let h = Held(id: nextHeld, sid: sid, cwd: o["cwd"] as? String ?? "",
                     tool: Tool(id: "held-\(nextHeld)",
                                name: name.hasPrefix("mcp__") ? (name.components(separatedBy: "__").last ?? name) : name,
                                detail: o["detail"] as? String ?? ""),
                     since: Date(), brief: o["brief"] as? String ?? "")
        // The hook going away (its timeout, or the turn was stopped) closes the socket: drop the request.
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in
            var b: UInt8 = 0
            if recv(fd, &b, 1, MSG_PEEK) <= 0 { MainActor.assumeIsolated { self?.answer(h, nil) } }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        heldConns[h.id] = (fd, src)
        held.append(h)
        NSSound(named: "Glass")?.play() // the app's own alert is held back too, so make a sound
    }

    /// "allow", "deny", "pass" (show Claude's normal prompt), or nil when the hook is already gone.
    func answer(_ h: Held, _ reply: String?) {
        guard let conn = heldConns.removeValue(forKey: h.id) else { return }
        if let reply { writeLine(conn.fd, Data(reply.utf8)) }
        conn.src.cancel()
        held.removeAll { $0.id == h.id }
    }

    /// Auto-allow a chat's requests for `duration` seconds (.infinity = until you stop it), or nil to stop.
    /// Switching it on also allows what that chat is already waiting on here.
    func setAuto(_ sid: String, for duration: TimeInterval?) {
        guard !sid.isEmpty else { return }
        auto[sid] = duration.map { $0 == .infinity ? .distantFuture : Date().addingTimeInterval($0) }
        guard duration != nil else { return }
        autoCount[sid] = 0
        for h in held where h.sid == sid {
            answer(h, "allow")
            autoCount[sid, default: 0] += 1
        }
    }

    private var colorIndex: [String: Int] = [:]

    /// One colour per chat, kept for the app's run and not shared with another open chat.
    func color(_ sid: String) -> NSColor {
        if let i = colorIndex[sid] { return Palette.chats[i] }
        let open = Set(sessions.map(\.sid)).union(held.map(\.sid))
        let taken = Set(colorIndex.filter { open.contains($0.key) }.values)
        let i = Palette.chats.indices.first { !taken.contains($0) } ?? colorIndex.count % Palette.chats.count
        colorIndex[sid] = i
        return Palette.chats[i]
    }

    func open(_ s: Session?) {
        if let host = s?.host, let url = URL(string: "claude://code/continue?session=\(host)&source=dock_menu") {
            NSWorkspace.shared.open(url)
        } else if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundle) {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        }
    }
}

let claudeBundle = "com.anthropic.claudefordesktop"

// MARK: - Pet (pixel art, drawn in code)

enum Mood { case idle, walk, alert, happy, cool }

enum Pet {
    static let base = [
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
    ]
    static let palette: [Character: NSColor] = [
        "O": NSColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1), // Claude orange
        "E": NSColor(red: 0.12, green: 0.11, blue: 0.10, alpha: 1),
        "W": .white,
        "P": NSColor(red: 0.95, green: 0.63, blue: 0.55, alpha: 1),
        "S": NSColor(red: 1, green: 0.9, blue: 0.7, alpha: 1),
        "R": NSColor(red: 1, green: 0.3, blue: 0.3, alpha: 1),
        "K": .black,
    ]

    static func sprite(_ mood: Mood, _ f: Int) -> [String] {
        var r = base
        switch mood {
        case .idle:
            if f % 18 == 17 { r[5] = ".OOOOOOOOOOO." } // blink
        case .walk:
            if f % 2 == 1 { r[10] = "...O.O.O.O..." }
            if f % 24 == 23 { r[5] = ".OOOOOOOOOOO." }
        case .alert:
            r[0] = f % 2 == 0 ? "......R......" : "......S......" // antenna flashes
            r[8] = ".OOOOOEOOOOO."
            if f % 2 == 1 { r[10] = "...O.O.O.O..." }
        case .happy:
            r[5] = ".OOEOOOOOEOO."
            r[6] = ".OEOEOOOEOEO."
            r[8] = ".OOOEOOOEOOO."
            r[9] = "..OOOEEEOOO.."
        case .cool: // sunglasses: auto-allow is on, you're out
            r[5] = ".KKKKKKKKKKK."
            r[6] = ".OKKKOOOKKKO."
            r[8] = ".OOOEOOOEOOO."
            r[9] = "..OOOEEEOOO.."
        }
        return r
    }

    static func image(_ mood: Mood, _ f: Int, lift: CGFloat = 0, badge: String? = nil,
                      badgeColor: NSColor = .systemOrange) -> NSImage {
        let rows = sprite(mood, f)
        let size = NSSize(width: 32, height: 30)
        return NSImage(size: size, flipped: true) { _ in
            let px: CGFloat = 2
            let ox = (size.width - 13 * px) / 2 - (badge == nil ? 0 : 3)
            let oy = size.height - 11 * px - 1 - lift
            for (y, row) in rows.enumerated() {
                for (x, c) in row.enumerated() {
                    guard let color = palette[c] else { continue }
                    color.setFill()
                    NSRect(x: ox + CGFloat(x) * px, y: oy + CGFloat(y) * px, width: px, height: px).fill()
                }
            }
            if let badge {
                let r = NSRect(x: size.width - 13, y: 0, width: 13, height: 13)
                badgeColor.setFill()
                NSBezierPath(ovalIn: r).fill()
                let s = NSAttributedString(string: badge, attributes: [.font: NSFont.boldSystemFont(ofSize: 9),
                                                                       .foregroundColor: NSColor.white])
                let b = s.size()
                s.draw(at: NSPoint(x: r.midX - b.width / 2, y: r.midY - b.height / 2))
            }
            return true
        }
    }
}

final class PetModel: ObservableObject {
    @Published var mood = Mood.idle
    @Published var entered = Date.distantPast // when it last walked in
    @Published var happyUntil = Date.distantPast
}

struct PetView: View {
    @ObservedObject var m: PetModel

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24)) { ctx in
            let now = ctx.date.timeIntervalSinceReferenceDate
            let t = ctx.date.timeIntervalSince(m.entered)
            let walkIn = t >= 0 && t < 1
            let mood: Mood = ctx.date < m.happyUntil ? .happy : walkIn ? .walk : m.mood
            let speed: Double = mood == .walk ? 8 : mood == .alert ? 6 : 3
            let lift = mood == .alert ? abs(sin(now * 7)) * 5 : mood == .happy ? abs(sin(now * 11)) * 6 : 0
            Image(nsImage: Pet.image(mood, Int(now * speed), lift: CGFloat(lift)))
                .offset(x: walkIn ? CGFloat(-44 * (1 - t)) : 0)
        }
        .frame(width: 36, height: 30)
        .clipped()
    }
}

// MARK: - Two-line text with a scrolling second line (the exact command, file or question)

final class TextModel: ObservableObject {
    @Published var title = "" // the chat
    @Published var tint = Color.orange
    @Published var dot = false // chat colour dot before the title
    @Published var verb = "" // "Run", "Write", ...
    @Published var key = "" // the main thing, highlighted
    @Published var keyColor = Palette.accent.ui
    @Published var detail = "" // the exact command / file / question
    @Published var started = Date()
}

/// One line of monospaced text that scrolls when it doesn't fit.
/// Every character of the monospaced system font is equally wide at every weight, so text is measured by count.
/// The font is made once: making one per redraw crashed the app when the system briefly handed back none.
let monoAdvance: CGFloat = {
    let w = NSFont.monospacedSystemFont(ofSize: 100, weight: .regular).maximumAdvancement.width / 100
    return w > 0 ? w : 0.618
}()
func monoWidth(_ s: String, _ size: CGFloat) -> CGFloat { CGFloat(s.count) * size * monoAdvance }

struct Marquee: View {
    let text: String
    let size: CGFloat
    let width: CGFloat
    let started: Date

    var body: some View {
        let w = monoWidth(text, size)
        Group {
            if w <= width {
                Text(text).fixedSize()
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                    let t = max(0, ctx.date.timeIntervalSince(started) - 1.5) // read the start, then scroll
                    let x = -CGFloat((t * 45).truncatingRemainder(dividingBy: Double(w + 60)))
                    HStack(spacing: 60) { Text(text); Text(text) }.fixedSize().offset(x: x)
                }
            }
        }
        .font(.system(size: size, design: .monospaced))
        .frame(width: max(30, width), alignment: .leading)
        .clipped()
    }
}

struct TextBlock: View {
    @ObservedObject var m: TextModel

    var body: some View {
        GeometryReader { g in content(box: g.size.width) }.frame(height: 30)
    }

    // Monospaced throughout: the Touch Bar draws proportional text wider than SwiftUI measures it.
    @ViewBuilder func content(box: CGFloat) -> some View {
        let mono = { (s: String, size: CGFloat, _: NSFont.Weight) in monoWidth(s, size) }
        let head = HStack(spacing: 4) {
            if m.dot { Circle().fill(m.tint).frame(width: 7, height: 7) }
            Text(m.title).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(m.tint).fixedSize()
        }
        let titleW = mono(m.title, 10, .bold) + (m.dot ? 11 : 0)
        let verb = Text(m.verb).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Palette.muted.ui).fixedSize()
        VStack(alignment: .leading, spacing: 1) {
            if m.key.isEmpty { // nothing to sum up: the text itself is the message
                head
                HStack(spacing: 6) {
                    if !m.verb.isEmpty { verb }
                    Marquee(text: m.detail, size: 12, width: box - (m.verb.isEmpty ? 0 : mono(m.verb, 11, .medium) + 6), started: m.started)
                        .foregroundStyle(Palette.text.ui)
                }
            } else { // chat + exact text up top, the key words big below
                HStack(spacing: 6) {
                    head
                    Marquee(text: m.detail, size: 10, width: box - titleW - 6, started: m.started).foregroundStyle(Palette.muted.ui)
                }
                HStack(spacing: 6) {
                    if !m.verb.isEmpty { verb }
                    Text(m.key).font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(m.keyColor).fixedSize()
                        .padding(.horizontal, 5)
                        .background(m.keyColor.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                }
            }
        }
        .frame(width: box, height: 30, alignment: .leading)
    }
}

// MARK: - Touch Bar

/// Private Touch Bar calls (DFRFoundation and NSTouchBar's system-modal bar), the same ones Touch Bar utilities use.
enum SystemBar {
    static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY)
    static let addTray = NSSelectorFromString("addSystemTrayItem:")
    static let presentSel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
    static let minimizeSel = NSSelectorFromString("minimizeSystemModalTouchBar:")

    static var available: Bool {
        dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") != nil
            && (NSTouchBarItem.self as AnyObject).responds(to: addTray)
            && (NSTouchBar.self as AnyObject).responds(to: presentSel)
            && (NSTouchBar.self as AnyObject).responds(to: minimizeSel)
    }

    static func addToControlStrip(_ item: NSTouchBarItem) {
        typealias Presence = @convention(c) (CFString, Bool) -> Void
        typealias CloseBox = @convention(c) (Bool) -> Void
        _ = (NSTouchBarItem.self as AnyObject).perform(addTray, with: item)
        if let f = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") {
            unsafeBitCast(f, to: Presence.self)(item.identifier.rawValue as CFString, true)
        }
        if let f = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") { unsafeBitCast(f, to: CloseBox.self)(true) }
    }

    static let placedSel = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")

    /// Placement 1 = the whole width (the control strip steps aside until you close the bar).
    static func present(_ bar: NSTouchBar, tray: NSTouchBarItem.Identifier) {
        typealias Placed = @convention(c) (AnyObject, Selector, NSTouchBar, Int, NSString) -> Void
        if let m = class_getClassMethod(NSTouchBar.self, placedSel) {
            unsafeBitCast(method_getImplementation(m), to: Placed.self)(NSTouchBar.self, placedSel, bar, 1, tray.rawValue as NSString)
        } else {
            _ = (NSTouchBar.self as AnyObject).perform(presentSel, with: bar, with: tray.rawValue)
        }
    }

    static func minimize(_ bar: NSTouchBar) { _ = (NSTouchBar.self as AnyObject).perform(minimizeSel, with: bar) }
}

@MainActor
final class ActionButton: NSButton {
    var onTap: @MainActor () -> Void = {}

    convenience init(_ title: String, _ symbol: String? = nil, _ color: NSColor? = nil, width: CGFloat? = nil,
                     _ onTap: @escaping @MainActor () -> Void) {
        self.init(frame: .zero)
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        self.title = title
        bezelStyle = .rounded
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        bezelColor = color
        self.onTap = onTap
        target = self
        action = #selector(fire)
    }

    @objc func fire() { onTap() }
}

/// Scrolling strip of tappable chips (chats, skills, connectors).
@MainActor
final class ListSource: NSObject, NSScrubberDataSource, NSScrubberFlowLayoutDelegate {
    struct Item {
        let text: String
        let color: NSColor
        var dot: NSColor? = nil // chat colour, same as on its requests
        let tap: @MainActor () -> Void
        var label: String { dot == nil ? text : "● " + text }
    }
    static let itemId = NSUserInterfaceItemIdentifier("chip")
    static let font = NSFont.systemFont(ofSize: 14, weight: .medium)
    var items: [Item] = []

    func numberOfItems(for scrubber: NSScrubber) -> Int { items.count }

    func scrubber(_ scrubber: NSScrubber, viewForItemAt i: Int) -> NSScrubberItemView {
        let v = scrubber.makeItem(withIdentifier: Self.itemId, owner: nil) as! NSScrubberTextItemView
        v.title = items[i].text
        v.textField.font = Self.font
        v.textField.textColor = .white
        if let dot = items[i].dot {
            let a = NSMutableAttributedString(string: items[i].label, attributes: [.font: Self.font, .foregroundColor: NSColor.white])
            a.addAttribute(.foregroundColor, value: dot, range: NSRange(location: 0, length: 1))
            v.textField.attributedStringValue = a
        }
        v.wantsLayer = true
        v.layer?.cornerRadius = 7
        v.layer?.backgroundColor = items[i].color.cgColor
        return v
    }

    nonisolated func scrubber(_ scrubber: NSScrubber, layout: NSScrubberFlowLayout, sizeForItemAt i: Int) -> NSSize {
        MainActor.assumeIsolated {
            NSSize(width: (items[i].label as NSString).size(withAttributes: [.font: Self.font]).width + 26, height: 30)
        }
    }

    func scrubber(_ scrubber: NSScrubber, didSelectItemAt i: Int) {
        scrubber.selectedIndex = -1
        if items.indices.contains(i) { items[i].tap() }
    }
}

/// Typing into the chat you're in needs Accessibility access; without it the text goes to the clipboard.
@MainActor
func canPostKeys() -> Bool {
    if AXIsProcessTrusted() { return true }
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    return false
}

@MainActor
func typeText(_ s: String) {
    guard canPostKeys() else {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        return
    }
    var units = Array(s.utf16)[...]
    while !units.isEmpty {
        let chunk = Array(units.prefix(16))
        units = units.dropFirst(16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            e?.post(tap: .cghidEventTap)
        }
    }
}

@MainActor
func pressKey(_ code: CGKeyCode) {
    guard canPostKeys() else { return }
    for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap) }
}

@MainActor
final class TouchBarUI: NSObject, NSTouchBarDelegate {
    enum Mode: Equatable { case asks, home, chat(String) }

    let store: Store
    let tray = NSCustomTouchBarItem(identifier: .init("dev.claudepet.pet"))
    let petButton = NSButton(image: Pet.image(.idle, 0), target: nil, action: nil)
    let bar = NSTouchBar()
    let row = NSStackView()
    let pet = PetModel()
    let text = TextModel()
    let tabs = NSSegmentedControl(labels: ["Chats", "Skills", "Connectors"], trackingMode: .selectOne, target: nil, action: nil)
    let list = NSScrubber()
    let source = ListSource()
    var mode = Mode.home
    var askIndex = 0
    var currentKey: String? // the request on screen; new ones from other chats never replace it under your finger
    var shownKey: String?
    var noticeUntil = Date.distantPast // "auto-allow is on" confirmation after Allow 1h
    var notice = ("", "")
    var seenAsks: Set<String> = []
    var quietUntil: [String: Date] = [:] // chats you sent to answer in the app: don't pop up again for them
    var lastSig = ""
    var listSig = ""
    var frame = 0
    var sub: AnyCancellable?

    init(store: Store) {
        self.store = store
        super.init()
        petButton.isBordered = false
        petButton.imagePosition = .imageOnly
        petButton.target = self
        petButton.action = #selector(petTapped)
        tray.view = petButton
        bar.delegate = self
        bar.defaultItemIdentifiers = [.init("dev.claudepet.row")]
        row.orientation = .horizontal
        row.spacing = 8
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.selectedSegment = 1
        list.register(NSScrubberTextItemView.self, forItemIdentifier: ListSource.itemId)
        list.dataSource = source
        list.delegate = source
        list.mode = .free
        list.selectionBackgroundStyle = .roundedBackground
        list.showsAdditionalContentIndicators = true
        let layout = NSScrubberFlowLayout()
        layout.itemSpacing = 6
        list.scrubberLayout = layout
        row.widthAnchor.constraint(equalToConstant: 1000).isActive = true // 1004pt bar, full-width placement
        list.setContentHuggingPriority(.init(1), for: .horizontal)
        list.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        SystemBar.addToControlStrip(tray)
        sub = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appChanged() }
        }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.animateTray() }
        }
        refresh()
        appChanged()
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = row
        return item
    }

    func color(_ sid: String) -> NSColor { store.color(sid) }

    var claudeFront: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == claudeBundle }
    func show() { SystemBar.present(bar, tray: tray.identifier) }
    func hide() { SystemBar.minimize(bar) }

    @objc func petTapped() {
        store.seenAt = Date()
        mode = store.asks.isEmpty ? .home : .asks
        currentKey = (store.asks.first { $0.held != nil } ?? store.asks.first)?.key // Allow / Deny first
        shownKey = nil
        render()
        show()
    }

    @objc func tabChanged() { render() }

    /// In the Claude app: skills and connectors strip, ready to type. Elsewhere: out of the way.
    func appChanged() {
        guard store.asks.isEmpty else { return }
        if claudeFront {
            mode = .home
            tabs.selectedSegment = 1
            render()
            show()
        } else {
            hide()
        }
    }

    func refresh() {
        let asks = store.asks
        let now = Date()
        let fresh = asks.firstIndex { !seenAsks.contains($0.key) && (quietUntil[$0.sid] ?? .distantPast) < now }
        seenAsks = Set(asks.map(\.key))
        if let fresh {
            pet.entered = now // walk in
            let reading = asks.first { $0.key == currentKey }
            // Jump to the new one, unless you're reading another you can answer here.
            if mode != .asks || reading == nil || (reading?.held == nil && asks[fresh].held != nil) {
                mode = .asks
                askIndex = fresh
                currentKey = asks[fresh].key
                shownKey = nil
                render()
                show()
                return
            } // else: keep the one you're reading; the next button now counts the new one
        }
        if mode == .asks && asks.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in MainActor.assumeIsolated { self?.settle() } }
        }
        render()
    }

    func settle() {
        guard mode == .asks, store.asks.isEmpty else { return }
        mode = .home
        tabs.selectedSegment = 1
        render()
        if !claudeFront { hide() }
    }

    func animateTray() {
        frame += 1
        let asks = store.asks.count, unread = store.unread
        let mood: Mood = asks > 0 ? .alert : !store.auto.isEmpty ? .cool : !store.working.isEmpty ? .walk : .idle
        let lift: CGFloat = mood == .alert ? (frame % 2 == 0 ? 4 : 0) : mood == .walk ? CGFloat(frame % 2) : 0
        petButton.image = Pet.image(mood, frame, lift: lift,
                                    badge: asks > 0 ? "\(asks)" : unread > 0 ? "\(unread)" : nil,
                                    badgeColor: asks > 0 ? Palette.accentFill : Palette.control)
    }

    /// The two-line text, stretched into whatever room the buttons leave.
    func textView() -> NSView {
        let v = NSHostingView(rootView: TextBlock(m: text))
        v.sizingOptions = []
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    func setText(_ title: String, _ tint: NSColor, dot: Bool = false, verb: String = "", key: String = "",
                 keyColor: NSColor = Palette.accent, _ detail: String) {
        let flat = detail.replacingOccurrences(of: "\n", with: "  ⏎  ")
        if text.title != title || text.detail != flat { text.started = Date() }
        text.title = title
        text.tint = Color(nsColor: tint)
        text.dot = dot
        text.verb = verb
        text.key = key
        text.keyColor = Color(nsColor: keyColor)
        text.detail = flat
    }

    func render() {
        let asks = store.asks
        pet.mood = !asks.isEmpty ? .alert : !store.auto.isEmpty ? .cool : !store.working.isEmpty ? .walk : .idle
        let petView = NSHostingView(rootView: PetView(m: pet))
        let close = ActionButton("", "xmark") { [weak self] in // full width hides the system close box
            self?.mode = .home
            self?.render()
            self?.hide()
        }
        var views: [NSView] = [close, petView]
        var sig = ""

        switch mode {
        case .asks where asks.isEmpty:
            if noticeUntil > Date() {
                setText(notice.0, Palette.accent, key: "Auto-allow on", keyColor: Palette.accent, notice.1)
            } else {
                setText("All answered", Palette.accent, "Nothing is waiting on you")
            }
            views.append(textView())
            sig = "done"

        case .asks:
            if let k = currentKey, let i = asks.firstIndex(where: { $0.key == k }) { askIndex = i }
            askIndex = min(askIndex, asks.count - 1)
            let a = asks[askIndex]
            currentKey = a.key
            let hl = headline(a.tool, a.detail)
            var buttons: [NSView]
            if let h = a.held {
                buttons = [
                    ActionButton("Allow", "checkmark", Palette.allowFill, width: 86) { [weak self] in
                        self?.pet.happyUntil = Date() + 1.2
                        self?.store.answer(h, "allow")
                    },
                    ActionButton("Deny", "xmark", Palette.riskFill, width: 80) { [weak self] in self?.store.answer(h, "deny") },
                    // Allows this request and every request from this chat for the next hour.
                    ActionButton("Allow 1h", "clock", Palette.control, width: 104) { [weak self] in
                        guard let self else { return }
                        self.pet.happyUntil = Date() + 1.5
                        self.notice = (a.chat, "Allowed. This chat's requests go through until "
                                       + (Date() + 3600).formatted(date: .omitted, time: .shortened))
                        self.noticeUntil = Date() + 2.5
                        self.store.setAuto(h.sid, for: 3600)
                    },
                    ActionButton("", "arrow.up.forward.app", width: 46) { [weak self] in self?.inChat(a) }, // answer in the chat
                ]
            } else {
                buttons = [ActionButton("Open chat", "arrow.up.forward.app", Palette.accentFill) { [weak self] in self?.inChat(a) }]
            }
            if asks.count > 1 { // next button names the next chat, in its colour
                let next = asks[(askIndex + 1) % asks.count]
                let name = next.chat.count > 11 ? next.chat.prefix(10) + "…" : next.chat
                let nextButton = ActionButton("", "chevron.right", Palette.control) { [weak self] in
                    guard let self else { return }
                    let all = self.store.asks
                    guard !all.isEmpty else { return }
                    self.askIndex = (self.askIndex + 1) % all.count
                    self.currentKey = all[self.askIndex].key
                    self.render()
                }
                // "+3 ● Story pal…": three more waiting, the next one is from this chat
                let label = NSMutableAttributedString(string: "+\(asks.count - 1) ", attributes: [.foregroundColor: Palette.text])
                label.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: color(next.sid)]))
                label.append(NSAttributedString(string: String(name), attributes: [.foregroundColor: Palette.text]))
                nextButton.attributedTitle = label
                nextButton.imagePosition = .imageLeading
                buttons.append(nextButton)
            }
            setText(a.chat, color(a.sid), dot: true, verb: a.tool.isEmpty ? a.title : hl.verb, key: hl.key,
                    keyColor: hl.risky ? Palette.risk : Palette.accent, a.detail)
            views.append(textView())
            views += buttons
            sig = "ask|\(a.key)|\(askIndex)/\(asks.count)|\(a.detail)"
            if a.key != shownKey { // a different request just slid in: ignore taps for a moment
                shownKey = a.key
                let controls = buttons.compactMap { $0 as? NSButton }
                controls.forEach { $0.isEnabled = false }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    MainActor.assumeIsolated { controls.forEach { $0.isEnabled = true } }
                }
            }

        case .home:
            let esc = ActionButton("esc") { pressKey(53) }
            source.items = homeItems(tabs.selectedSegment)
            let s = "\(tabs.selectedSegment)|" + source.items.map(\.text).joined(separator: "|")
            if s != listSig { listSig = s; list.reloadData() }
            views += [esc, tabs, list]
            sig = "home|\(s)"

        case .chat(let sid):
            guard let s = store.sessions.first(where: { $0.sid == sid }) else { mode = .home; return render() }
            let back = ActionButton("", "chevron.left") { [weak self] in self?.mode = .home; self?.render() }
            var buttons: [NSView] = [ActionButton("Open", "arrow.up.forward.app") { [weak self] in self?.store.open(s) }]
            if store.auto[sid] != nil {
                let n = store.autoCount[sid] ?? 0
                buttons.append(ActionButton("Stop auto-allow" + (n > 0 ? " · \(n) allowed" : ""), "hand.raised.fill", Palette.riskFill) {
                    [weak self] in self?.store.setAuto(sid, for: nil)
                })
            } else {
                buttons += [
                    ActionButton("Allow 1h", "clock", Palette.control) { [weak self] in self?.store.setAuto(sid, for: 3600) },
                    ActionButton("4h", nil, Palette.control) { [weak self] in self?.store.setAuto(sid, for: 4 * 3600) },
                    ActionButton("Until I stop", nil, Palette.control) { [weak self] in self?.store.setAuto(sid, for: .infinity) },
                ]
            }
            let (word, line, tint) = describe(s)
            setText(s.name, color(sid), dot: true, key: word, keyColor: tint, line)
            views = [close, back, petView, textView()] + buttons
            sig = "chat|\(sid)|\(word)|\(line)|\(store.auto[sid].map { "\($0)" } ?? "")|\(store.autoCount[sid] ?? 0)"
        }

        guard sig != lastSig else { return }
        lastSig = sig
        row.setViews(views, in: .leading)
    }

    func inChat(_ a: Ask) {
        quietUntil[a.sid] = Date() + 120
        if let h = a.held { store.answer(h, "pass") } // hand it to the app's own prompt
        store.open(a.session)
        mode = .home
        render()
        hide()
    }

    func describe(_ s: Session) -> (String, String, NSColor) {
        var parts: [String] = []
        if let until = store.auto[s.sid] {
            parts.append(until == .distantFuture ? "Auto-allow on" : "Auto-allow until \(until.formatted(date: .omitted, time: .shortened))")
        }
        let word: String, tint: NSColor
        if store.heldIds.contains(s.sid) || s.status == "waiting" {
            (word, tint) = ("Waiting", Palette.accent)
            parts.append(reason(s) + (s.pending.first.map { " · \($0.name): \($0.detail)" } ?? ""))
        } else if s.status == "busy" {
            (word, tint) = ("Working", Palette.working)
            parts += s.activity.map { ["\($0.name): \($0.detail)"] } ?? []
        } else {
            (word, tint) = ("Your turn", Palette.muted)
            parts.append("replied \(ago(s.since)) ago")
        }
        parts.append(s.folder)
        return (word, parts.joined(separator: "   "), tint)
    }

    func homeItems(_ tab: Int) -> [ListSource.Item] {
        switch tab {
        case 0:
            let held = store.heldIds
            func rank(_ s: Session) -> Int { held.contains(s.sid) || s.status == "waiting" ? 0 : s.status == "idle" ? 1 : 2 }
            let chats = store.sessions.sorted { (rank($0), $1.since) < (rank($1), $0.since) }
            return chats.map { s in
                let fill = [Palette.accentFill, Palette.raised, Palette.control][rank(s)] // waiting / your turn / working
                let name = s.name.count > 30 ? s.name.prefix(29) + "…" : s.name
                return .init(text: "\(name)" + (store.auto[s.sid] != nil ? "  · auto" : ""), color: fill, dot: self.color(s.sid)) { [weak self] in
                    self?.mode = .chat(s.sid)
                    self?.render()
                }
            } + [.init(text: "Quit ClaudePet", color: Palette.raised) { NSApp.terminate(nil) }]
        case 1:
            let inUse = Set(store.sessions.flatMap(\.skills))
            let skills = store.skills.sorted { (inUse.contains($0.name) ? 0 : 1, $0.name) < (inUse.contains($1.name) ? 0 : 1, $1.name) }
            return skills.map { k in
                .init(text: "/" + (k.name.split(separator: ":").last.map(String.init) ?? k.name),
                      color: inUse.contains(k.name) ? Palette.accentFill : Palette.raised) { typeText("/\(k.name) ") }
            }
        default:
            return store.connectors.map { c in .init(text: c, color: Palette.raised) { typeText(c + " ") } }
        }
    }
}

// MARK: - Palette (zinc neutrals, one warm accent; red and green only mean risky and allow)

enum Palette {
    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    static let base = rgb(0x09090B) // zinc-950
    static let surface = rgb(0x18181B) // zinc-900
    static let raised = rgb(0x27272A) // zinc-800
    static let control = rgb(0x3F3F46) // zinc-700
    static let text = rgb(0xFAFAFA) // zinc-50
    static let muted = rgb(0xA1A1AA) // zinc-400
    static let line = NSColor.white.withAlphaComponent(0.08)
    static let accent = rgb(0xFDBA74) // warm accent, for text and marks on dark
    static let accentFill = rgb(0xA8532E) // terracotta, under light text
    static let risk = rgb(0xFCA5A5)
    static let riskFill = rgb(0xB91C1C)
    static let allowFill = rgb(0x15803D)
    static let working = rgb(0x86EFAC)
    /// Chat identity dots: light enough to read on the dark surfaces; no two open chats share one.
    static let chats: [NSColor] = [0x7DD3FC, 0x6EE7B7, 0xFCD34D, 0xFDA4AF, 0xBEF264, 0x5EEAD4, 0xF9A8D4, 0xD6D3D1].map(rgb)
}

extension NSColor { var ui: Color { Color(nsColor: self) } }

/// WCAG contrast ratio, for the self-check that keeps every text/fill pair readable.
func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
    func lum(_ c: NSColor) -> CGFloat {
        let c = c.usingColorSpace(.sRGB)!
        func ch(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * ch(c.redComponent) + 0.7152 * ch(c.greenComponent) + 0.0722 * ch(c.blueComponent)
    }
    let (x, y) = (lum(a), lum(b))
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
}

// MARK: - Side panel (right edge of the screen; never takes focus from the chat you're typing in)

final class SidePanel: NSPanel {
    override var canBecomeKey: Bool { true } // only for the search box: see becomesKeyOnlyIfNeeded
    override var canBecomeMain: Bool { false }
}

final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } // a click works without switching apps
    override var needsPanelToBecomeKey: Bool { false } // buttons never take the keyboard; the search box does
}

final class PanelState: ObservableObject {
    @Published var mini = UserDefaults.standard.bool(forKey: "PanelMinimised") { // shrunk to the pet bubble
        didSet { UserDefaults.standard.set(mini, forKey: "PanelMinimised") }
    }
    @Published var tab = 0 { didSet { if tab != oldValue { query = "" } } } // Chats, Skills, Connectors
    @Published var query = "" // the search box: filters the open tab
    @Published var openAtLogin = UserDefaults.standard.object(forKey: "OpenAtLogin") as? Bool ?? true {
        didSet { UserDefaults.standard.set(openAtLogin, forKey: "OpenAtLogin"); syncLoginItem() }
    }
    /// Off: Claude asks in the chat as usual, and ClaudePet only shows what's waiting.
    @Published var hookOn = UserDefaults.standard.object(forKey: "AnswerHere") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hookOn, forKey: "AnswerHere"); problem = syncHook(on: hookOn) }
    }
    @Published var problem: String?
}

struct PanelActions {
    var drag: (Bool) -> Void = { _ in } // false while moving, true when let go
    var reset: () -> Void = {}
}

struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

@MainActor
final class PanelController {
    static let width: CGFloat = 330
    let store: Store
    let state = PanelState()
    let pet = PetModel()
    let panel = SidePanel(contentRect: NSRect(x: 0, y: 0, width: PanelController.width, height: 80),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var seen: Set<String> = []
    var screen: NSScreen? // the display Claude's window is on
    /// The top-right corner where you dropped it; nil = top-right of Claude's display.
    var anchor = UserDefaults.standard.string(forKey: "PanelAnchor").map(NSPointFromString) {
        didSet { UserDefaults.standard.set(anchor.map(NSStringFromPoint), forKey: "PanelAnchor") }
    }
    var dragStart: (mouse: NSPoint, origin: NSPoint)?
    var shown = false
    var sub: AnyCancellable?

    init(store: Store) {
        self.store = store
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true // clicking a button leaves your chat the keyboard
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let act = PanelActions(drag: { [weak self] in self?.drag(ended: $0) },
                               reset: { [weak self] in self?.anchor = nil; self?.place() })
        let root = SidePanelView(pet: pet, act: act)
            .environmentObject(store)
            .environmentObject(state)
        panel.contentView = FirstClickHost(rootView: root)
        screen = claudeScreen()
        place() // shown once there's a chat; see changed()
        // the window sizes itself to its content; keep its top-right corner where it belongs
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.rejoin() }
            guard app?.bundleIdentifier == claudeBundle else { return }
            MainActor.assumeIsolated {
                guard let self, let s = claudeScreen(), s != self.screen else { return }
                self.screen = s
                self.place()
            }
        }
        // A full-screen app has a Space of its own: step back in front whenever you change Space,
        // and show up or step away as Claude opens and quits.
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rejoin() }
            }
        }
        sub = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.changed() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        changed()
    }

    /// Hangs from its top-right corner (where you dropped it, or Claude's display's corner), kept on screen.
    func place() {
        guard dragStart == nil else { return }
        let f = panel.frame
        let home = (screen ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let a = anchor ?? NSPoint(x: home.maxX - 12, y: home.maxY - 12)
        let vf = NSScreen.screens.first { $0.frame.insetBy(dx: -1, dy: -1).contains(a) }?.visibleFrame ?? home
        panel.setFrameOrigin(NSPoint(x: min(max(a.x - f.width, vf.minX), vf.maxX - f.width),
                                     y: min(max(a.y - f.height, vf.minY), vf.maxY - f.height)))
    }

    /// Follows the mouse while you drag the header or the bubble; remembers where you let go.
    func drag(ended: Bool) {
        let m = NSEvent.mouseLocation
        if ended {
            dragStart = nil
            anchor = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
            place()
            return
        }
        if dragStart == nil { dragStart = (m, panel.frame.origin) }
        if let d = dragStart { panel.setFrameOrigin(NSPoint(x: d.origin.x + m.x - d.mouse.x, y: d.origin.y + m.y - d.mouse.y)) }
    }

    func changed() {
        let keys = Set(store.asks.map(\.key))
        if !keys.subtracting(seen).isEmpty { pet.entered = Date() } // a new request: the pet walks in (minimised stays minimised)
        seen = keys
        pet.mood = !keys.isEmpty ? .alert : !store.auto.isEmpty ? .cool : !store.working.isEmpty ? .walk : .idle
        if wanted {
            show(true)
        } else if shown { // Claude closed and no chats: fade away, unless one turns up in the next few seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.wanted else { return }
                    self.show(false)
                }
            }
        }
    }

    /// Shown while Claude is open or any chat is (a chat in a terminal counts too).
    var wanted: Bool {
        !store.sessions.isEmpty || !store.held.isEmpty
            || !NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundle).isEmpty
    }

    /// Back in front on the Space you're on now, full-screen ones included.
    func rejoin() {
        changed()
        if shown { panel.orderFrontRegardless() }
    }

    func show(_ on: Bool) {
        guard on != shown else { return }
        shown = on
        if on {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            place()
        }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = on ? 1 : 0 }) { [weak self] in
            MainActor.assumeIsolated { if self?.shown == false { self?.panel.orderOut(nil) } }
        }
    }
}

/// The display showing Claude's biggest window, so the panel sits beside your chats.
func claudeScreen() -> NSScreen? {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundle).first?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
          let primary = NSScreen.screens.first else { return nil }
    let rects = list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
        .compactMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
    guard let r = rects.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
    let center = NSPoint(x: r.midX, y: primary.frame.maxY - r.midY) // window list is top-left based
    return NSScreen.screens.first { $0.frame.contains(center) }
}

struct Glass: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct Press: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct PillButton: View {
    let title: String
    let symbol: String
    let fill: NSColor
    let action: () -> Void

    init(_ title: String, _ symbol: String, fill: NSColor, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.fill = fill
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 10, weight: .bold))
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Palette.text.ui)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(fill.ui, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08)))
        }
        .buttonStyle(Press())
    }
}

struct WorkingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(Palette.working.ui).frame(width: 4, height: 4)
                        .opacity(0.3 + 0.7 * max(0, sin(t * 5 - Double(i) * 0.8)))
                }
            }
        }
    }
}

struct SidePanelView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var state: PanelState
    @ObservedObject var pet: PetModel
    let act: PanelActions
    @State private var contentHeight: CGFloat = 0
    @Namespace private var tabPill
    static let spring = Animation.spring(response: 0.45, dampingFraction: 0.82)

    var body: some View {
        Group { if state.mini { bubble } else { full } }
            .environment(\.colorScheme, .dark)
    }

    var dragToMove: some Gesture {
        DragGesture(minimumDistance: 3).onChanged { _ in act.drag(false) }.onEnded { _ in act.drag(true) }
    }

    @ViewBuilder var menu: some View {
        Button(state.mini ? "Open ClaudePet" : "Minimise") { state.mini.toggle() }
        Button("Move back to the right edge") { act.reset() }
        Toggle("Answer requests in ClaudePet", isOn: $state.hookOn)
        Toggle("Open at login", isOn: $state.openAtLogin)
        Divider()
        Button("Quit ClaudePet") { NSApp.terminate(nil) }
    }

    /// Minimised: just the pet, with a count when something needs you. Click to open, drag to move.
    var bubble: some View {
        let n = store.asks.count
        return HStack(spacing: 4) {
            PetView(m: pet)
            if n > 0 {
                Text("\(n)").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(Palette.text.ui)
                    .padding(.horizontal, 7).frame(height: 20)
                    .background(Palette.accentFill.ui, in: Capsule())
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(ZStack { Glass(); Palette.base.ui.opacity(0.78) })
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(n > 0 ? Palette.accent.ui.opacity(0.6) : Color.white.opacity(0.1)))
        .contentShape(Capsule())
        .onTapGesture { state.mini = false }
        .gesture(dragToMove)
        .contextMenu { menu }
        .help(n == 0 ? "Open ClaudePet" : n == 1 ? "1 chat needs you. Click to open" : "\(n) chats need you. Click to open")
        .fixedSize()
    }

    @ViewBuilder var full: some View {
        let asks = store.asks
        let held = store.heldIds
        let working = store.sessions.filter { $0.status == "busy" && !held.contains($0.sid) }
        let idle = store.sessions.filter { $0.status == "idle" && !held.contains($0.sid) }
        let maxBody = (NSScreen.screens.map(\.visibleFrame.height).min() ?? 800) - 110
        VStack(spacing: 0) {
            header(asks: asks.count, working: working.count)
            if let problem = state.problem {
                Text(problem)
                    .font(.system(size: 11.5)).foregroundStyle(Palette.risk.ui)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Palette.riskFill.ui.opacity(0.18))
            }
            Rectangle().fill(Palette.line.ui).frame(height: 1)
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        if !asks.isEmpty {
                            section("Needs you", asks.count) {
                                ForEach(asks, id: \.key) { a in
                                    AskCard(ask: a).transition(.asymmetric(
                                        insertion: .move(edge: .trailing).combined(with: .opacity),
                                        removal: .scale(scale: 0.94).combined(with: .opacity)))
                                }
                            }
                        }
                        let counts = [working.count + idle.count, store.skills.count, store.connectors.count]
                        tabBar(counts)
                        if counts[state.tab] > 0 {
                            SearchField(text: $state.query, prompt: ["Search chats", "Search skills", "Search connectors"][state.tab])
                        }
                        switch state.tab {
                        case 1: skillsList
                        case 2: connectorsList
                        default:
                            if asks.isEmpty && working.isEmpty && idle.isEmpty {
                                VStack(spacing: 5) {
                                    Text("No chats running").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text.ui)
                                    Text("Start a chat in Claude and it shows up here, with anything it needs from you.")
                                        .font(.system(size: 11.5)).foregroundStyle(Palette.muted.ui).multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                            }
                            let w = working.filter(matches), y = idle.filter(matches)
                            if !working.isEmpty || !idle.isEmpty, w.isEmpty, y.isEmpty { noMatch("chats") }
                            if !w.isEmpty {
                                section("Working", w.count) { ForEach(w) { ChatRow(s: $0) } }
                            }
                            if !y.isEmpty {
                                section("Your turn", y.count) { ForEach(y) { ChatRow(s: $0) } }
                            }
                        }
                    }
                    .padding(12)
                    .background(GeometryReader { g in Color.clear.preference(key: ContentHeightKey.self, value: g.size.height) })
                }
                .frame(height: min(contentHeight, maxBody))
                .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
        }
        .frame(width: PanelController.width)
        .background(ZStack { Glass(); Palette.base.ui.opacity(0.78) })
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1).padding(.horizontal, 14) }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.1)))
        .animation(Self.spring, value: asks.map(\.key))
        .animation(Self.spring, value: store.sessions.map { "\($0.sid)\($0.status)" })
        .fixedSize(horizontal: false, vertical: true)
    }

    func header(asks: Int, working: Int) -> some View {
        HStack(spacing: 10) {
            PetView(m: pet)
            VStack(alignment: .leading, spacing: 1) {
                Text(asks == 1 ? "1 chat needs you" : asks > 1 ? "\(asks) chats need you" : working > 0 ? "\(working) working" : "All quiet")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(asks > 0 ? Palette.accent.ui : Palette.text.ui)
                    .contentTransition(.numericText())
                Text("\(store.sessions.count) open \(store.sessions.count == 1 ? "chat" : "chats")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Palette.muted.ui)
            }
            Spacer()
            Button { state.mini = true } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Palette.muted.ui)
                    .frame(width: 26, height: 26)
                    .background(Palette.raised.ui, in: Circle())
            }
            .buttonStyle(Press())
            .help("Minimise to a bubble")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .gesture(dragToMove)
        .contextMenu { menu }
        .help("Drag to move")
    }

    func tabBar(_ counts: [Int]) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(["Chats", "Skills", "Connectors"].enumerated()), id: \.offset) { i, title in
                Button { withAnimation(Self.spring) { state.tab = i } } label: {
                    HStack(spacing: 4) {
                        Text(title).font(.system(size: 12, weight: .semibold))
                        Text("\(counts[i])").font(.system(size: 11, design: .monospaced)).opacity(0.7)
                    }
                    .foregroundStyle(state.tab == i ? Palette.text.ui : Palette.muted.ui)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background {
                        if state.tab == i { Capsule().fill(Palette.control.ui).matchedGeometryEffect(id: "tab", in: tabPill) }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(Press())
            }
        }
        .padding(3)
        .background(Palette.surface.ui, in: Capsule())
    }

    /// The search box's words, lowercased; every one must appear somewhere in `fields`.
    func found(_ fields: String...) -> Bool {
        let words = state.query.lowercased().split(whereSeparator: \.isWhitespace)
        let text = fields.joined(separator: " ").lowercased()
        return words.allSatisfy { text.contains($0) }
    }

    func matches(_ s: Session) -> Bool { found(s.name, s.folder, s.activity?.detail ?? "") }

    func noMatch(_ what: String) -> some View {
        Text("No \(what) match \u{201C}\(state.query)\u{201D}")
            .font(.system(size: 11.5)).foregroundStyle(Palette.muted.ui)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
    }

    /// Every installed skill, the ones your open chats use first. Click to type `/name ` into the chat.
    var skillsList: some View {
        let inUse = Set(store.sessions.flatMap(\.skills))
        let skills = store.skills.filter { found($0.name, $0.summary) }.sorted { (inUse.contains($0.name) ? 0 : 1, $0.name) < (inUse.contains($1.name) ? 0 : 1, $1.name) }
        return VStack(alignment: .leading, spacing: 6) {
            if skills.isEmpty, !store.skills.isEmpty { noMatch("skills") } else {
                Text(store.skills.isEmpty ? "No skills found" : "Click one to type it into your chat")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted.ui)
            }
            ForEach(Array(stride(from: 0, to: skills.count, by: 2)), id: \.self) { i in
                HStack(spacing: 6) {
                    ForEach(skills[i..<min(i + 2, skills.count)]) { k in
                        chip("/" + (k.name.split(separator: ":").last.map(String.init) ?? k.name), lit: inUse.contains(k.name),
                             help: k.summary.isEmpty ? k.name : "\(k.name)\n\(k.summary)") { insertIntoChat("/\(k.name) ") }
                    }
                    if i + 1 >= skills.count { Spacer().frame(maxWidth: .infinity) }
                }
            }
        }
    }

    var connectorsList: some View {
        let list = store.connectors.filter { found($0) }
        return VStack(alignment: .leading, spacing: 6) {
            if !store.connectors.isEmpty && list.isEmpty { noMatch("connectors") } else {
                Text(store.connectors.isEmpty ? "No connectors found" : "Click one to type its name into your chat")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted.ui)
            }
            ForEach(list, id: \.self) { c in chip(c, lit: false, help: c) { insertIntoChat(c + " ") } }
        }
    }

    func chip(_ text: String, lit: Bool, help: String, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Text(text)
                .font(.system(size: 11.5, weight: lit ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(lit ? Palette.accent.ui : Palette.text.ui)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(lit ? Palette.accent.ui.opacity(0.14) : Palette.surface.ui,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(Press())
        .help(help)
    }

    func section<C: View>(_ title: String, _ n: Int, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.muted.ui)
                Text("\(n)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted.ui.opacity(0.7))
            }
            content()
        }
    }
}

/// Click to type; Esc clears it. The panel has the keyboard only while this box does.
struct SearchField: View {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.muted.ui)
            TextField("", text: $text, prompt: Text(prompt).foregroundColor(Palette.muted.ui))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(Palette.text.ui)
                .focused($focused)
                .onExitCommand { // Esc clears; Esc again hands the keyboard back to your chat
                    if !text.isEmpty { text = ""; return }
                    focused = false
                    giveBackKeyboard()
                }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.muted.ui)
                }
                .buttonStyle(Press())
                .help("Clear")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(Palette.surface.ui, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(focused ? Palette.accent.ui.opacity(0.55) : Color.white.opacity(0.08)))
        .contentShape(Rectangle())
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { n in
            if n.object is SidePanel { focused = false } // you clicked back into your chat
        }
        .simultaneousGesture(TapGesture().onEnded {
            sidePanel?.makeKey() // the one time the panel takes the keyboard: you clicked here to type
            focused = true
        })
    }
}

var sidePanel: NSWindow? { NSApp.windows.first { $0 is SidePanel } }

/// The panel never activates ClaudePet, so the app you were typing in is still the active one;
/// stepping the panel out and back in hands that app its keyboard again.
func giveBackKeyboard() {
    guard let p = sidePanel, p.isKeyWindow else { return }
    p.orderOut(nil)
    p.orderFrontRegardless()
}

struct AskCard: View {
    @EnvironmentObject var store: Store
    let ask: Ask
    @State private var breathe = false

    var body: some View {
        let hl = headline(ask.tool, ask.detail)
        let tint = hl.risky ? Palette.risk : Palette.accent
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(store.color(ask.sid).ui).frame(width: 8, height: 8)
                Text(ask.chat).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text.ui).lineLimit(1)
                Spacer(minLength: 4)
                if let h = ask.held {
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        Text(ago(h.since)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted.ui)
                    }
                }
            }
            HStack(spacing: 6) {
                Text(ask.tool.isEmpty ? ask.title : hl.verb).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.muted.ui)
                if !hl.key.isEmpty {
                    Text(hl.key)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(tint.ui)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.ui.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            Text(ask.detail)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Palette.muted.ui)
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Palette.base.ui.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .help(ask.detail)
            if let h = ask.held {
                HStack(spacing: 6) {
                    PillButton("Allow", "checkmark", fill: Palette.allowFill) { store.answer(h, "allow") }
                    PillButton("Deny", "xmark", fill: Palette.riskFill) { store.answer(h, "deny") }
                    PillButton("Allow 1h", "clock", fill: Palette.control) { store.setAuto(h.sid, for: 3600) }
                        .help("Allow this and every request from this chat for the next hour")
                    Spacer(minLength: 0)
                    Button {
                        store.answer(h, "pass") // hand it to the chat's own prompt
                        store.open(ask.session)
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.text.ui)
                            .frame(width: 28, height: 26)
                            .background(Palette.raised.ui, in: Capsule())
                    }
                    .buttonStyle(Press())
                    .help("Answer in the chat instead")
                }
            } else {
                HStack {
                    Text("Answer this in the chat").font(.system(size: 11.5)).foregroundStyle(Palette.muted.ui)
                    Spacer()
                    PillButton("Open chat", "arrow.up.forward.app", fill: Palette.accentFill) { store.open(ask.session) }
                }
            }
        }
        .padding(12)
        .background(Palette.surface.ui, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.ui.opacity(breathe ? 0.55 : 0.15)))
        .onAppear { withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { breathe = true } }
    }
}

struct ChatRow: View {
    @EnvironmentObject var store: Store
    let s: Session

    var body: some View {
        let auto = store.auto[s.sid]
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(store.color(s.sid).ui).frame(width: 8, height: 8)
                Text(s.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text.ui).lineLimit(1)
                Spacer(minLength: 4)
                if s.status == "busy" { WorkingDots() }
                TimelineView(.periodic(from: .now, by: 15)) { _ in
                    Text(ago(s.since)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted.ui)
                }
                if auto == nil {
                    Menu {
                        Section("Allow every request from this chat") {
                            Button("For 1 hour") { store.setAuto(s.sid, for: 3600) }
                            Button("For 4 hours") { store.setAuto(s.sid, for: 4 * 3600) }
                            Button("Until I stop it") { store.setAuto(s.sid, for: .infinity) }
                        }
                    } label: {
                        Image(systemName: "clock")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Auto-allow this chat")
                }
            }
            Text(s.status == "busy" ? s.activity.map { "\($0.name): \($0.detail)" } ?? "Thinking" : "Replied. Your turn.")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Palette.muted.ui)
                .lineLimit(1)
                .truncationMode(.middle)
            if let auto {
                HStack(spacing: 6) {
                    Image(systemName: "clock").font(.system(size: 10, weight: .bold))
                    Text(auto == .distantFuture ? "Auto-allow on" : "Auto-allow until \(auto.formatted(date: .omitted, time: .shortened))")
                    if let n = store.autoCount[s.sid], n > 0 { Text("· \(n) allowed").monospacedDigit() }
                    Spacer()
                    Button("Stop") { store.setAuto(s.sid, for: nil) }
                        .buttonStyle(Press())
                        .foregroundStyle(Palette.risk.ui)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.accent.ui)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Palette.accent.ui.opacity(0.12), in: Capsule())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Palette.surface.ui.opacity(0.8), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { store.open(s) }
        .help("Open this chat")
    }
}

// MARK: - App

/// Most Macs have no Touch Bar; the API is still there on them, but TouchBarServer only runs where the hardware is.
/// `defaults write dev.claudepet.app TouchBar -bool false` keeps ClaudePet off the Touch Bar on Macs that have one.
func hasTouchBar() -> Bool {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    var size = 0
    guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return false }
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 32)
    size = procs.count * MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return false }
    return procs.prefix(size / MemoryLayout<kinfo_proc>.stride).contains { p in
        withUnsafeBytes(of: p.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == "TouchBarServer"
    }
}

func useTouchBar() -> Bool {
    SystemBar.available && hasTouchBar() && (UserDefaults.standard.object(forKey: "TouchBar") as? Bool ?? true)
}

// MARK: - Hook setup (~/.claude/settings.json)

let hookMessage = "Waiting for your answer in ClaudePet"
let settingsFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")

/// `settings` with ClaudePet's PermissionRequest hook in place (pointing at `command`), or without it when `on` is false.
/// Every other setting and hook is kept.
func withHook(_ settings: [String: Any], command: String, on: Bool) -> [String: Any] {
    let mine: [String: Any] = ["type": "command", "command": command, "timeout": hookTimeout, "statusMessage": hookMessage]
    func ours(_ h: [String: Any]) -> Bool {
        guard let c = h["command"] as? String else { return false }
        return (c.contains("ClaudePet") || c.contains("PulseBar")) && c.hasSuffix(" --hook") // PulseBar: its old name
    }
    var hooks = settings["hooks"] as? [String: Any] ?? [:]
    let groups = hooks["PermissionRequest"] as? [[String: Any]] ?? []
    let found = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.filter(ours)
    if on, found.count == 1, NSDictionary(dictionary: found[0]).isEqual(to: mine) { return settings } // already right
    if !on, found.isEmpty { return settings }
    var kept: [[String: Any]] = groups.compactMap { g in
        let hs = g["hooks"] as? [[String: Any]] ?? []
        guard hs.contains(where: ours) else { return g }
        let rest = hs.filter { !ours($0) }
        if rest.isEmpty { return nil }
        var g = g
        g["hooks"] = rest
        return g
    }
    if on { kept.append(["matcher": "*", "hooks": [mine]]) }
    hooks["PermissionRequest"] = kept.isEmpty ? nil : kept
    var out = settings
    out["hooks"] = hooks.isEmpty ? nil : hooks
    return out
}

/// Adds ClaudePet's hook to Claude's settings (or takes it out), so requests reach ClaudePet with no setup.
/// Returns a problem to show in the panel, or nil.
@discardableResult
func syncHook(on: Bool, file: URL = settingsFile) -> String? {
    let url = file.resolvingSymlinksInPath() // a dotfiles symlink stays a symlink
    let old = try? Data(contentsOf: url)
    var settings: [String: Any] = [:]
    if let old, !old.isEmpty {
        guard let obj = (try? JSONSerialization.jsonObject(with: old)) as? [String: Any] else {
            return "Couldn't read ~/.claude/settings.json, so ClaudePet couldn't connect to Claude. The README shows how to add the hook by hand."
        }
        settings = obj
    }
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let updated = withHook(settings, command: (exe.contains(" ") ? "\"\(exe)\"" : exe) + " --hook", on: on)
    guard !NSDictionary(dictionary: updated).isEqual(to: settings) else { return nil }
    do {
        let backup = url.appendingPathExtension("bak-claudepet") // your settings from before ClaudePet first touched them
        if let old, !FileManager.default.fileExists(atPath: backup.path) { try old.write(to: backup) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
    } catch {
        return "Couldn't update ~/.claude/settings.json: \(error.localizedDescription)"
    }
    return nil
}

/// Opens at login unless you switched it off in the panel's menu.
func syncLoginItem() {
    let want = UserDefaults.standard.object(forKey: "OpenAtLogin") as? Bool ?? true
    let item = SMAppService.mainApp
    do {
        if want && item.status != .enabled { try item.register() }
        if !want && item.status == .enabled { try item.unregister() }
    } catch { NSLog("ClaudePet: login item: \(error)") }
}

/// Types text into the chat you're in. From another app, Claude comes forward first so it lands in the chat.
@MainActor
func insertIntoChat(_ s: String) {
    guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier != claudeBundle,
          let app = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundle).first else { return typeText(s) }
    app.activate()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { MainActor.assumeIsolated { typeText(s) } }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var ui: TouchBarUI?
    var panel: PanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        syncLoginItem()
        let store = Store()
        panel = PanelController(store: store)
        if let state = panel?.state { state.problem = syncHook(on: state.hookOn) }
        if useTouchBar() { ui = TouchBarUI(store: store) } // every other Mac gets the panel only
    }
}

/// If the app ever crashes, open it again so the pet does not stay gone. Only after it has run a while,
/// so a crash at launch cannot loop. Quit and kill (SIGTERM) are not crashes and are left alone.
let reopenArgs = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 5)
var reopenEnv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
var startedAt: time_t = 0
let reopenAfter: time_t = 30

func reopenOnCrash() {
    for (i, a) in ["/usr/bin/open", "-n", "-g", Bundle.main.bundlePath].enumerated() { reopenArgs[i] = strdup(a) }
    reopenArgs[4] = nil
    reopenEnv = environ
    startedAt = time(nil)
    for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
        signal(sig) { sig in
            if time(nil) - startedAt >= reopenAfter {
                var pid: pid_t = 0
                _ = posix_spawn(&pid, reopenArgs[0], nil, nil, reopenArgs, reopenEnv)
            }
            signal(sig, SIG_DFL) // then crash as before, so the crash report is still written
            raise(sig)
        }
    }
}

@main
struct Main {
    static func main() {
        signal(SIGPIPE, SIG_IGN) // a hook that vanished mid-reply must not kill the app
        let args = CommandLine.arguments
        if args.contains("--hook") { runHook(); return }
        if args.contains("--check") { selfCheck(); return }
        if args.contains("--dump") { dump(); return }
        reopenOnCrash()
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }
}

func ago(_ d: Date) -> String {
    let s = Int(-d.timeIntervalSinceNow)
    return s < 60 ? "\(max(s, 0))s" : s < 3600 ? "\(s / 60)m" : s < 86400 ? "\(s / 3600)h" : "\(s / 86400)d"
}

// MARK: - CLI helpers

func dump() {
    for s in Engine().snapshot() {
        print("[\(s.status)\(s.waitingFor.map { ": " + $0 } ?? "")] \(s.name) — \(s.folder)  host=\(s.host ?? "-")")
        for t in s.pending { print("    pending  \(t.name): \(t.detail)") }
        if let a = s.activity { print("    activity \(a.name): \(a.detail)") }
        if !s.skills.isEmpty { print("    skills   \(s.skills.joined(separator: ", "))") }
    }
    print("\(loadSkills().count) skills installed")
    print("connectors: \(loadConnectors().joined(separator: ", "))")
    print("touch bar: \(hasTouchBar() ? "yes" : "no")   open at login: \(SMAppService.mainApp.status == .enabled ? "on" : "off")")
}

func selfCheck() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("claudepet-check.jsonl")
    func line(_ o: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)! + "\n"
    }
    func use(_ id: String, _ name: String, _ input: [String: Any]) -> String {
        line(["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]]])
    }
    func result(_ id: String) -> String {
        line(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": id]]]])
    }
    try! (use("a", "Bash", ["command": "ls\nrm x"]) + use("b", "Skill", ["skill": "unslop"]) + result("b") + "{\"partial")
        .write(to: url, atomically: true, encoding: .utf8)
    let t = Transcript(url: url)
    t.update()
    precondition(t.open.map(\.id) == ["a"], "answered call should leave the pending list")
    precondition(t.open.first?.detail == "ls ⏎ rm x", "multi-line command flattened")
    precondition(t.skills == ["unslop"], "skill recorded")

    let h = try! FileHandle(forWritingTo: url)
    h.seekToEndOfFile()
    h.write(Data(("\":1}\n" + line(["type": "user", "message": ["content": "next"]]) + use("c", "mcp__srv__do_it", ["q": "hi"])).utf8))
    h.closeFile()
    t.update()
    precondition(t.open.map(\.name) == ["do_it"], "new prompt clears stale calls; mcp name shortened")
    precondition(t.open.first?.detail == "hi")
    precondition(frontmatter("---\nname: x\ndescription: >\n  folded\n  text\n---\n") == ("x", "folded text"))
    precondition(Transcript.detail("Edit", ["file_path": "/a", "old_string": "x", "new_string": "y"], full: true) == "/a\n− x\n+ y")

    // Headline: the key words of a request.
    precondition(commandHeads("cd /x && git add a.swift && git commit -m \"a && b; c\" && git push origin main")
                 == ["git add", "git commit", "git push"], "quoted && is not a separator")
    precondition(commandHeads("FOO=1 npm run build 2>&1 | tee log ⏎ git -C /repo status") == ["npm run", "tee", "git status"])
    precondition(commandHeads("R=\"$HOME/B-roll/2026 recap\" ⏎ mkdir -p \"$R/more\"; mv \"a b.mov\" \"$R/more/\"") == ["mkdir", "mv"],
                 "a quoted folder name is not a command")
    precondition(headline("Bash", "sudo rm -rf /tmp/x") == Headline(verb: "Run", key: "sudo rm", risky: true))
    precondition(!headline("Bash", "ls -la").risky)
    precondition(headline("Bash", "git push origin main").risky)
    precondition(headline("Write", "~/x/NOTES.md\n# hi") == Headline(verb: "Write", key: "NOTES.md", risky: false))
    precondition(headline("send_message", "hi") == Headline(verb: "Use", key: "send message", risky: true))

    // Every pet pose is a full 13x11 sprite; the Touch Bar calls this app relies on exist on this macOS.
    for mood in [Mood.idle, .walk, .alert, .happy, .cool] {
        for f in 0..<24 {
            let r = Pet.sprite(mood, f)
            precondition(r.count == 11 && r.allSatisfy { $0.count == 13 && $0.allSatisfy { Pet.palette[$0] != nil || $0 == "." } }, "sprite \(mood) \(f)")
        }
    }
    precondition(SystemBar.available, "Touch Bar calls missing")

    // Gate: request in, answer back, same binary on both ends; nothing listening = normal prompt.
    let sock = "/tmp/claudepet-check-\(getpid()).sock"
    guard let server = gateListen(sock) else { preconditionFailure("gate listen") }
    Thread.detachNewThread {
        let c = accept(server, nil, nil)
        precondition(peerIsSelf(c), "peer check")
        let req = try! JSONSerialization.jsonObject(with: readLine(c)!) as! [String: Any]
        writeLine(c, Data((req["tool"] as? String == "Bash" ? "allow" : "deny").utf8))
        close(c)
    }
    precondition(gateAsk(sock, ["tool": "Bash"], wait: 5) == "allow", "gate round trip")
    close(server)
    unlink(sock)
    precondition(gateAsk(sock, ["tool": "Bash"], wait: 1) == nil, "no app listening falls back")
    // a request answered in the chat itself is dropped as soon as the chat moves on
    func chat(_ status: String, _ open: [Tool]) -> Session {
        Session(id: "1", sid: "s", name: "c", folder: "~", status: status, waitingFor: nil, host: nil, since: Date(),
                pending: [], open: open, activity: nil, skills: [])
    }
    let call = Tool(id: "t9", name: "Bash", detail: "git push"), sibling = Tool(id: "t8", name: "Bash", detail: "ls")
    let held1 = Held(id: 1, sid: "s", cwd: "/", tool: Tool(id: "held-1", name: "Bash", detail: "git push"), since: Date(), brief: "git push")
    var w = HeldWatch()
    precondition(!settledElsewhere(held1, chat("busy", [sibling, call]), &w) && w.toolId == "t9", "finds its own tool call")
    precondition(!settledElsewhere(held1, chat("waiting", [sibling, call]), &w), "still waiting")
    precondition(settledElsewhere(held1, chat("busy", [sibling, call]), &w), "answered in the chat: the chat moved on")
    var w2 = HeldWatch()
    _ = settledElsewhere(held1, chat("busy", [sibling, call]), &w2)
    precondition(!settledElsewhere(held1, chat("busy", [call]), &w2), "another call finishing doesn't settle it")
    precondition(settledElsewhere(held1, chat("busy", []), &w2), "its own call got a result")
    precondition(!settledElsewhere(held1, nil, &w2, now: held1.since + 1) && settledElsewhere(held1, nil, &w2, now: held1.since + 5), "chat closed")

    // the hook goes in once, keeps everything else, moves with the app, and comes out cleanly
    let other: [String: Any] = ["type": "command", "command": "afplay ding.aiff"]
    let before: [String: Any] = ["theme": "dark", "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [other]]],
                                                          "PermissionRequest": [["matcher": "Bash", "hooks": [other]]]]]
    let on1 = withHook(before, command: "/a/ClaudePet --hook", on: true)
    precondition(NSDictionary(dictionary: withHook(on1, command: "/a/ClaudePet --hook", on: true)).isEqual(to: on1))
    let moved = withHook(on1, command: "/b/ClaudePet --hook", on: true)
    let pr = (moved["hooks"] as! [String: Any])["PermissionRequest"] as! [[String: Any]]
    precondition(pr.count == 2 && (pr[1]["hooks"] as! [[String: Any]])[0]["command"] as? String == "/b/ClaudePet --hook")
    precondition(NSDictionary(dictionary: withHook(moved, command: "/b/ClaudePet --hook", on: false)).isEqual(to: before))
    precondition(withHook(["theme": "dark"], command: "/a/ClaudePet --hook", on: false).count == 1)
    let old: [String: Any] = ["hooks": ["PermissionRequest": [["matcher": "*", "hooks": [["type": "command", "command": "/x/PulseBar --hook"]]]]]]
    let renamed = (withHook(old, command: "/a/ClaudePet --hook", on: true)["hooks"] as! [String: Any])["PermissionRequest"] as! [[String: Any]]
    precondition(renamed.count == 1, "the entry from its old name is replaced, not doubled")
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("claudepet-settings-\(getpid()).json")
    try! Data(#"{"theme": "dark", "env": {"A": "1"}}"#.utf8).write(to: tmp)
    precondition(syncHook(on: true, file: tmp) == nil)
    let written = try! JSONSerialization.jsonObject(with: Data(contentsOf: tmp)) as! [String: Any]
    precondition(written["theme"] as? String == "dark" && written["hooks"] != nil)
    precondition(FileManager.default.fileExists(atPath: tmp.path + ".bak-claudepet"))
    precondition(syncHook(on: false, file: tmp) == nil)
    precondition((try! JSONSerialization.jsonObject(with: Data(contentsOf: tmp)) as! [String: Any])["hooks"] == nil)
    try! Data("{ not json".utf8).write(to: tmp)
    precondition(syncHook(on: true, file: tmp) != nil && (try! String(contentsOf: tmp)) == "{ not json") // never clobbers
    try? FileManager.default.removeItem(at: tmp)
    try? FileManager.default.removeItem(atPath: tmp.path + ".bak-claudepet")

    for (t, size, w) in [("git add · git commit", 10.0, NSFont.Weight.bold), ("palette.json", 12, .bold), ("Run", 11, .medium)] {
        let real = (t as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: w)]).width
        precondition(abs(monoWidth(t, size) - real) < 0.5, "mono width \(t)")
    }

    // every text colour on the fill it sits on stays readable (WCAG AA, 4.5:1)
    for (fg, bg) in [(Palette.text, Palette.accentFill), (Palette.text, Palette.allowFill), (Palette.text, Palette.riskFill),
                     (Palette.text, Palette.control), (Palette.text, Palette.raised), (Palette.muted, Palette.surface),
                     (Palette.accent, Palette.surface), (Palette.risk, Palette.surface), (Palette.working, Palette.surface)] {
        precondition(contrast(fg, bg) >= 4.5, "contrast \(contrast(fg, bg))")
    }
    precondition(Palette.chats.allSatisfy { contrast($0, Palette.surface) >= 3 }, "chat dots too dark")
    print("ok")
}
