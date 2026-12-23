import Foundation

struct TargetInfo: Decodable, Identifiable {
    var id: String { address }
    let address: String
    let name: String?
    let agent: String
    let whereLabel: String?
    let cwd: String?
    let status: String?
    let turn: Int?

    enum CodingKeys: String, CodingKey {
        case address, name, agent, cwd, status, turn
        case whereLabel = "where"
    }

    var label: String {
        let parts = [name, agent, whereLabel ?? cwd].compactMap { $0 }
        return "\(address) " + parts.joined(separator: " · ")
    }
}

/// This Mac's `hc` (herdr-core) client: sees every machine and workspace
/// the Herdr app is connected to. Addresses are "t1" (local) or
/// "server/t25" (a terminal on a connected machine named "server").
struct HcClient {
    let hcPath: String

    init() {
        let candidates = [
            // The home folder, not /Users/<login>: the two differ when an account is renamed.
            NSHomeDirectory() + "/.local/bin/hc",
            "/opt/homebrew/bin/hc",
            "/usr/local/bin/hc",
            "hc",
        ]
        hcPath = candidates.first { $0 == "hc" || FileManager.default.isExecutableFile(atPath: $0) } ?? "hc"
    }

    struct HcError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static let callTimeout: TimeInterval = 20

    private func run(_ args: [String], stdin: Data? = nil) async throws -> String {
        let hcPath = self.hcPath
        // The pipe reads and the wait block a thread, so they run on a GCD
        // queue: blocked Swift-concurrency threads would starve the pool that
        // every other async task in the app shares.
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                once.resume(with: Result { try Self.runBlocking(hcPath, args, stdin: stdin) })
            }
            // The turn moves on even if a grandchild (hc's ssh) keeps the pipe
            // open after hc itself is stopped; that read then ends on its own.
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.callTimeout + 5) {
                once.resume(with: .failure(HcError("hc \(args.first ?? "") gave no answer in \(Int(Self.callTimeout)) s")))
            }
        }
    }

    /// Resumes a continuation exactly once, from whichever side finishes first.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        init(_ continuation: CheckedContinuation<String, Error>) { self.continuation = continuation }
        func resume(with result: Result<String, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(with: result)
        }
    }

    private static func runBlocking(_ hcPath: String, _ args: [String], stdin: Data?) throws -> String {
        do {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: hcPath)
            process.arguments = args
            let outPipe = Pipe()
            let errPipe = Pipe()
            let inPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = inPipe
            do {
                try process.run()
            } catch {
                throw HcError("cannot run \(hcPath): \(error)")
            }
            // A stalled hc (a slow ssh hop, a wedged herdr) would otherwise hold
            // its turn forever; every call here is a short request and answer.
            let deadline = DispatchWorkItem { [process] in
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + HcClient.callTimeout, execute: deadline)
            defer { deadline.cancel() }
            // Read stderr alongside stdout: reading them in turn deadlocks once
            // hc fills the stderr pipe while stdout is still open.
            var errData = Data()
            let errDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                errDone.signal()
            }
            // `hc connect` answers each request line and exits at EOF.
            if let stdin { inPipe.fileHandleForWriting.write(stdin) }
            try? inPipe.fileHandleForWriting.close()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            errDone.wait()
            process.waitUntilExit()
            if process.terminationReason == .uncaughtSignal {
                throw HcError("hc \(args.first ?? "") gave no answer in \(Int(HcClient.callTimeout)) s")
            }
            if process.terminationStatus != 0 {
                let err = String(data: errData, encoding: .utf8) ?? ""
                throw HcError("hc \(args.first ?? "") rc=\(process.terminationStatus): \(err.prefix(200))")
            }
            return String(data: outData, encoding: .utf8) ?? ""
        }
    }

    private struct LsResponse: Decodable {
        let terminals: [TargetInfo]
    }

    private struct GetResponse: Decodable {
        let status: StatusBox?
        let turn: Int?
        let labels: [String: String]?
        struct StatusBox: Decodable { let state: String?; let kind: String? }
    }

    /// One `hc get`: agent state ("idle", "working", "done", "blocked", "")
    /// and the agent's turn counter.
    struct Info {
        let state: String
        /// Why a blocked terminal is blocked: "permission", "question", ...
        let kind: String
        let turn: Int?
        /// The `parley.session` label, restamped by the agent's session-start
        /// hook (startup, `/clear`, resume, compaction). nil without the hook.
        let session: String?
    }

    func listTargets() async throws -> [TargetInfo] {
        let text = try await run(["ls"])
        let decoded = try JSONDecoder().decode(LsResponse.self, from: Data(text.utf8))
        return decoded.terminals.filter {
            ($0.agent == "pi" || $0.agent == "claude-code")
        }
    }

    func info(_ address: String) async -> Info? {
        guard let text = try? await run(["get", address]),
            let decoded = try? JSONDecoder().decode(GetResponse.self, from: Data(text.utf8))
        else { return nil }
        return Info(
            state: decoded.status?.state ?? "",
            kind: decoded.status?.kind ?? "",
            turn: decoded.turn,
            session: decoded.labels?["parley.session"]
        )
    }

    /// One JSON-RPC call over `hc connect` (the API `hc schema` describes).
    private func rpc(_ method: String, _ params: [String: Any]) async throws -> Any? {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
        var line = try JSONSerialization.data(withJSONObject: request)
        line.append(0x0A)
        let text = try await run(["connect"], stdin: line)
        guard let first = text.split(separator: "\n").first,
            let object = try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any]
        else { throw HcError("\(method): no reply") }
        if let error = object["error"] as? [String: Any] {
            throw HcError("\(method): \(error["message"] ?? "error")")
        }
        return object["result"]
    }

    /// The terminal in the pane Herdr has focused, as an hc address
    /// ("t3" or "server/t24"), or nil when the focused pane shows no terminal.
    ///
    /// Herdr exposes no focus fact through hc, so this joins two sources: the
    /// app's own view state (active space -> its selected tab -> that tab's
    /// focused pane id; written by Herdr on every focus change) and the
    /// machine's `herdr-app` layout document (pane id -> terminal).
    func focusedTerminal() async -> String? {
        guard let paneID = Self.focusedPaneID() else { return nil }
        let machine: String?
        let barePane: String
        if let slash = paneID.firstIndex(of: "/") {
            machine = String(paneID[..<slash])
            barePane = String(paneID[paneID.index(after: slash)...])
        } else {
            machine = nil
            barePane = paneID
        }
        var params: [String: Any] = ["name": "herdr-app"]
        if let machine { params["on"] = machine }
        guard let result = try? await rpc("doc.get", params) as? [String: Any],
            let terminal = Self.terminal(inPane: barePane, of: result["value"] as Any)
        else { return nil }
        return machine.map { "\($0)/\(terminal)" } ?? terminal
    }

    /// The reply a Parley end-of-turn hook published for this terminal
    /// (herdr-core document `parley-reply-<terminal>` on its machine).
    struct PublishedReply {
        let version: Int
        let prompt: String
        let blocks: [String]
        /// Per-block delivery direction from `<so dir="…">`, "" for none;
        /// parallel to `blocks` (missing from older hooks).
        let directions: [String]
        let done: Bool
    }

    func publishedReply(_ address: String) async -> PublishedReply? {
        let (machine, terminal) = Self.split(address)
        var params: [String: Any] = ["name": "parley-reply-\(terminal)"]
        if let machine { params["on"] = machine }
        guard let result = try? await rpc("doc.get", params) as? [String: Any] else { return nil }
        let version = result["version"] as? Int ?? 0
        let value = result["value"] as? [String: Any]
        return PublishedReply(
            version: version,
            prompt: value?["prompt"] as? String ?? "",
            blocks: value?["blocks"] as? [String] ?? [],
            directions: value?["directions"] as? [String] ?? [],
            done: value?["done"] as? Bool ?? false
        )
    }

    /// A permission prompt an agent is blocked on, published by its hook as
    /// the herdr-core document `parley-ask-<terminal>` on its machine (read
    /// exactly like the reply doc). Live only while the terminal's status
    /// is `blocked`.
    struct PublishedAsk {
        let version: Int
        let id: String
        let harness: String
        let tool: String
        let command: String
        let reason: String
        /// A few plain words for what is asked ("delete build"), to read
        /// aloud in place of the raw command. Empty from older hooks.
        let summary: String
        let updatedMs: Int
    }

    func publishedAsk(_ address: String) async -> PublishedAsk? {
        let (machine, terminal) = Self.split(address)
        var params: [String: Any] = ["name": "parley-ask-\(terminal)"]
        if let machine { params["on"] = machine }
        guard let result = try? await rpc("doc.get", params) as? [String: Any] else { return nil }
        let value = result["value"] as? [String: Any]
        return PublishedAsk(
            version: result["version"] as? Int ?? 0,
            id: value?["id"] as? String ?? "",
            harness: value?["harness"] as? String ?? "",
            tool: value?["tool"] as? String ?? "",
            command: value?["command"] as? String ?? "",
            reason: value?["reason"] as? String ?? "",
            summary: value?["summary"] as? String ?? "",
            updatedMs: value?["updated_ms"] as? Int ?? 0
        )
    }

    /// A question an agent is blocked on, published by its hook as the
    /// herdr-core document `parley-question-<terminal>` on its machine.
    /// Live only while the terminal's status is `blocked` with kind
    /// `question`.
    struct PublishedQuestion {
        let version: Int
        let id: String
        let harness: String
        let question: String
        let options: [(label: String, description: String)]
        let updatedMs: Int
    }

    func publishedQuestion(_ address: String) async -> PublishedQuestion? {
        let (machine, terminal) = Self.split(address)
        var params: [String: Any] = ["name": "parley-question-\(terminal)"]
        if let machine { params["on"] = machine }
        guard let result = try? await rpc("doc.get", params) as? [String: Any] else { return nil }
        let value = result["value"] as? [String: Any]
        let rawOptions = value?["options"] as? [[String: Any]] ?? []
        return PublishedQuestion(
            version: result["version"] as? Int ?? 0,
            id: value?["id"] as? String ?? "",
            harness: value?["harness"] as? String ?? "",
            question: value?["question"] as? String ?? "",
            options: rawOptions.compactMap { option in
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                return (label, option["description"] as? String ?? "")
            },
            updatedMs: value?["updated_ms"] as? Int ?? 0
        )
    }

    /// "server/t24" -> ("server", "t24"); "t3" -> (nil, "t3").
    static func split(_ address: String) -> (String?, String) {
        guard let slash = address.firstIndex(of: "/") else { return (nil, address) }
        return (String(address[..<slash]), String(address[address.index(after: slash)...]))
    }

    static var herdrAppHome: URL {
        if let custom = ProcessInfo.processInfo.environment["HERDR_APP_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/herdr-app")
    }

    static var viewStateURL: URL { herdrAppHome.appendingPathComponent("view.json") }

    private static func focusedPaneID() -> String? {
        guard let data = try? Data(contentsOf: viewStateURL),
            let view = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let active = view["active"] as? String,
            let tab = (view["spaces"] as? [String: String])?[active],
            let tabState = (view["tabs"] as? [String: Any])?[tab] as? [String: Any]
        else { return nil }
        // A zoomed pane is the only one on screen, so it wins over "focused".
        return (tabState["zoomed"] as? String) ?? (tabState["focused"] as? String)
    }

    /// Depth-first search of the layout tree for the block with this id.
    private static func terminal(inPane paneID: String, of node: Any) -> String? {
        if let dict = node as? [String: Any] {
            if dict["id"] as? String == paneID,
                let content = dict["content"] as? [String: Any],
                let terminal = content["terminal"] as? String
            {
                return terminal
            }
            for value in dict.values {
                if let found = terminal(inPane: paneID, of: value) { return found }
            }
        } else if let array = node as? [Any] {
            for value in array {
                if let found = terminal(inPane: paneID, of: value) { return found }
            }
        }
        return nil
    }

    func send(_ address: String, _ text: String) async throws {
        _ = try await run(["send", address, text])
    }

    func read(_ address: String) async throws -> String {
        try await run(["read", "--lines", "80", address])
    }

    func interrupt(_ address: String) async {
        _ = try? await run(["interrupt", address])
    }

    /// Sends keystrokes to a terminal (`hc keys <address> <key>...`), the
    /// way a user pressing them in the pane would. Used to answer a
    /// permission prompt: "enter" or "1" approves, "escape" denies.
    func keys(_ address: String, _ keys: [String]) async throws {
        _ = try await run(["keys", address] + keys)
    }
}
