import Foundation

// The models behind command mode and translation. One command line program per provider, which the user has installed and signed in to.
// The model never gets tools, because the screens it sees hold texts of strangers. Nothing here writes the screen or the speech to a log or to disk.

enum ModelProvider: String, CaseIterable {
    case claude, codex, antigravity

    var title: String { ["claude": "Claude", "codex": "Codex", "antigravity": "Antigravity"][rawValue]! }
    var command: String { self == .antigravity ? "agy" : rawValue }
    var signIn: String { self == .codex ? "run codex login" : "run \(command) and sign in" }
    /// Shown in Settings when it is chosen; https://antigravity.google/terms, read 2026-12-24.
    var warning: String? {
        self == .antigravity ? "Google's terms may not allow this use, and Google may suspend your Antigravity access. "
            + "It may also read what is sent, unless that is turned off in Antigravity's settings." : nil
    }
    /// Chosen first in Settings, when it is on the list.
    var firstModel: String? { ["claude": "sonnet", "antigravity": "gemini-helium"][rawValue] }
    /// The same for translation: part of the name of a small fast model.
    var smallModel: String { ["claude": "haiku", "codex": "luna", "antigravity": "gemini-helium"][rawValue]! }
}

struct ModelFailure: Error, Equatable, CustomStringConvertible {
    enum Kind: String { case missing, outdated, signedOut, limit, timeout, died, tool }
    let provider: ModelProvider, kind: Kind
    init(_ provider: ModelProvider, _ kind: Kind) { (self.provider, self.kind) = (provider, kind) }

    var description: String { kind.rawValue }
    /// A new process may do better.
    var canRestart: Bool { kind == .timeout || kind == .died }
    /// For the user.
    var message: String {
        switch kind {
        case .missing: return "The \(provider.command) command was not found"
        case .outdated: return "This version of \(provider.title) cannot run without tools: update it"
        case .signedOut: return "\(provider.title) is signed out: \(provider.signIn)"
        case .limit: return "The \(provider.title) usage limit is reached"
        case .timeout: return "\(provider.title) did not answer in time"
        case .died: return "\(provider.title) stopped unexpectedly"
        case .tool: return "\(provider.title) wanted to use a tool and was stopped"
        }
    }
}

/// Numbers of one answer.
struct ModelStats { var firstLine: TimeInterval = 0, total: TimeInterval = 0, input = 0, output = 0, thought = false, thinking = 0 }  // `thinking`: tokens, 0 also when not told

// ─── Programs ───────────────────────────────────────────────────────────

enum CLI {
    /// An empty folder to run in: no project files for the model.
    static var folder: URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speechi-command", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// In the usual places; needs no shell.
    static func usual(_ provider: ModelProvider) -> String? {
        let home = NSHomeDirectory(), extra = provider == .claude ? ["\(home)/.claude/local"] : []
        return first(provider.command, in: ["\(home)/.local/bin"] + extra + ["/opt/homebrew/bin", "/usr/local/bin"])
    }

    static func find(_ provider: ModelProvider) async -> String? {
        if let path = usual(provider), await loginPath != nil || !isScript(path) { return path }
        let path = await readLoginPath()
        return usual(provider) ?? first(provider.command, in: (path ?? "").split(separator: ":").map(String.init))
    }

    /// true = it is certain that there is no such program; where it cannot be said yet, the first turn says so.
    @MainActor static func isMissing(_ provider: ModelProvider) -> Bool {
        guard let loginPath, usual(provider) == nil else { return false }
        return first(provider.command, in: loginPath.split(separator: ":").map(String.init)) == nil
    }

    private static func first(_ command: String, in folders: [String]) -> String? {
        folders.map { "\($0)/\(command)" }.first(where: FileManager.default.isExecutableFile)
    }

