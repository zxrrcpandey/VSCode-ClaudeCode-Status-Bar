// Claude Pulse for macOS — a menu bar indicator for Claude Code.
//
// Reads the same state files the Claude Pulse hooks already write
// (~/.claude/claude-pulse/state/*.json), so it needs no API access, no
// network, and no configuration: install the hooks once and every Claude
// Code session on this Mac shows up here.
//
// Build: ./build.sh   (single file, swiftc, no dependencies)

import AppKit
import Foundation
import UserNotifications

// MARK: - Model

struct Agent {
    var id: String
    var desc: String?
    var type: String
    var state: String
    var startedAt: Double?
    var lastSeen: Double?
    var endedAt: Double?
    var tools: Int
    var tool: String?
    var todosDone: Int?
    var todosTotal: Int?

    var label: String {
        let d = desc ?? "(\(type) task)"
        return d.count > 52 ? String(d.prefix(51)) + "…" : d
    }
}

struct ModelSwitch {
    var at: Double
    var from: String
    var to: String
    var ctx: Int
    var usd: Double
}

struct Session {
    var id: String
    var cwd: String?
    var state: String
    var reason: String?
    var tool: String?
    var startedAt: Double?
    var endedAt: Double?
    var waitingSince: Double?
    var confirmedAt: Double?
    /// nil means the state file came from a hook older than 0.10.1 — that is
    /// "no information", not "unconfirmed"; see effectiveState().
    var waitingConfirmed: Bool?
    var hasConfirmedKey: Bool
    var updatedAt: Double
    var todosDone: Int?
    var todosTotal: Int?
    var todosActive: String?
    var agents: [Agent]
    /// Every folder it has reported, the one it started in first.
    var cwds: [String] = []
    /// Claude Code's own name for where it runs; "claude-vscode" for the panel.
    var host: String?
    var interrupted = false
    /// A change of model nothing has been sent since.
    var switched: ModelSwitch?

    var project: String {
        if let c = cwd, !c.isEmpty { return (c as NSString).lastPathComponent }
        return String(id.prefix(8))
    }

    var runningAgents: [Agent] {
        let now = Date().timeIntervalSince1970 * 1000
        return agents
            .filter { $0.state == "running" && now - ($0.lastSeen ?? $0.startedAt ?? 0) < 15 * 60_000 }
            .sorted { ($0.startedAt ?? 0) < ($1.startedAt ?? 0) }
    }
}

enum Display: String {
    case idle, working, waiting, done, error, stopped

    /// Lower sorts first: the most urgent session drives the menu bar.
    var rank: Int {
        switch self {
        case .waiting: return 0
        case .working: return 1
        case .error:   return 2
        case .done, .stopped: return 3
        case .idle:    return 4
        }
    }
}

// MARK: - Settings (mirrors the VS Code extension's defaults)

struct Settings {
    var doneFadeMs: Double = 15_000
    var waitTimeoutMs: Double = 45_000       // 0 => .infinity
    var provisionalMs: Double = .infinity    // 0 => never show unconfirmed waits
    var notifyOnInput: Bool = true

    static func load() -> Settings {
        var s = Settings()
        let d = UserDefaults.standard
        if d.object(forKey: "doneFadeSeconds") != nil { s.doneFadeMs = d.double(forKey: "doneFadeSeconds") * 1000 }
        if d.object(forKey: "waitTimeoutSeconds") != nil {
            let v = d.double(forKey: "waitTimeoutSeconds")
            s.waitTimeoutMs = v > 0 ? v * 1000 : .infinity
        }
        if d.object(forKey: "provisionalWaitSeconds") != nil {
            let v = d.double(forKey: "provisionalWaitSeconds")
            s.provisionalMs = v > 0 ? v * 1000 : .infinity
        }
        if d.object(forKey: "notifyOnInput") != nil { s.notifyOnInput = d.bool(forKey: "notifyOnInput") }
        return s
    }
}

// MARK: - State reading

final class StateReader {
    static let stateDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/claude-pulse/state")

    private static let workingStaleMs: Double = 60 * 60_000
    private static let staleMs: Double = 4 * 60 * 60_000

