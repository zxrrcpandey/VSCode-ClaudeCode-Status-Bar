// Opening the chat a banner or a menu row is about, in the window it lives in.
//
// Claude Code's extension answers vscode://anthropic.claude-code/open?session=…
// in whichever VS Code window has the focus, and looks for the chat among that
// window's own. So the right window has to come forward first. Which folders are
// open is written down by the same extension, one ~/.claude/ide/*.lock a window.

import AppKit
import Darwin

enum ChatOpener {
    private static let vscodeID = "com.microsoft.VSCode"

    /// The folder of an open VS Code window this session belongs to. nil when
    /// there is none, or when the chat is not one of VS Code's: opening a chat
    /// that is running in a terminal would start a second copy of it.
    static func window(for s: Session) -> String? {
        guard s.host == "claude-vscode" else { return nil }
        let cwds = s.cwds.isEmpty ? [s.cwd].compactMap { $0 } : s.cwds
        return bestFolder(for: cwds, among: openFolders())
    }

    /// The deepest open folder holding one of the session's, trying the folder
    /// it started in first: the later ones are wherever its shell has been.
    static func bestFolder(for cwds: [String], among open: [String]) -> String? {
        for c in cwds {
            let hit = open.filter { c == $0 || c.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
                .max { $0.count < $1.count }
            if let hit { return hit }
        }
        return nil
    }

    private static func openFolders() -> [String] {
        let dir = PulseSetup.claudeDir.appendingPathComponent("ide")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "lock" }.compactMap { f in
            guard let d = try? Data(contentsOf: f),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  (o["ideName"] as? String) == "Visual Studio Code",
                  // A window that crashed leaves its file behind.
                  let pid = o["pid"] as? Int, kill(pid_t(pid), 0) == 0,
                  // Asking for one folder of a several-folder workspace would
                  // open a new window on it.
                  let folders = o["workspaceFolders"] as? [String], folders.count == 1
            else { return nil }
            return folders[0]
        }
    }

    static func link(_ id: String, prompt: String? = nil) -> URL? {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        var c = URLComponents()
        c.scheme = "vscode"
        c.host = "anthropic.claude-code"
        c.path = "/open"
        c.queryItems = [URLQueryItem(name: "session", value: id)]
            + (prompt.map { [URLQueryItem(name: "prompt", value: $0)] } ?? [])
        return c.url
    }

    /// With `prompt`, the message box is filled in; nothing is sent.
    @discardableResult
    static func open(_ s: Session, prompt: String? = nil) -> Bool {
        guard let folder = window(for: s), let url = link(s.id, prompt: prompt),
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: vscodeID) else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([URL(fileURLWithPath: folder)], withApplicationAt: app, configuration: cfg) { _, err in
            guard err == nil else { return }
            // Handed over, not yet in front: nothing reports when the window
            // has the focus, and the link goes to whichever one does.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { NSWorkspace.shared.open(url) }
        }
        return true
    }
}