    /// Installed with npm: it needs `node` from the PATH.
    static func isScript(_ path: String) -> Bool {
        (try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)).read(upToCount: 2)) == Data("#!".utf8)
    }

    @MainActor static func environment(for path: String, _ provider: ModelProvider) -> [String: String] {
        var all = ProcessInfo.processInfo.environment
        if provider == .antigravity {
            all = all.filter { key, _ in !key.hasPrefix("ANTIGRAVITY_") && !key.hasPrefix("OTEL_") }  // other folders, export of logs
            all["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1"
        }
        if provider == .claude {
            // What tells `claude` how the user signs in stays, an API key too; settings of a session around us go.
            all = all.filter { key, _ in key == "CLAUDE_CODE_OAUTH_TOKEN" || key.hasPrefix("CLAUDE_CODE_USE_") || !key.hasPrefix("CLAUDE") && !key.hasPrefix("OTEL_") && key != "MAX_THINKING_TOKENS" }
            // No usage metrics, error reports, updates and plugin sync, and no list of the user's connectors.
            all["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            all["ENABLE_CLAUDEAI_MCP_SERVERS"] = "false"
        }
        all["PATH"] = [(path as NSString).deletingLastPathComponent, loginPath, all["PATH"]].compactMap { $0 }.joined(separator: ":")
        return all
    }

    /// The PATH of the user's login shell: an app started from the Finder has a short one. nil = not read yet, or not readable.
    @MainActor private(set) static var loginPath: String?
    @MainActor private static var reading: Task<String?, Never>?

    /// Once per run of the app.
    @MainActor @discardableResult static func readLoginPath() async -> String? {
        let task = reading ?? Task {
            let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh", mark = "speechi-path"
            let text = await output(of: shell, ["-l", "-i", "-c", "echo \(mark); /usr/bin/printenv PATH; echo \(mark)"], ProcessInfo.processInfo.environment, timeout: 5) {
                $0.components(separatedBy: "\(mark)\n").count > 2  // what the user's own files print stands around it
            }
            let parts = (text ?? "").components(separatedBy: "\(mark)\n")
            return parts.count > 2 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
        reading = task
        loginPath = await task.value
        return loginPath
    }

    /// Runs a program for one answer, then stops it. Returns all it wrote until that is enough, until its end or the timeout; nil = it did not start.
    static func output(of path: String, _ arguments: [String], _ environment: [String: String], input: String = "", timeout: TimeInterval = 15, files: PrivateFolder? = nil,
                       until isEnough: @escaping (String) -> Bool = { _ in false }) async -> String? {
        await withCheckedContinuation { answer in
            let queue = DispatchQueue(label: "speechi.command.once")
            queue.async {
                let process = Process(), sin = Pipe(), sout = Pipe()
                var data = Data(), isOver = false
                func finish() {
                    guard !isOver else { return }
                    isOver = true
                    sout.fileHandleForReading.readabilityHandler = nil
                    try? sin.fileHandleForWriting.close()
                    stop(process)
                    answer.resume(returning: String(decoding: data, as: UTF8.self))
                }
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.environment = environment
                process.currentDirectoryURL = folder
                process.standardInput = input.isEmpty ? FileHandle.nullDevice : sin
                process.standardOutput = sout
                process.standardError = input.isEmpty ? sout : FileHandle.nullDevice  // JSON stays clean
                _ = fcntl(sin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                sout.fileHandleForReading.readabilityHandler = { file in
                    let new = file.availableData
                    if new.isEmpty { file.readabilityHandler = nil }
                    queue.async {
                        data.append(new)
                        if new.isEmpty || isEnough(String(decoding: data, as: UTF8.self)) { finish() }
                    }
                }
                files?.belongs(to: process)
                do { try process.run() } catch { isOver = true; files?.delete(); return answer.resume(returning: nil) }
                if !input.isEmpty { try? sin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
                queue.asyncAfter(deadline: .now() + timeout) { finish() }
            }
        }
    }

    static func stop(_ process: Process) {
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    }

    static func line(_ message: [String: Any]) -> Data { ((try? JSONSerialization.data(withJSONObject: message)) ?? Data()) + [0x0A] }
    static func object(_ line: some Sequence<UInt8>) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] }
}

/// A new folder that only the user can read, for a program that cannot be kept from saving its conversations (`agy`). It is deleted as soon as the program has ended.
/// The lock file in it is the proof that it is ours; macOS gives the lock back when Speechi ends, also in a crash.
final class PrivateFolder: @unchecked Sendable {
    private static let prefix = "speechi-private-", lockName = "speechi.lock"
    private static let guarding = NSLock()
    nonisolated(unsafe) private static var open: [ObjectIdentifier: PrivateFolder] = [:]

    let path: String
    private let lock: Int32
    private var process: Process?
    private let deleting = NSLock()
    private var isDeleted = false

    /// nil = it could not be made.
    init?(in parent: String = NSTemporaryDirectory()) {
        var name = Array((parent as NSString).appendingPathComponent("\(Self.prefix)XXXXXX").utf8CString)
        guard mkdtemp(&name) != nil else { return nil }  // new, mode 700
        path = String(cString: name)
        lock = Darwin.open("\(path)/\(Self.lockName)", O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { rmdir(path); return nil }
        Self.guarding.withLock { Self.open[ObjectIdentifier(self)] = self }
    }

    /// Before the process runs.
    func belongs(to process: Process) {
        Self.guarding.withLock { self.process = process }
        process.terminationHandler = { _ in self.delete() }
    }

    /// Returns when it is gone, also when another thread has begun with it.
    func delete() {
        deleting.withLock {
            guard !isDeleted else { return }
            isDeleted = true
            if Self.isOurs(path) { Self.remove(path) }
            close(lock)
        }
        Self.guarding.withLock { (Self.open[ObjectIdentifier(self)], process) = (nil, nil) }
    }

    /// The lock file goes last: what an interrupted deletion leaves is still known as ours. Removes links, never what they point to.
    private static func remove(_ path: String) {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: path)) ?? [] where name != lockName { try? files.removeItem(atPath: "\(path)/\(name)") }
        try? files.removeItem(atPath: path)
    }

    /// When Speechi quits: there is no time for a friendly end.
    static func deleteAll() {
        for folder in guarding.withLock({ Array(open.values) }) {
            if let process = guarding.withLock({ folder.process }), process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                for _ in 0..<100 where process.isRunning { usleep(10_000) }
            }
            folder.delete()
        }
    }

    /// What a crash has left. A folder whose Speechi still runs is locked and stays.
    static func deleteLeftovers(in parent: String = NSTemporaryDirectory()) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] {
            let path = (parent as NSString).appendingPathComponent(name)
            guard isOurs(path) else { continue }
            let lock = Darwin.open("\(path)/\(lockName)", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard lock >= 0 else { continue }
            if flock(lock, LOCK_EX | LOCK_NB) == 0 { remove(path) }
            close(lock)
        }
    }

    /// The name, a real folder and no link, of this user and for nobody else, with our lock file in it.
    private static func isOurs(_ path: String) -> Bool {
        var folder = stat(), file = stat()
        return (path as NSString).lastPathComponent.range(of: "^\(prefix)[A-Za-z0-9]{6}$", options: .regularExpression) != nil
            && lstat(path, &folder) == 0 && folder.st_mode & S_IFMT == S_IFDIR && folder.st_uid == getuid() && folder.st_mode & 0o777 == 0o700
            && lstat("\(path)/\(lockName)", &file) == 0 && file.st_mode & S_IFMT == S_IFREG && file.st_uid == getuid()
    }
}