    static func read() -> [Session] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: stateDir,
                                                                      includingPropertiesForKeys: nil) else { return [] }
        let now = Date().timeIntervalSince1970 * 1000
        var out: [Session] = []
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let state = obj["state"] as? String else { continue }   // partial write: skip
            let updated = (obj["updated_at"] as? Double) ?? 0
            let age = now - updated
            // Dead session (crashed window, killed process): ignore. The VS Code
            // extension owns cleanup; deleting here could race its atomic writes.
            if age > staleMs { continue }
            if state == "working" && age > workingStaleMs { continue }

            var agents: [Agent] = []
            if let raw = obj["agents"] as? [String: Any] {
                for (k, v) in raw {
                    guard let a = v as? [String: Any] else { continue }
                    let todos = a["todos"] as? [String: Any]
                    agents.append(Agent(
                        id: k,
                        desc: a["desc"] as? String,
                        type: (a["type"] as? String) ?? "agent",
                        state: (a["state"] as? String) ?? "running",
                        startedAt: a["started_at"] as? Double,
                        lastSeen: a["last_seen"] as? Double,
                        endedAt: a["ended_at"] as? Double,
                        tools: (a["tools"] as? Int) ?? 0,
                        tool: a["tool"] as? String,
                        todosDone: todos?["done"] as? Int,
                        todosTotal: todos?["total"] as? Int))
                }
            }
            let todos = obj["todos"] as? [String: Any]
            out.append(Session(
                id: (obj["session_id"] as? String) ?? url.deletingPathExtension().lastPathComponent,
                cwd: obj["cwd"] as? String,
                state: state,
                reason: obj["reason"] as? String,
                tool: obj["tool"] as? String,
                startedAt: obj["started_at"] as? Double,
                endedAt: obj["ended_at"] as? Double,
                waitingSince: obj["waiting_since"] as? Double,
                confirmedAt: obj["confirmed_at"] as? Double,
                waitingConfirmed: obj["waiting_confirmed"] as? Bool,
                hasConfirmedKey: obj.keys.contains("waiting_confirmed"),
                updatedAt: updated,
                todosDone: todos?["done"] as? Int,
                todosTotal: todos?["total"] as? Int,
                todosActive: todos?["active"] as? String,
                agents: agents,
                cwds: (obj["cwds"] as? [String]) ?? [],
                host: obj["host"] as? String,
                interrupted: (obj["interrupted"] as? Bool) ?? false,
                switched: (obj["switched"] as? [String: Any]).map {
                    ModelSwitch(at: ($0["at"] as? Double) ?? 0, from: ($0["from"] as? String) ?? "",
                                to: ($0["to"] as? String) ?? "", ctx: ($0["ctx"] as? Int) ?? 0,
                                usd: ($0["usd"] as? Double) ?? 0)
                }))
        }
        return out
    }

    /// Mirrors extension.js effectiveState() exactly — see scripts/test-waiting.js.
    static func effectiveState(_ s: Session, _ now: Double, _ cfg: Settings) -> Display {
        // Stopped by hand: shown for as long as a finished turn is, then idle.
        if s.state == "idle", s.interrupted, now - (s.endedAt ?? 0) <= cfg.doneFadeMs { return .stopped }
        if s.state == "done" || s.state == "error" {
            if now - (s.endedAt ?? s.updatedAt) > cfg.doneFadeMs { return .idle }
            return s.state == "error" ? .error : .done
        }
        if s.state == "waiting" {
            // No waiting_confirmed key at all = pre-0.10.1 hook: fall back to the
            // old semantics rather than silently hiding every prompt.
            let confirmed = s.hasConfirmedKey ? (s.waitingConfirmed ?? false) : true
            let age = now - (s.waitingSince ?? s.updatedAt)
            if !confirmed && age < cfg.provisionalMs { return .working }
            // The timeout exists only because approving fires no event, so it is
            // measured from the confirmation and never applied to questions.
            if s.reason != "question" && s.reason != "agent" {
                let confAge = now - (s.confirmedAt ?? s.waitingSince ?? s.updatedAt)
                if confAge > cfg.waitTimeoutMs { return .working }
            }
            return .waiting
        }
        return Display(rawValue: s.state) ?? .idle
    }
}

// MARK: - Formatting

enum Fmt {
    static func elapsed(_ ms: Double) -> String {
        let s = max(0, Int(ms / 1000))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
    static func tokens(_ n: Double) -> String {
        if n < 1000 { return String(Int(n)) }
        if n < 1_000_000 { return String(format: n < 10_000 ? "%.1fk" : "%.0fk", n / 1000) }
        return String(format: "%.2fM", n / 1_000_000)
    }
    static func bar(done: Int, total: Int) -> String {
        guard total > 0 else { return "" }
        if total <= 12 { return String(repeating: "▰", count: done) + String(repeating: "▱", count: total - done) }
        let filled = Int((Double(done) / Double(total) * 10).rounded())
        return String(repeating: "▰", count: filled) + String(repeating: "▱", count: 10 - filled)
    }
}

// MARK: - Token usage (reuses the bundled usage-scan.js)

final class UsageScanner {
    private(set) var byDayModel: [String: [String: Double]] = [:]   // date -> model -> output tokens
    private(set) var bySession: [String: Double] = [:]              // session -> output tokens
    private var busy = false
    private let script: String?
    private let runner: String?

    init() {
        script = Bundle.main.path(forResource: "usage-scan", ofType: "js")
        // The bundled JavaScriptCore runner executes usage-scan.js, so token
        // usage works on Macs without Node.js too.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/pulse-hook").path
        runner = FileManager.default.isExecutableFile(atPath: bundled) ? bundled : nil
    }

    var available: Bool { script != nil && runner != nil }

