import AppKit
import Foundation

/// The way other programs hand Oha text to summarise and speak.
///
/// A program runs `Oha --announce <source>` with text (or a Claude Code hook's JSON)
/// on standard input. That short-lived process drops the text in a private inbox and
/// pings the running app, which summarises and speaks it.
enum Announce {
    struct Message: Codable {
        var source: String
        var text: String
        var folder: String?
        /// Claude Code's transcript file for the session, used to tell which session is the current one.
        var transcript: String?
    }

    static let notification = Notification.Name("local.oha.readaloud.announce")
    static let inbox = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Oha/inbox", isDirectory: true)

    // MARK: Sending side (runs in the short-lived helper process)

    /// Returns true when this launch was a hand-off and the process should exit.
    static func runHelperIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--announce") else { return false }
        let source = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : "other"

        // Nothing to do unless the app itself is running.
        let me = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "local.oha.readaloud")
            .contains { $0.processIdentifier != me }
        guard running else { return true }

        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let message = message(from: input, source: source) else { return true }
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let name = UUID().uuidString + ".json"
            let file = inbox.appendingPathComponent(name)
            try JSONEncoder().encode(message).write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            DistributedNotificationCenter.default().postNotificationName(
                notification, object: name, userInfo: nil, deliverImmediately: true)
        } catch {}
        return true
    }

    private static func message(from input: Data, source: String) -> Message? {
        // A Claude Code hook sends JSON; anything else is treated as the text itself.
        if let object = try? JSONSerialization.jsonObject(with: input) as? [String: Any] {
            let folder = (object["cwd"] as? String).map { ($0 as NSString).lastPathComponent }
            var text = object["last_assistant_message"] as? String ?? object["text"] as? String
            if text == nil, let path = object["transcript_path"] as? String {
                text = lastReply(inTranscript: path)
            }
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Message(source: source, text: text, folder: folder,
                           transcript: object["transcript_path"] as? String)
        }
        guard let text = String(data: input, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Message(source: source, text: text, folder: nil, transcript: nil)
    }

    /// The text of the last assistant message in a Claude Code transcript file.
    private static func lastReply(inTranscript path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 600_000 ? size - 600_000 : 0)
        guard let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8) else { return nil }
        for line in tail.split(separator: "\n").reversed() {
            guard let data = line.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  entry["type"] as? String == "assistant",
                  entry["isSidechain"] as? Bool != true,
                  let message = entry["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            let text = content.filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return nil
    }

    // MARK: Receiving side (runs in the app)

    @MainActor
    static func listen(_ handler: @escaping @MainActor (Message) -> Void) {
        // Anything left over from an earlier run is stale.
        try? FileManager.default.removeItem(at: inbox)
        DistributedNotificationCenter.default().addObserver(
            forName: notification, object: nil, queue: .main
        ) { note in
            guard let name = note.object as? String, !name.contains("/"), name.hasSuffix(".json") else { return }
            let file = inbox.appendingPathComponent(name)
            defer { try? FileManager.default.removeItem(at: file) }
            guard let data = try? Data(contentsOf: file),
                  let message = try? JSONDecoder().decode(Message.self, from: data) else { return }
            MainActor.assumeIsolated { handler(message) }
        }
    }
}