// ─── Lists ──────────────────────────────────────────────────────────────

struct ModelChoice: Codable, Equatable {
    var id: String, title: String, efforts: [String]  // the lowest first; none = the model has no such setting
    var pinned: String?  // the version an alias stands for now

    /// The list with the saved model in it, also when the program does not name it (any more): a choice stays valid until the user changes it.
    static func offer(_ list: [ModelChoice], keeping id: String, _ effort: String) -> [ModelChoice] {
        guard !id.isEmpty, !list.contains(where: { $0.id == id }) else { return list }
        return list + [ModelChoice(id: id, title: id, efforts: list.first { $0.pinned == id }?.efforts ?? (effort.isEmpty ? [] : [effort]))]
    }
}

/// What the installed programs offer; asking them costs no turn.
enum ModelCatalog {
    private static func key(_ provider: ModelProvider) -> String { "commandModels.\(provider.rawValue)" }

    /// The last good list.
    static func saved(_ provider: ModelProvider) -> [ModelChoice] {
        UserDefaults.standard.data(forKey: key(provider)).flatMap { try? JSONDecoder().decode([ModelChoice].self, from: $0) } ?? []
    }

    static func save(_ list: [ModelChoice], of provider: ModelProvider) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key(provider))
    }

    static func load(_ provider: ModelProvider, executable: String? = nil) async -> Result<[ModelChoice], ModelFailure> {
        var path = executable
        if path == nil { path = await CLI.find(provider) }
        guard let path, FileManager.default.isExecutableFile(atPath: path) else { return .failure(ModelFailure(provider, .missing)) }
        let arguments: [String], messages: [[String: Any]], files = provider == .antigravity ? PrivateFolder() : nil
        switch provider {
        case .claude:
            arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--tools", "", "--strict-mcp-config",
                         "--setting-sources", "", "--no-session-persistence"]
            messages = [["type": "control_request", "request_id": "1", "request": ["subtype": "initialize"]]]
        case .codex:
            arguments = CodexModel.program
            messages = [["id": 1, "method": "initialize", "params": CodexModel.hello], ["method": "initialized"],
                        ["id": 2, "method": "account/read", "params": [:] as [String: Any]], ["id": 3, "method": "model/list", "params": ["limit": 100]]]
        case .antigravity:  // `agy models` would write its log under ~/.gemini
            guard let files else { return .failure(ModelFailure(provider, .died)) }
            arguments = AntigravityModel.program(files)
            messages = [["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": AntigravityModel.hello],
                        ["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": CLI.folder.path, "mcpServers": [Any]()] as [String: Any]]]
        }
        let input = messages.map { String(decoding: CLI.line($0), as: UTF8.self) }.joined()
        let text = await CLI.output(of: path, arguments, CLI.environment(for: path, provider), input: input, files: files) {
            $0.hasSuffix("\n") && read($0, of: provider) != nil
        }
        return text.flatMap { read($0, of: provider) } ?? .failure(ModelFailure(provider, .died))
    }

    /// nil = the answer is not complete.
    static func read(_ text: String, of provider: ModelProvider) -> Result<[ModelChoice], ModelFailure>? {
        func result(_ list: [ModelChoice]) -> Result<[ModelChoice], ModelFailure> { list.isEmpty ? .failure(ModelFailure(provider, .died)) : .success(list) }
        let lines = text.split(whereSeparator: \.isNewline)
        switch provider {
        case .claude:
            guard let answer = lines.lazy.compactMap({ CLI.object($0.utf8) }).first(where: { $0["type"] as? String == "control_response" }) else { return nil }
            let body = (answer["response"] as? [String: Any])?["response"] as? [String: Any] ?? [:]
            let account = body["account"] as? [String: Any], isDirect = ["firstParty", nil].contains(account?["apiProvider"] as? String)
            if let account, isDirect, !["email", "organization", "subscriptionType", "tokenSource", "apiKeySource"].contains(where: { account[$0] is String }) {
                return .failure(ModelFailure(provider, .signedOut))
            }
            return result((body["models"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["value"] as? String, id != "default" else { return nil }  // one of the others, chosen for coding
                let name = $0["displayName"] as? String ?? id, pinned = $0["resolvedModel"] as? String, isAlias = pinned != nil && pinned != id
                return ModelChoice(id: id, title: isAlias ? "\(name) (newest)" : name, efforts: $0["supportedEffortLevels"] as? [String] ?? [], pinned: isAlias ? pinned : nil)
            })
        case .codex:
            let answers = lines.compactMap { CLI.object($0.utf8) }.filter { $0["method"] == nil }
            func answer(_ id: Int) -> [String: Any]? { answers.first { $0["id"] as? Int == id } }
            guard let account = answer(2), let models = answer(3) else { return nil }
            if CodexModel.isSignedOut(account["result"]) { return .failure(ModelFailure(provider, .signedOut)) }
            return result(((models["result"] as? [String: Any])?["data"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String, $0["hidden"] as? Bool != true, ($0["inputModalities"] as? [String])?.contains("image") != false else { return nil }
                let efforts = ($0["supportedReasoningEfforts"] as? [[String: Any]] ?? []).compactMap { $0["reasoningEffort"] as? String }
                return ModelChoice(id: id, title: $0["displayName"] as? String ?? id, efforts: efforts.filter { !CodexModel.agentEfforts.contains($0) })
            })
        case .antigravity:
            guard let answer = lines.lazy.compactMap({ CLI.object($0.utf8) }).first(where: { $0["id"] as? Int == 2 && $0["method"] == nil }) else { return nil }
            if let error = answer["error"] as? [String: Any] { return .failure(ModelFailure(provider, RPCModel.kind(of: error))) }
            // "gemini-4-neon-low", "Gemini Neon (Low)": one entry per effort.
            var list: [ModelChoice] = []
            for model in ((answer["result"] as? [String: Any])?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? [] {
                guard var id = model["modelId"] as? String, !id.contains("orchestrator") else { continue }  // those delegate to other agents
                var (title, efforts) = (model["name"] as? String ?? id, [String]())
                if let dash = id.lastIndex(of: "-"), AntigravityModel.efforts.contains(String(id[id.index(after: dash)...])) {
                    efforts = [String(id[id.index(after: dash)...])]
                    id = String(id[..<dash])
                    title = title.replacingOccurrences(of: #"\s*\([^()]*\)$"#, with: "", options: .regularExpression)
                }
                if let i = list.firstIndex(where: { $0.id == id }) { list[i].efforts += efforts } else { list.append(ModelChoice(id: id, title: title, efforts: efforts)) }
            }
            return result(list.map { model in
                var model = model
                model.efforts = AntigravityModel.efforts.filter(model.efforts.contains)
                return model
            })
        }
    }
}

// ─── One process, many turns ────────────────────────────────────────────

/// What all backends share: one process per conversation, a line of JSON per message, one turn after the other.
@MainActor
class CLIModel: CommandModel {
    final class Turn {
        let text: String, pictures: [Data], isWarmUp: Bool, answer: AsyncThrowingStream<String, Error>.Continuation
        let start = Date()
        var line = "", stats = ModelStats()
        init(_ text: String, _ pictures: [Data], _ isWarmUp: Bool, _ answer: AsyncThrowingStream<String, Error>.Continuation) {
            (self.text, self.pictures, self.isWarmUp, self.answer) = (text, pictures, isWarmUp, answer)
        }
    }

    // — What each backend says itself —

    var provider: ModelProvider { fatalError("abstract") }
    var arguments: [String] { [] }
    /// For a program that saves its conversations: the folder where it does that, a new one for each process.
    func makeFiles() throws -> PrivateFolder? { nil }
    /// The process runs. Calls `open` when the conversation can begin.
    func begin() { open() }
    func deliver(_ turn: Turn) {}
    func handle(_ event: [String: Any]) {}

    // — The conversation —

    private(set) var contextTokens = 0, stats: ModelStats?
    let name: String, effort: String, system: String  // `effort`: "" = the model has no such setting
    private let executable: String?, timeout: TimeInterval
    private var process: Process?, input: FileHandle?
    private(set) var files: PrivateFolder?
    private var finding: Task<Void, Never>?  // looks for the program
    private var isOpen = false
    private var buffer = Data()
    private(set) var turns: [Turn] = []  // the first one is being answered
    private var lastText = Date()        // or when the turn being answered was sent
    private let writer = DispatchQueue(label: "speechi.command.model")

    required init(name: String, effort: String = "low", system: String = CommandPrompt.system, executable: String? = nil, timeout: TimeInterval = 15) {
        (self.name, self.effort, self.system, self.executable, self.timeout) = (name, effort, system, executable, timeout)
    }

    static func of(_ provider: ModelProvider, name: String, effort: String, system: String = CommandPrompt.system) -> CLIModel {
        let types: [ModelProvider: CLIModel.Type] = [.claude: ClaudeModel.self, .codex: CodexModel.self, .antigravity: AntigravityModel.self]
        return types[provider]!.init(name: name, effort: effort, system: system)
    }

    var tag: String {
        let short = name.hasPrefix("claude-") ? name.split(separator: "-").dropFirst().first { $0.allSatisfy(\.isLetter) } : nil
        return (short.map(String.init) ?? name) + (effort.isEmpty ? "" : "/\(effort)")  // "claude-opus-5-5" is "opus"
    }

    func start() async throws {
        stop()
        let hello = CommandPrompt.turn(Screen(app: "", pid: 0, window: "", lines: [], focused: nil, picture: nil), results: [], request: "Merhaba, nasılsın?")
        for try await _ in ask(hello, [], isWarmUp: true) {}
    }

    /// Starts the program without a turn, so that the first one finds it ready. What fails here is told by that turn, which starts the program again.
    func prepare() { if process == nil, finding == nil { launch() } }

    func stop() { end(CancellationError()) }

    func turn(_ text: String, pictures: [Data]) -> AsyncThrowingStream<String, Error> { ask(text, pictures, isWarmUp: false) }

    private func ask(_ text: String, _ pictures: [Data], isWarmUp: Bool) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { answer in
            let turn = Turn(text, pictures, isWarmUp, answer)
            turns.append(turn)
            stats = nil
            if turns.count == 1 { write(turn) }
            prepare()
            watch(turn)
            answer.onTermination = { [weak self] _ in
                // Given up before it was sent. A turn being answered stays first until its answer is over.
                Task { @MainActor in if let i = self?.turns.firstIndex(where: { $0 === turn }), i > 0 { self?.turns.remove(at: i) } }
            }
        }
    }

    /// A long answer may take as long as it needs while its text keeps coming.
    private func watch(_ turn: Turn) {
        guard turns.contains(where: { $0 === turn }) else { return }
        let left = (["", "none", "minimal", "low"].contains(effort) ? timeout : 4 * timeout) - Date().timeIntervalSince(lastText)
        guard left > 0 else { return fail(.timeout) }
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in MainActor.assumeIsolated { self?.watch(turn) } }
    }

    private func write(_ turn: Turn) {
        lastText = Date()
        if isOpen { deliver(turn) }
    }

    func send(_ message: [String: Any]) {
        guard let input else { return }
        writer.async { try? input.write(contentsOf: CLI.line(message)) }  // a picture is larger than the pipe; a dead process is noticed by the reader
    }

    /// The conversation can begin.
    func open() {
        isOpen = true
        if let turn = turns.first { write(turn) }
    }

    private func launch() {
        // At once where the program is known to run without the user's PATH.
        if let path = executable ?? CLI.usual(provider), executable != nil || CLI.loginPath != nil || !CLI.isScript(path) { return run(path) }
        finding = Task {
            let path = await CLI.find(provider)
            guard !Task.isCancelled else { return }
            finding = nil
            run(path ?? "")
        }
    }

    private func run(_ path: String) {
        guard FileManager.default.isExecutableFile(atPath: path) else { return fail(.missing) }
        let process = Process(), sin = Pipe(), sout = Pipe()
        do { files = try makeFiles() } catch { return fail(.died) }
        files?.belongs(to: process)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = CLI.environment(for: path, provider)
        process.currentDirectoryURL = CLI.folder
        process.standardInput = sin
        process.standardOutput = sout
        process.standardError = FileHandle.nullDevice
        _ = fcntl(sin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        sout.fileHandleForReading.readabilityHandler = { [weak self, weak process] file in
            let data = file.availableData
            if data.isEmpty { file.readabilityHandler = nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let process, self.process === process else { return }
                    if data.isEmpty { self.fail(.died) } else { self.read(data) }
                }
            }
        }
        do { try process.run() } catch {
            files?.delete()
            return fail(.died)
        }
        (self.process, input, buffer) = (process, sin.fileHandleForWriting, Data())
        begin()
    }

    func fail(_ kind: ModelFailure.Kind) { end(ModelFailure(provider, kind)) }

    /// Ends the process and every open turn.
    private func end(_ error: Error) {
        let open = turns
        turns = []
        (contextTokens, isOpen) = (0, false)
        finding?.cancel()
        finding = nil
        if let process {
            self.process = nil
            input = nil
            let isRefusal = (error as? ModelFailure)?.kind == .tool
            if isRefusal { writer.async { process.terminate() } }  // after the refusal, which is still being written
            DispatchQueue.global().asyncAfter(deadline: .now() + (isRefusal ? 0.5 : 0)) { CLI.stop(process) }
        }
        for turn in open { turn.answer.finish(throwing: error) }
    }

    private func read(_ data: Data) {
        buffer.append(data)
        while process != nil, let newline = buffer.firstIndex(of: 0x0A) {
            let event = CLI.object(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            if let event { handle(event) }
        }
    }

    // — The answer —

    func add(_ text: String) {
        guard let turn = turns.first else { return }
        lastText = Date()
        turn.line += text
        while let newline = turn.line.firstIndex(of: "\n") {
            yield(String(turn.line[..<newline]), of: turn)
            turn.line = String(turn.line[turn.line.index(after: newline)...])
        }
    }

    /// The last line ends without a line break.
    func flush() {
        guard let turn = turns.first, !turn.line.isEmpty else { return }
        yield(turn.line, of: turn)
        turn.line = ""
    }

    private func yield(_ line: String, of turn: Turn) {
        if turn.stats.firstLine == 0 { turn.stats.firstLine = Date().timeIntervalSince(turn.start) }
        turn.answer.yield(line)
    }

    /// The answer is over; `context` = the input tokens of the conversation.
    func finish(context: Int, output: Int, thinking: Int) {
        guard let turn = turns.first else { return }
        (turn.stats.input, turn.stats.output, turn.stats.thinking) = (context, output, thinking)
        if thinking > 0 { turn.stats.thought = true }
        turn.stats.total = Date().timeIntervalSince(turn.start)
        flush()
        if turn.stats.firstLine == 0 { turn.stats.firstLine = turn.stats.total }
        if !turn.isWarmUp { contextTokens = max(1, context) }  // 0 would mean that the model has seen nothing
        turns.removeFirst()
        if turns.isEmpty { stats = turn.stats }
        turn.answer.finish()
        if let next = turns.first { write(next) }
    }

    static func number(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }
}

// ─── Claude ─────────────────────────────────────────────────────────────

/// `claude -p`: stream-json in and out, no tools, no settings, nothing saved.
final class ClaudeModel: CLIModel {
    override var provider: ModelProvider { .claude }

    override var arguments: [String] {
        ["-p", "--model", name] + (effort.isEmpty ? [] : ["--effort", effort]) + ["--input-format", "stream-json", "--output-format", "stream-json",
         "--include-partial-messages", "--verbose", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
         "--disable-slash-commands", "--no-session-persistence", "--system-prompt", system]
    }

    override func deliver(_ turn: Turn) {
        let content: [[String: Any]] = turn.pictures.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        } + [["type": "text", "text": turn.text]]
        send(["type": "user", "message": ["role": "user", "content": content] as [String: Any]])
    }

    override func handle(_ event: [String: Any]) {
        if let inner = event["event"] as? [String: Any] {
            if (inner["content_block"] as? [String: Any])?["type"] as? String == "thinking" { turns.first?.stats.thought = true }
            if inner["type"] as? String == "content_block_stop" { return flush() }  // the end of the answer comes later
            if let delta = inner["delta"] as? [String: Any], delta["type"] as? String == "text_delta", let text = delta["text"] as? String { add(text) }
        } else if event["type"] as? String == "result", !turns.isEmpty {
            if event["is_error"] as? Bool == true {
                let why = (event["result"] as? String ?? "").lowercased()
                let isSignedOut = ["login", "log in", "logged", "401", "oauth", "authenticat", "api key"].contains { why.contains($0) }
                return fail(isSignedOut ? .signedOut : why.contains("limit") ? .limit : .died)
            }
            let usage = event["usage"] as? [String: Any] ?? [:]
            finish(context: ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].map { Self.number(usage[$0]) }.reduce(0, +),
                   output: Self.number(usage["output_tokens"]), thinking: Self.number((usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"]))
        }
    }
}

// ─── JSON-RPC ───────────────────────────────────────────────────────────

/// Codex and Antigravity: requests, answers and notifications in both directions. What the program asks of us is always refused.
class RPCModel: CLIModel {
    private var waiting: [Int: ([String: Any]) -> Void] = [:], calls = 0

    /// Of the conversation; set before `open`.
    var session = ""
    func notified(_ method: String, _ params: [String: Any]) {}
    /// The answer to a request of the program; nil = an error.
    func refusal(_ method: String, _ params: [String: Any]) -> [String: Any]? { nil }
    /// Begins with a clean process.
    func greet() {}

    override func begin() {
        waiting = [:]
        greet()
    }

    func call(_ method: String, _ params: [String: Any], then: @escaping ([String: Any]) -> Void) {
        calls += 1
        waiting[calls] = then
        send(["jsonrpc": "2.0", "id": calls, "method": method, "params": params])
    }

    override func handle(_ event: [String: Any]) {
        let params = event["params"] as? [String: Any] ?? [:]
        guard let method = event["method"] as? String else {
            guard let id = event["id"] as? Int, let then = waiting.removeValue(forKey: id) else { return }
            if let error = event["error"] as? [String: Any] { return fail(error) }
            return then(event["result"] as? [String: Any] ?? [:])
        }
        guard let id = event["id"] else { return notified(method, params) }
        let refusal = refusal(method, params)
        send(["jsonrpc": "2.0", "id": id].merging(refusal.map { ["result": $0] } ?? ["error": ["code": -32000, "message": "declined"] as [String: Any]]) { $1 })
        if !method.hasPrefix("account/"), !method.hasPrefix("attestation/") { fail(.tool) }  // those two are about the sign-in
    }

    func fail(_ error: [String: Any]) { fail(Self.kind(of: error)) }

    nonisolated static func kind(of error: [String: Any]) -> ModelFailure.Kind {
        let info = [error["message"], error["codexErrorInfo"], error["data"]].compactMap { $0 }.map { "\($0)" }.joined(separator: " ").lowercased()
        if Words.matches(info, #"unauthorized|\b401\b|sign in|signed out|log ?in\b|logged|authenticat"#) { return .signedOut }
        return Words.matches(info, #"limit|\b429\b|quota|exhausted"#) ? .limit : .died
    }
}

// ─── Codex ──────────────────────────────────────────────────────────────

/// `codex app-server`: a thread that is not saved, without tools, in a read-only sandbox.
final class CodexModel: RPCModel {
    override var provider: ModelProvider { .codex }
    override var arguments: [String] { Self.program }
    /// For the whole process, whatever the user's own config says: no analytics, no export of logs, no hooks and notify programs of the user, no history.
    nonisolated static let program = ["app-server"] + ["analytics.enabled=false", "otel.exporter=\"none\"", "otel.trace_exporter=\"none\"", "otel.metrics_exporter=\"none\"",
                                                       "features.hooks=false", "notify=[]", "history.persistence=\"none\""].flatMap { ["-c", $0] }

    nonisolated static let hello: [String: Any] = ["clientInfo": ["name": "speechi", "title": "Speechi", "version": "1"], "capabilities": ["experimentalApi": true, "requestAttestation": false]]
    /// "Automatic task delegation" and "keep working on long-running tasks": those need tools.
    nonisolated static let agentEfforts = ["ultra", "persistent"]
    /// For this thread only, on top of `isolatedDynamicTools`; a name that a later Codex no longer knows is ignored there.
    private static let settings: [String: Any] = {
        let off = ["shell_tool", "unified_exec", "apps", "plugins", "remote_plugin", "hooks", "multi_agent", "goals", "multi_agent_v2", "code_mode", "code_mode_only", "code_mode_host",
                   "image_generation", "browser_use", "in_app_browser", "computer_use", "view_image", "tool_suggest", "sleep_tool", "shell_snapshot", "skill_mcp_dependency_install", "workspace_dependencies"]
        return ["notify": [String](), "agents.enabled": false, "web_search": "disabled", "project_doc_max_bytes": 0, "include_environment_context": false, "include_permissions_instructions": false,
                "include_apps_instructions": false, "skills.include_instructions": false, "history.persistence": "none"].merging(off.map { ("features.\($0)", false as Any) }) { $1 }
    }()
    /// All that an answer without tools consists of.
    private static let harmless: Set = ["userMessage", "agentMessage", "reasoning", "plan", "contextCompaction"]
    private var usage: [String: Any] = [:]

    nonisolated static func isSignedOut(_ account: Any?) -> Bool {
        guard let account = account as? [String: Any] else { return false }
        return account["requiresOpenaiAuth"] as? Bool == true && !(account["account"] is [String: Any])
    }

    override func greet() {
        call("initialize", Self.hello) { [weak self] _ in
            guard let self else { return }
            send(["method": "initialized"])
            call("account/read", [:]) { [weak self] in if Self.isSignedOut($0) { self?.fail(.signedOut) } }
            call("thread/start", ["model": name, "serviceTier": "default", "cwd": CLI.folder.path, "approvalPolicy": "never", "sandbox": "read-only", "ephemeral": true,
                                  "baseInstructions": system, "developerInstructions": "", "isolatedDynamicTools": true, "environments": [Any](), "config": Self.settings]) { [weak self] in
                guard let self, let thread = $0["thread"] as? [String: Any], let id = thread["id"] as? String else { self?.fail(.died); return }
                // Codex says so only when it has really left out all tools, MCP servers and instructions of the user.
                guard $0["isolatedDynamicTools"] as? Bool == true, thread["ephemeral"] as? Bool == true else { return fail(.outdated) }
                session = id
                open()
            }
        }
    }

    override func deliver(_ turn: Turn) {
        let pictures: [[String: Any]] = turn.pictures.map { ["type": "image", "url": "data:image/jpeg;base64,\($0.base64EncodedString())"] }
        var params: [String: Any] = ["threadId": session, "model": name, "serviceTier": "default", "input": pictures + [["type": "text", "text": turn.text, "text_elements": [Any]()]]]
        if !effort.isEmpty { params["effort"] = effort }
        call("turn/start", params) { _ in }
    }

    override func notified(_ method: String, _ params: [String: Any]) {
        switch method {
        case "item/agentMessage/delta": add(params["delta"] as? String ?? "")
        case "item/started", "item/completed":
            let type = (params["item"] as? [String: Any])?["type"] as? String ?? ""
            if !Self.harmless.contains(type) { return fail(.tool) }
            if type == "agentMessage", method == "item/completed" { flush() }  // the end of the turn comes later
        case "thread/tokenUsage/updated": usage = (params["tokenUsage"] as? [String: Any])?["last"] as? [String: Any] ?? [:]
        case "error": if params["willRetry"] as? Bool != true { fail(params["error"] as? [String: Any] ?? [:]) }
        case "turn/completed":
            let turn = params["turn"] as? [String: Any] ?? [:]
            guard turn["status"] as? String == "completed" else { return fail(turn["error"] as? [String: Any] ?? [:]) }
            finish(context: Self.number(usage["inputTokens"]), output: Self.number(usage["outputTokens"]), thinking: Self.number(usage["reasoningOutputTokens"]))
        default: break
        }
    }
}

// ─── Antigravity ────────────────────────────────────────────────────────

/// `agy acp` (Agent Client Protocol), as an agent of our own without tools and without the built-in prompt. It saves every conversation, so that goes to `files`.
final class AntigravityModel: RPCModel {
    override var provider: ModelProvider { .antigravity }
    nonisolated static let efforts = ["none", "low", "medium", "high", "xhigh", "max"]
    nonisolated static let hello: [String: Any] = ["protocolVersion": 1, "clientCapabilities": [:] as [String: Any], "clientInfo": ["name": "speechi", "version": "1"]]

    /// The user's own settings, rules, hooks, skills and MCP servers are in the folder that `files` replaces.
    nonisolated static func program(_ files: PrivateFolder) -> [String] {
        ["acp", "--include-default-customizations=false", "--gemini-dir", files.path, "--disable-telemetry", "--log-file", "/dev/null"]
    }
    override var arguments: [String] { files.map { Self.program($0) + ["--agent", "speechi"] } ?? [] }

    /// A deny rule needs no answer from us. As a file, because `acp` ignores `--settings` (1.6.4).
    private static let settings: Data = {
        let deny = ["command", "unsandboxed", "read_file", "write_file", "read_url", "execute_url", "mcp"].map { "\($0)(*)" }
        return CLI.line(["toolPermission": "strict", "permissions": ["allow": [], "ask": [], "deny": deny]])
    }()
    /// Web search, schedules and helper agents are not covered by the rules above: only an agent without tools is.
    private static let agent = """
        ---
        name: speechi
        description: Answers with plain text
        tools: []
        excludeDefaultComponents: true
        mainAgent: true
        subagent: false
        inheritMcp: false
        commandExecutionPolicy: "off"
        ---
        You have no tools. Answer with plain text only.
        """
    /// `agy` takes its own agent with all tools, and says nothing, when it cannot use ours. These commands are then on offer.
    private static let agentCommands: Set = ["goal", "schedule", "browser", "teamwork", "boost"]
    private var isAgentOurs = false, isModelSet = false

    /// All that an answer without tools consists of.
    private static let harmless: Set = ["agent_message_chunk", "agent_thought_chunk", "user_message_chunk", "available_commands_update", "current_mode_update",
                                        "config_option_update", "session_info_update", "usage_update"]
    private var used = 0

    override func begin() {
        (isAgentOurs, isModelSet) = (false, false)
        super.begin()
    }

    override func makeFiles() throws -> PrivateFolder? {
        guard let files = PrivateFolder() else { throw CocoaError(.fileWriteUnknown) }
        do {
            for folder in ["config/agents", "antigravity-cli"] { try FileManager.default.createDirectory(atPath: "\(files.path)/\(folder)", withIntermediateDirectories: true) }
            try Self.settings.write(to: URL(fileURLWithPath: "\(files.path)/antigravity-cli/settings.json"))
            try Self.agent.write(toFile: "\(files.path)/config/agents/speechi.md", atomically: true, encoding: .utf8)
        } catch {
            files.delete()
            throw error
        }
        return files
    }

    private func openWhenReady() { if isAgentOurs, isModelSet { open() } }

    override func greet() {
        call("initialize", Self.hello) { [weak self] _ in
            guard let self else { return }
            call("session/new", ["cwd": CLI.folder.path, "mcpServers": [Any](), "_meta": ["antigravity": ["systemPrompt": ["append": system]]]]) { [weak self] in
                guard let self, let id = $0["sessionId"] as? String else { self?.fail(.died); return }
                session = id
                call("session/set_model", ["sessionId": id, "modelId": effort.isEmpty ? name : "\(name)-\(effort)"]) { [weak self] _ in
                    self?.isModelSet = true
                    self?.openWhenReady()
                }
            }
        }
    }

    override func deliver(_ turn: Turn) {
        let pictures: [[String: Any]] = turn.pictures.map { ["type": "image", "mimeType": "image/jpeg", "data": $0.base64EncodedString()] }
        call("session/prompt", ["sessionId": session, "prompt": pictures + [["type": "text", "text": turn.text]]]) { [weak self] in
            guard let self else { return }
            let usage = $0["usage"] as? [String: Any] ?? [:]
            finish(context: used > 0 ? used : Self.number(usage["inputTokens"]), output: Self.number(usage["outputTokens"]), thinking: Self.number(usage["thoughtTokens"]))
        }
    }

    override func refusal(_ method: String, _ params: [String: Any]) -> [String: Any]? {
        guard method == "session/request_permission" else { return nil }
        let reject = (params["options"] as? [[String: Any]])?.first { $0["kind"] as? String == "reject_once" }?["optionId"]
        return ["outcome": reject.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]]
    }

    override func notified(_ method: String, _ params: [String: Any]) {
        guard method == "session/update", let update = params["update"] as? [String: Any], let kind = update["sessionUpdate"] as? String else { return }
        guard Self.harmless.contains(kind) else { return fail(.tool) }
        switch kind {
        case "agent_message_chunk": add((update["content"] as? [String: Any])?["text"] as? String ?? "")
        case "agent_thought_chunk": turns.first?.stats.thought = true
        case "usage_update": used = Self.number(update["used"])
        case "available_commands_update":
            let names = (update["availableCommands"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            guard Self.agentCommands.isDisjoint(with: names) else { return fail(.outdated) }
            if !isAgentOurs, !names.isEmpty {
                isAgentOurs = true
                openWhenReady()
            }
        default: break
        }
    }
}