    func refresh(_ done: @escaping () -> Void) {
        guard !busy, let script, let runner else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: runner)
            p.arguments = ["run", script]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var out = Data()
            do {
                try p.run()
                out = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
            } catch { }
            var days: [String: [String: Double]] = [:]
            var sess: [String: Double] = [:]
            if let obj = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any] {
                if let byDay = obj["byDay"] as? [String: [String: Any]] {
                    for (date, models) in byDay {
                        var m: [String: Double] = [:]
                        for (model, agg) in models {
                            if model == "<synthetic>" { continue }
                            if let a = agg as? [String: Any], let o = a["out"] as? Double, o > 0 { m[model] = o }
                        }
                        if !m.isEmpty { days[date] = m }
                    }
                }
                if let bs = obj["bySession"] as? [String: [String: Any]] {
                    for (sid, models) in bs {
                        var total: Double = 0
                        for (model, agg) in models where model != "<synthetic>" {
                            if let a = agg as? [String: Any], let o = a["out"] as? Double { total += o }
                        }
                        sess[sid] = total
                    }
                }
            }
            DispatchQueue.main.async {
                self?.byDayModel = days
                self?.bySession = sess
                self?.busy = false
                done()
            }
        }
    }

    private func key(_ daysAgo: Int) -> String {
        let d = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    /// Output tokens per model over the last `days` days (today = 1).
    func sum(days: Int) -> [(model: String, out: Double)] {
        var totals: [String: Double] = [:]
        for i in 0..<days {
            for (model, out) in byDayModel[key(i)] ?? [:] { totals[model, default: 0] += out }
        }
        return totals.sorted { $0.value > $1.value }.map { (Self.shortModel($0.key), $0.value) }
    }

    static func shortModel(_ m: String) -> String {
        var s = m.hasPrefix("claude-") ? String(m.dropFirst(7)) : m
        if let r = s.range(of: "-20[0-9]{6}$", options: .regularExpression) { s.removeSubrange(r) }
        return s
    }
}