/// Works out which Claude Code session the person is working in.
///
/// Claude Code does not say which session is on screen, so the current session is taken
/// to be the one the person most recently sent a message to. Any other session that
/// finishes is a background session.
enum ClaudeSessions {
    static func isCurrent(transcript path: String) -> Bool {
        // If this session's own prompt cannot be found, speak: silence would be the worse mistake.
        guard let mine = lastPromptTime(in: path) else { return true }
        let projects = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        let recent = Date().addingTimeInterval(-12 * 3600)
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.pathExtension == "jsonl" && file.path != path {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard let modified, modified > recent else { continue }
                if let theirs = lastPromptTime(in: file.path), theirs > mine { return false }
            }
        }
        return true
    }

    /// Timestamp of the last message a person typed or spoke in a transcript. Timestamps are
    /// ISO 8601 in UTC, so comparing the strings orders them correctly.
    private static func lastPromptTime(in path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 3_000_000 ? size - 3_000_000 : 0)
        guard let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8) else { return nil }
        for line in tail.split(separator: "\n").reversed() {
            // Cheap filter before parsing: most lines are tool output.
            guard line.contains("\"user\""),
                  let data = line.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  entry["type"] as? String == "user",
                  entry["isSidechain"] as? Bool != true,
                  entry["isMeta"] as? Bool != true,
                  let timestamp = entry["timestamp"] as? String else { continue }
            if let origin = entry["origin"] as? [String: Any] {
                if origin["kind"] as? String == "human" { return timestamp }
                continue
            }
            // Older or terminal sessions carry no origin: a plain-text message that is not a system note.
            if let text = (entry["message"] as? [String: Any])?["content"] as? String, !text.hasPrefix("<") {
                return timestamp
            }
        }
        return nil
    }
}

/// Adds or removes the Claude Code hook that sends each finished reply to Oha.
enum ClaudeHook {
    private static let marker = "--announce claude-code"
    private static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    private static var settingsFile: URL { folder.appendingPathComponent("settings.json") }

    /// Claude Code keeps its settings in ~/.claude; no folder means it is not installed.
    static var claudeCodeFound: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static var command: String {
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return "'\(path.replacingOccurrences(of: "'", with: "'\\''"))' \(marker)"
    }

    enum Failure: Error { case unreadableSettings }

    private static func read() throws -> [String: Any] {
        guard let data = try? Data(contentsOf: settingsFile) else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.unreadableSettings
        }
        return object
    }

    private static func isOurs(_ group: Any) -> Bool {
        guard let hooks = (group as? [String: Any])?["hooks"] as? [[String: Any]] else { return false }
        return hooks.contains { ($0["command"] as? String)?.contains(marker) == true }
    }

    private static func installedCommand(in settings: [String: Any]) -> String? {
        let groups = (settings["hooks"] as? [String: Any])?["Stop"] as? [Any] ?? []
        for group in groups where isOurs(group) {
            let hooks = (group as? [String: Any])?["hooks"] as? [[String: Any]] ?? []
            return hooks.compactMap { $0["command"] as? String }.first { $0.contains(marker) }
        }
        return nil
    }

    static var isInstalled: Bool { (try? read()).flatMap(installedCommand) != nil }

    /// True when the hook points at a different copy of Oha than the one running.
    static var needsRepair: Bool {
        guard let installed = (try? read()).flatMap(installedCommand) else { return false }
        return installed != command
    }

    static func install() throws {
        var settings = try read()
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        var stop = (hooks["Stop"] as? [Any] ?? []).filter { !isOurs($0) }
        stop.append(["hooks": [["type": "command", "command": command, "timeout": 10]]])
        hooks["Stop"] = stop
        settings["hooks"] = hooks
        try write(settings)
        Log.write("claude code hook: installed")
    }

    static func remove() throws {
        var settings = try read()
        guard var hooks = settings["hooks"] as? [String: Any] else { return }
        let stop = (hooks["Stop"] as? [Any] ?? []).filter { !isOurs($0) }
        if stop.isEmpty { hooks.removeValue(forKey: "Stop") } else { hooks["Stop"] = stop }
        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
        try write(settings)
        Log.write("claude code hook: removed")
    }

    private static func write(_ settings: [String: Any]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Keep one untouched copy of the file as it was before Oha first changed it.
        let backup = folder.appendingPathComponent("settings.json.before-oha")
        if FileManager.default.fileExists(atPath: settingsFile.path),
           !FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.copyItem(at: settingsFile, to: backup)
        }
        let data = try JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: settingsFile, options: .atomic)
    }
}