// MARK: - App

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: CInt = -1
    var sessions: [Session] = []
    private var cfg = Settings.load()
    let usage = UsageScanner()
    private var spinnerFrame = 0
    private var lastNotifiedWaiting: Set<String> = []
    private var menuOpen = false
    private var usageTick = 0
    private let buddy = DesktopBuddy()
    let limits = LimitReader()
    let banner = AlertBanner()
    var policy = LimitPolicy.load()
    /// Who is waiting on a usage check that is running; nil when none is.
    var usageWaiters: [(Bool, String) -> Void]?

    private let spinner = ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"]

    static func main() {
        // Headless setup for scripted installs:  ClaudePulse --setup-hooks | --remove-hooks
        let args = CommandLine.arguments
        if args.contains("--setup-hooks") || args.contains("--remove-hooks") {
            let r = args.contains("--setup-hooks") ? PulseSetup.installHooks() : PulseSetup.removeHooks()
            FileHandle.standardOutput.write(Data(r.output.utf8))
            exit(r.ok ? 0 : 1)
        }
        if args.contains("--login-status") {
            let text: String
            switch LoginItem.state() {
            case .on: text = "on"
            case .off: text = "off"
            case .needsApproval: text = "needs approval in System Settings > General > Login Items"
            case .unavailable(let why): text = "unavailable — \(why)"
            }
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            exit(0)
        }
        if args.contains("--enable-login") || args.contains("--disable-login") {
            let on = args.contains("--enable-login")
            UserDefaults.standard.set(on, forKey: "openAtLoginChosen")
            let message = LoginItem.set(on)
            FileHandle.standardOutput.write(Data((message ?? (on ? "will open at login\n" : "will not open at login\n")).utf8))
            exit(message == nil ? 0 : 1)
        }
        // ClaudePulse --autocompact 250000 | default — the menu's "Compact Chats
        // Automatically", for scripted installs.
        if let i = args.firstIndex(of: "--autocompact") {
            let value = i + 1 < args.count ? args[i + 1] : ""
            guard value == "default" || Int(value) != nil else {
                FileHandle.standardError.write(Data("usage: ClaudePulse --autocompact <tokens>|default\n".utf8))
                exit(2)
            }
            let r = PulseSetup.setAutoCompact(Int(value))
            FileHandle.standardOutput.write(Data(r.output.utf8))
            exit(r.ok ? 0 : 1)
        }
        // ClaudePulse --check-usage — what the app does by itself once the
        // usage reading has aged out, here so it can be tried from a terminal.
        if args.contains("--check-usage") {
            PulseSetup.markUsageAsked()
            let r = PulseSetup.checkUsage()
            FileHandle.standardOutput.write(Data(((r.ok ? "fresh reading, via " : "") + r.output + "\n").utf8))
            exit(r.ok ? 0 : 1)
        }
        // Started twice (a LaunchAgent plus a click in Finder) would mean two
        // icons in the menu bar, both polling. Whichever copy gets the lock
        // keeps it; the other stands down.
        if !LoginItem.claimSingleInstance() { exit(0) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        try? FileManager.default.createDirectory(at: StateReader.stateDir, withIntermediateDirectories: true)
        watchStateDir()

        if cfg.notifyOnInput {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        if usage.available { usage.refresh { [weak self] in self?.usageDone() } }
        if limits.available { limits.refresh { [weak self] in self?.limitsDone() } }

        // Each ad-hoc signed build gets a new code signature, which can quietly
        // invalidate an existing login item — so if the user asked for it and
        // it is no longer there, put it back.
        if UserDefaults.standard.bool(forKey: "openAtLoginChosen"), LoginItem.canRegister, !LoginItem.isOn {
            LoginItem.set(true)
        }

        DispatchQueue.global(qos: .utility).async {
            PulseSetup.updateHooks()
            _ = PulseSetup.chatRow("--update")
        }
        if UserDefaults.standard.bool(forKey: "buddyVisible") { buddy.show() }
        // First launch on a new Mac: offer to connect to Claude Code.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.offerSetupIfNeeded() }

        refresh()
        // 250ms keeps the spinner alive and elapsed times honest; the work is
        // reading a handful of small files.
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: Data

    private func tick() {
        spinnerFrame = (spinnerFrame + 1) % spinner.count
        usageTick += 1
        if usageTick % 120 == 0, usage.available { usage.refresh { [weak self] in self?.usageDone() } }
        // Plan limits move slowly — Claude Code refreshes its own cache as it
        // runs — so once a minute is plenty, and the scan is a few small reads.
        if usageTick % 240 == 1, limits.available { limits.refresh { [weak self] in self?.limitsDone() } }
        refresh()
    }

    /// A finished limit scan may need to put a banner on the screen.
    func limitsDone() {
        policy = LimitPolicy.load()
        render()
        if menuOpen { refreshOpenMenu() }
        evaluateAlerts()
        askUsageIfDue()
    }

    private func refresh() {
        cfg = Settings.load()
        sessions = StateReader.read()
        render()
        // Never rebuild the menu while it is open: removing items destroys the
        // one under the cursor (and any open submenu) before a click can land.
        // Only the text of existing rows is refreshed in place.
        if menuOpen { refreshOpenMenu() }
        if buddy.isVisible { buddy.post(buddyPayload()) }
        notifyIfNeeded()
        evaluateSwitch()
    }

    /// The payload shape buddy.html expects (same as the VS Code extension's).
    private func buddyPayload() -> [String: Any] {
        let now = Date().timeIntervalSince1970 * 1000
        guard let (s, st) = primary() else {
            // Idle still carries usage: no session running is exactly when a
            // word about what is left is most useful.
            var p: [String: Any] = ["state": "idle"]
            if let u = buddyUsage() { p["usage"] = u }
            return p
        }
        // The character has no pose for a turn cut short; idle is what it is.
        var p: [String: Any] = ["state": (st == .stopped ? Display.idle : st).rawValue, "project": s.project]
        if let r = s.reason { p["reason"] = r }
        if let t = s.tool { p["tool"] = t }
        if let started = s.startedAt { p["elapsedMs"] = now - started }
        if let started = s.startedAt, let ended = s.endedAt { p["totalMs"] = ended - started }
        if let d = s.todosDone, let t = s.todosTotal, t > 0 {
            var todos: [String: Any] = ["done": d, "total": t]
            if let a = s.todosActive { todos["active"] = a }
            p["todos"] = todos
        }
        if let u = buddyUsage() { p["usage"] = u }
        if let out = usage.bySession[s.id], out > 0 { p["tokensSession"] = out }
        let today = usage.sum(days: 1).reduce(0) { $0 + $1.out }
        if today > 0 { p["tokensToday"] = today }
        p["agents"] = s.runningAgents.prefix(8).map { a -> [String: Any] in
            var d: [String: Any] = ["type": a.type, "tools": a.tools]
            if let desc = a.desc { d["desc"] = desc }
            if let started = a.startedAt { d["elapsedMs"] = now - started }
            return d
        }
        return p
    }

    private func watchStateDir() {
        dirFD = open(StateReader.stateDir.path, O_EVTONLY)
        guard dirFD >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD,
                                                            eventMask: [.write, .delete, .rename],
                                                            queue: .main)
        src.setEventHandler { [weak self] in self?.refresh() }
        src.setCancelHandler { [weak self] in
            if let fd = self?.dirFD, fd >= 0 { close(fd) }
        }
        src.resume()
        dirSource = src
    }

    // MARK: Menu bar item

    private func primary() -> (Session, Display)? {
        let now = Date().timeIntervalSince1970 * 1000
        var best: (Session, Display)?
        for s in sessions {
            let st = StateReader.effectiveState(s, now, cfg)
            guard let b = best else { best = (s, st); continue }
            let cur = StateReader.effectiveState(b.0, now, cfg)
            if st.rank < cur.rank || (st.rank == cur.rank && s.updatedAt > b.0.updatedAt) { best = (s, st) }
        }
        return best
    }

    private let barFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

    /// The usage badge that rides along in the menu bar once a limit is worth
    /// watching — "wk 78%". Quiet by design below the watch threshold: an
    /// indicator that always shouts stops being read.
    private func limitBadge() -> (text: String, color: NSColor)? {
        let r = limits.report
        guard r.available, policy.alertsEnabled else { return nil }
        if let b = r.blocked {
            return (b.resetsAt > 0 ? "⛔ \(LimitFmt.until(b.resetsAt))" : "⛔ limit", .systemRed)
        }
        let (tier, win) = policy.tier(r)
        guard tier >= .watch, let w = win else { return nil }
        let color: NSColor = tier >= .critical ? .systemRed : tier >= .warn ? .systemOrange : .secondaryLabelColor
        return (LimitFmt.short(w), color)
    }

    private func barTitle(_ runs: [(String, NSColor)]) -> NSAttributedString {
        let s = NSMutableAttributedString()
        for (text, color) in runs where !text.isEmpty {
            s.append(NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: barFont]))
        }
        return s
    }

    private func render() {
        guard let button = statusItem.button else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let badge = limitBadge()
        guard let (s, st) = primary() else {
            button.attributedTitle = barTitle([("✳", .tertiaryLabelColor)]
                + (badge.map { [("  " + $0.text, $0.color)] } ?? []))
            button.toolTip = limitTooltip() ?? "No Claude Code session running"
            return
        }

        let busy = sessions.filter { s in
            let e = StateReader.effectiveState(s, now, cfg)
            return e == .working || e == .waiting
        }.count
        let suffix = busy > 1 ? " ×\(busy)" : ""

        var text: String
        var color = NSColor.labelColor
        switch st {
        case .waiting:
            let what = s.reason == "question" ? "question" : s.reason == "agent" ? "agent needs you" : "needs input"
            text = "🔔 \(what)\(suffix)"
            color = .systemOrange
        case .working:
            var t = "\(spinner[spinnerFrame]) "
            if let d = s.todosDone, let total = s.todosTotal, total > 0 {
                t += "\(d)/\(total) \(Fmt.bar(done: d, total: total))"
            } else if let started = s.startedAt {
                t += Fmt.elapsed(now - started)
            } else {
                t += "working"
            }
            let n = s.runningAgents.count
            if n > 0 { t += " · \(n)⚙" }
            text = t + suffix
        case .done:
            let dur = (s.startedAt != nil && s.endedAt != nil) ? " " + Fmt.elapsed(s.endedAt! - s.startedAt!) : ""
            text = "✓\(dur)\(suffix)"
            color = .systemGreen
        case .error:
            text = "⚠ error\(suffix)"
            color = .systemRed
        case .stopped:
            text = "◼ stopped\(suffix)"
            color = .secondaryLabelColor
        case .idle:
            text = "✳"
            color = .tertiaryLabelColor
        }

        button.attributedTitle = barTitle([(text, color)]
            + (badge.map { [("  " + $0.text, $0.color)] } ?? []))
        var tip = "\(s.project) — \(st.rawValue)"
        if let lt = limitTooltip() { tip += "\n" + lt }
        button.toolTip = tip
    }

    private func limitTooltip() -> String? {
        let r = limits.report
        guard r.available else { return nil }
        var lines = r.windows.filter { $0.percent > 0 || $0.key == "weekly" }
            .map { AppDelegate.windowLine($0) }
        if let b = r.blocked, b.resetsAt > 0 {
            lines.insert("Blocked until \(LimitFmt.clock(b.resetsAt))", at: 0)
        }
        if r.stale, let age = r.ageMs { lines.append("(Claude Code last checked \(LimitFmt.ago(age)) ago)") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Dropdown

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        if usage.available { usage.refresh { [weak self] in self?.usageDone() } }
        rebuild(menu)
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    /// A finished token scan updates the status bar and any open dropdown.
    private func usageDone() {
        render()
        if menuOpen { refreshOpenMenu() }
    }

    func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor])
        item.isEnabled = false
        return item
    }

    func detail(_ title: String, indent: Int = 1) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor])
        item.indentationLevel = indent
        item.isEnabled = false
        return item
    }

    /// Rows whose text carries a live timer, refreshed in place while the menu
    /// is open. `render` returns nil to leave the row as it is.
    var liveRows: [(item: NSMenuItem, render: () -> String?, isDetail: Bool)] = []

    private func detailAttributes() -> [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
         .foregroundColor: NSColor.secondaryLabelColor]
    }

    private func refreshOpenMenu() {
        for row in liveRows {
            guard let text = row.render() else { continue }
            if row.isDetail {
                if row.item.attributedTitle?.string != text {
                    row.item.attributedTitle = NSAttributedString(string: text, attributes: detailAttributes())
                }
            } else if row.item.title != text {
                row.item.title = text
            }
        }
    }

    private func sessionLine(_ s: Session, _ now: Double) -> String {
        let st = StateReader.effectiveState(s, now, cfg)
        let icon = ["idle": "✳", "working": "⟳", "waiting": "🔔", "done": "✓", "error": "⚠", "stopped": "◼"][st.rawValue] ?? "✳"
        // By its chat's name where the scan knows one: several open in one
        // folder are otherwise the same row repeated.
        let name = limits.report.sessions.first { $0.id == s.id }?.named ?? s.project
        var line = "\(icon)  \(name) — \(st.rawValue)"
        if st == .working, let started = s.startedAt { line += " \(Fmt.elapsed(now - started))" }
        return line
    }

    private func agentLine(_ a: Agent, _ now: Double) -> String {
        var l = "· \(a.type) — \(a.label)"
        if let st = a.startedAt { l += "  \(Fmt.elapsed(now - st))" }
        if let d = a.todosDone, let t = a.todosTotal, t > 0 { l += " · \(d)/\(t)" }
        else if a.tools > 0 { l += " · \(a.tools) tool\(a.tools == 1 ? "" : "s")" }
        if let tool = a.tool { l += " · \(tool)" }
        return l
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        liveRows.removeAll()
        let now = Date().timeIntervalSince1970 * 1000

        if sessions.isEmpty {
            menu.addItem(header("No Claude Code sessions"))
            menu.addItem(detail(PulseSetup.hooksInstalled()
                ? "Start Claude Code and it will appear here."
                : "Not connected yet — choose “Set Up Claude Code Hooks…” below."))
        } else {
            let ordered = sessions.sorted {
                let a = StateReader.effectiveState($0, now, cfg), b = StateReader.effectiveState($1, now, cfg)
                return a.rank != b.rank ? a.rank < b.rank : $0.updatedAt > $1.updatedAt
            }
            for s in ordered {
                let st = StateReader.effectiveState(s, now, cfg)
                let sid = s.id
                let item = NSMenuItem(title: sessionLine(s, now), action: #selector(openProject(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = s.id
                item.toolTip = s.cwd
                menu.addItem(item)
                liveRows.append((item, { [weak self] in
                    guard let self, let cur = self.sessions.first(where: { $0.id == sid }) else { return nil }
                    return self.sessionLine(cur, Date().timeIntervalSince1970 * 1000)
                }, false))

                if st == .working {
                    if let d = s.todosDone, let t = s.todosTotal, t > 0 {
                        var l = "\(d)/\(t) \(Fmt.bar(done: d, total: t))"
                        if let a = s.todosActive { l += "  \(a)" }
                        menu.addItem(detail(l))
                    } else if let tool = s.tool {
                        let row = detail("using \(tool)")
                        menu.addItem(row)
                        liveRows.append((row, { [weak self] in
                            guard let self, let cur = self.sessions.first(where: { $0.id == sid }),
                                  let t = cur.tool else { return nil }
                            return "using \(t)"
                        }, true))
                    }
                }
                if st == .waiting {
                    menu.addItem(detail(s.reason == "question" ? "waiting for your answer"
                                        : s.reason == "agent" ? "a subagent needs your input"
                                        : "permission prompt open" + (s.tool.map { " · \($0)" } ?? "")))
                }
                let running = s.runningAgents
                if !running.isEmpty {
                    let head = detail("\(running.count) agent\(running.count == 1 ? "" : "s") working:")
                    menu.addItem(head)
                    liveRows.append((head, { [weak self] in
                        guard let self, let cur = self.sessions.first(where: { $0.id == sid }) else { return nil }
                        let n = cur.runningAgents.count
                        return n == 0 ? "agents finished" : "\(n) agent\(n == 1 ? "" : "s") working:"
                    }, true))
                    for a in running.prefix(8) {
                        let aid = a.id
                        let row = detail(agentLine(a, now), indent: 2)
                        menu.addItem(row)
                        // Bound to the agent's identity, not its row number: when one
                        // finishes the others must not shift into its row.
                        liveRows.append((row, { [weak self] in
                            guard let self, let cur = self.sessions.first(where: { $0.id == sid }) else { return nil }
                            let now = Date().timeIntervalSince1970 * 1000
                            if let live = cur.runningAgents.first(where: { $0.id == aid }) { return self.agentLine(live, now) }
                            if let done = cur.agents.first(where: { $0.id == aid }) { return "· \(done.type) — \(done.label) · finished" }
                            return nil
                        }, true))
                    }
                    if running.count > 8 { menu.addItem(detail("…and \(running.count - 8) more", indent: 2)) }
                }
                if usage.available {
                    let tok = detail(usage.bySession[s.id].map { "\(Fmt.tokens($0)) tokens out this session" } ?? "counting tokens…")
                    menu.addItem(tok)
                    liveRows.append((tok, { [weak self] in
                        guard let self, let out = self.usage.bySession[sid] else { return nil }
                        return "\(Fmt.tokens(out)) tokens out this session"
                    }, true))
                }
                menu.addItem(NSMenuItem.separator())
            }
        }

        limitMenuRows(menu)

        if usage.available {
            let todayText: () -> String? = { [weak self] in
                guard let self else { return nil }
                let t = self.usage.sum(days: 1)
                return t.isEmpty ? "today: scanning…" : "today: " + t.map { "\($0.model) \(Fmt.tokens($0.out))" }.joined(separator: " · ")
            }
            let weekText: () -> String? = { [weak self] in
                guard let self else { return nil }
                let w = self.usage.sum(days: 7)
                if w.isEmpty { return "last 7 days: scanning…" }
                let total = w.reduce(0) { $0 + $1.out }
                return "last 7 days: \(Fmt.tokens(total)) — " + w.map { $0.model }.joined(separator: ", ")
            }
            menu.addItem(header("TOKEN USAGE (output)"))
            let todayRow = detail(todayText() ?? ""), weekRow = detail(weekText() ?? "")
            menu.addItem(todayRow); liveRows.append((todayRow, todayText, true))
            menu.addItem(weekRow);  liveRows.append((weekRow, weekText, true))
            menu.addItem(NSMenuItem.separator())
        }

        let showBuddy = NSMenuItem(title: "Desktop Buddy", action: #selector(toggleBuddy(_:)), keyEquivalent: "")
        showBuddy.target = self
        showBuddy.state = buddy.isVisible ? .on : .off
        menu.addItem(showBuddy)

        let charItem = NSMenuItem(title: "Buddy Character", action: nil, keyEquivalent: "")
        let charMenu = NSMenu()
        let current = UserDefaults.standard.string(forKey: "buddyCharacter") ?? "critter"
        let usingImage = !(UserDefaults.standard.string(forKey: "buddyImage") ?? "").isEmpty
        let labels = ["critter": "🐾 Red panda", "robot": "🤖 Robot", "cat": "🐱 Cat", "pup": "🐶 Pup",
                      "turtle": "🐢 Tortoise", "snail": "🐌 Snail", "bee": "🐝 Bee",
                      "dragon": "🐉 Dragon", "ghost": "👻 Ghost",
                      "penguin": "🐧 Penguin", "fox": "🦊 Fox", "frog": "🐸 Frog", "owl": "🦉 Owl"]
        for c in DesktopBuddy.characters {
            let i = NSMenuItem(title: labels[c] ?? c, action: #selector(pickCharacter(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = c
            i.state = (!usingImage && c == current) ? .on : .off
            charMenu.addItem(i)
        }
        charMenu.addItem(NSMenuItem.separator())
        let own = NSMenuItem(title: "🖼️ My own image…", action: #selector(pickImage(_:)), keyEquivalent: "")
        own.target = self
        own.state = usingImage ? .on : .off
        charMenu.addItem(own)
        charItem.submenu = charMenu
        menu.addItem(charItem)

        let sizeItem = NSMenuItem(title: "Buddy Size", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let zoom = UserDefaults.standard.object(forKey: "buddyZoom") as? Double ?? 1.0
        for (label, value) in [("Small", 0.7), ("Normal", 1.0), ("Large", 1.6), ("Huge", 2.4)] {
            let i = NSMenuItem(title: label, action: #selector(pickSize(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = value
            i.state = abs(zoom - value) < 0.01 ? .on : .off
            sizeMenu.addItem(i)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        menu.addItem(NSMenuItem.separator())

        let notify = NSMenuItem(title: "Notify when Claude needs input",
                                action: #selector(toggleNotify(_:)), keyEquivalent: "")
        notify.target = self
        notify.state = cfg.notifyOnInput ? .on : .off
        menu.addItem(notify)

        let warnItem = NSMenuItem(title: "Usage Warnings", action: nil, keyEquivalent: "")
        let warnMenu = NSMenu()
        let onOff = NSMenuItem(title: "Warn me before I hit a limit",
                               action: #selector(toggleLimitAlerts(_:)), keyEquivalent: "")
        onOff.target = self
        onOff.state = policy.alertsEnabled ? .on : .off
        warnMenu.addItem(onOff)
        let nudge = NSMenuItem(title: "Tell me when a chat gets expensive",
                               action: #selector(toggleContextNudge(_:)), keyEquivalent: "")
        nudge.target = self
        nudge.state = policy.contextNudge ? .on : .off
        warnMenu.addItem(nudge)
        let away = NSMenuItem(title: "Tell me before an idle chat gets expensive",
                              action: #selector(toggleAwayNudge(_:)), keyEquivalent: "")
        away.target = self
        away.state = policy.awayNudge ? .on : .off
        warnMenu.addItem(away)
        let swap = NSMenuItem(title: "Tell me when changing model reloads a chat",
                              action: #selector(toggleSwitchNudge(_:)), keyEquivalent: "")
        swap.target = self
        swap.state = policy.switchNudge ? .on : .off
        warnMenu.addItem(swap)
        let fresh = NSMenuItem(title: "Keep the usage figures up to date",
                               action: #selector(toggleAutoCheck(_:)), keyEquivalent: "")
        fresh.target = self
        fresh.state = policy.autoCheck ? .on : .off
        warnMenu.addItem(fresh)
        warnMenu.addItem(NSMenuItem.separator())
        let checkNow = NSMenuItem(title: "Check Usage Now", action: #selector(checkUsageNow(_:)), keyEquivalent: "")
        checkNow.target = self
        warnMenu.addItem(checkNow)
        let quiet = NSMenuItem(title: "Quiet for 4 Hours", action: #selector(snoozeAllAlerts(_:)), keyEquivalent: "")
        quiet.target = self
        warnMenu.addItem(quiet)
        let preview = NSMenuItem(title: "Show Me What It Looks Like",
                                 action: #selector(testLimitBanner(_:)), keyEquivalent: "")
        preview.target = self
        warnMenu.addItem(preview)
        let previewAway = NSMenuItem(title: "Show Me the Idle-Chat Reminder",
                                     action: #selector(testAwayBanner(_:)), keyEquivalent: "")
        previewAway.target = self
        warnMenu.addItem(previewAway)
        warnItem.submenu = warnMenu
        menu.addItem(warnItem)

        // Warnings ask; this one acts. Claude Code compacts by itself only
        // once the model is full, and this moves that to where it pays.
        menu.addItem(autoCompactMenuItem())

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        switch LoginItem.state() {
        case .on:
            login.state = .on
        case .needsApproval:
            login.state = .mixed
            login.title = "Open at Login — needs your OK in System Settings"
        case .off:
            login.state = .off
        case .unavailable(let why):
            // A dead row, built the way the other dead rows in this menu are:
            // AppKit's autoenablesItems would undo `isEnabled = false` for an
            // item that still has a target and an action, so the row would
            // look normal, be clickable, and do nothing but repeat a dialog.
            login.state = .off
            login.action = nil
            login.target = nil
            login.title = "Open at Login — move to Applications first"
            login.toolTip = why
        }
        menu.addItem(login)

        if PulseSetup.hooksInstalled() {
            let rm = NSMenuItem(title: "Remove Claude Code Hooks…", action: #selector(removeHooksMenu(_:)), keyEquivalent: "")
            rm.target = self
            menu.addItem(rm)
        } else {
            let su = NSMenuItem(title: "Set Up Claude Code Hooks…", action: #selector(setupHooksMenu(_:)), keyEquivalent: "")
            su.target = self
            menu.addItem(su)
        }
        // Usage under the Claude Code prompt — where you are actually looking
        // when you run out. Costs nothing: the status line is terminal chrome.
        let statusLine = NSMenuItem(title: "Show Usage in Claude Code",
                                    action: #selector(toggleStatusLine(_:)), keyEquivalent: "")
        statusLine.target = self
        statusLine.state = PulseSetup.statusLineInstalled() ? .on : .off
        menu.addItem(statusLine)
        // The same figures in the VS Code chat panel, which has no status line.
        let chatRow = NSMenuItem(title: "Show Chat Size Above the Message Box",
                                 action: #selector(toggleChatRow(_:)), keyEquivalent: "")
        chatRow.target = self
        chatRow.state = PulseSetup.chatRowInstalled() ? .on : .off
        menu.addItem(chatRow)

        if PulseSetup.vscodeCLI() != nil && PulseSetup.bundledVSIX != nil {
            let vs = NSMenuItem(title: "Install VS Code Extension…", action: #selector(installVSCodeMenu(_:)), keyEquivalent: "")
            vs.target = self
            menu.addItem(vs)
        }

        let reset = NSMenuItem(title: "Reset Session States", action: #selector(resetStates(_:)), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)

        menu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(title: "Quit Claude Pulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    // MARK: Actions

    @objc private func openProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let s = sessions.first(where: { $0.id == id }) else { return }
        if ChatOpener.open(s) { return }
        if let path = s.cwd { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }

    @objc private func toggleBuddy(_ sender: NSMenuItem) {
        buddy.toggle()
        if buddy.isVisible { buddy.post(buddyPayload()) }
    }

    @objc private func pickCharacter(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? String else { return }
        UserDefaults.standard.set(c, forKey: "buddyCharacter")
        UserDefaults.standard.set("", forKey: "buddyImage")
        buddy.reload()
        if !buddy.isVisible { buddy.show() }
        buddy.post(buddyPayload())
    }

    @objc private func pickSize(_ sender: NSMenuItem) {
        guard let z = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(z, forKey: "buddyZoom")
        buddy.reload()
        if !buddy.isVisible { buddy.show() }
        buddy.post(buddyPayload())
    }

    @objc private func pickImage(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose your buddy character image"
        panel.allowedFileTypes = ["png", "gif", "webp", "svg", "jpg", "jpeg"]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "buddyImage")
        buddy.reload()
        if !buddy.isVisible { buddy.show() }
        buddy.post(buddyPayload())
    }

    @objc private func toggleNotify(_ sender: NSMenuItem) {
        let on = !(cfg.notifyOnInput)
        UserDefaults.standard.set(on, forKey: "notifyOnInput")
        cfg.notifyOnInput = on
        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        // The row for this state says "needs your OK in System Settings", so
        // clicking it has to go there. It counts as on, so the plain toggle
        // would read the click as "turn it off" and silently unregister the
        // item the user was trying to approve.
        if case .needsApproval = LoginItem.state() {
            LoginItem.openSystemSettings()
            return
        }
        let turningOn = !LoginItem.isOn
        let message = LoginItem.set(turningOn)
        // Remember the choice, so an upgrade does not quietly re-enable
        // something the user switched off — but only once it took, or a failed
        // attempt would leave the self-heal trying to restore it for ever.
        if message == nil || !turningOn || LoginItem.isOn {
            UserDefaults.standard.set(turningOn, forKey: "openAtLoginChosen")
        }
        guard let message else { return }
        let a = NSAlert()
        a.messageText = LoginItem.isOn == turningOn ? "Almost — one more step" : "Couldn't change the login item"
        a.informativeText = message
        a.alertStyle = .informational
        if case .needsApproval = LoginItem.state() {
            a.addButton(withTitle: "Open System Settings")
            a.addButton(withTitle: "Later")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { LoginItem.openSystemSettings() }
            return
        }
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc private func resetStates(_ sender: NSMenuItem) {
        if let files = try? FileManager.default.contentsOfDirectory(at: StateReader.stateDir, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "json" { try? FileManager.default.removeItem(at: f) }
        }
        refresh()
    }

    // MARK: Notifications

    private func notifyIfNeeded() {
        guard cfg.notifyOnInput else { lastNotifiedWaiting.removeAll(); return }
        let now = Date().timeIntervalSince1970 * 1000
        var waitingNow: Set<String> = []
        for s in sessions where StateReader.effectiveState(s, now, cfg) == .waiting {
            waitingNow.insert(s.id)
            if lastNotifiedWaiting.contains(s.id) { continue }
            let c = UNMutableNotificationContent()
            c.title = "Claude needs you — \(s.project)"
            c.body = s.reason == "question" ? "Claude has a question."
                : s.reason == "agent" ? "A subagent is waiting on your input."
                : "A permission prompt is waiting."
            c.sound = .default
            let req = UNNotificationRequest(identifier: "pulse-\(s.id)-\(Int(now))", content: c, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
        lastNotifiedWaiting = waitingNow
    }
}
