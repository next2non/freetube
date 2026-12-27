import CFreeTubePython
import Foundation

/// Runs yt-dlp inside the app.
///
/// CPython 3.12+ keeps its state per thread, so one long-lived thread owns the interpreter and runs
/// commands one at a time. Nothing but JSON text crosses the language boundary: no Python object is
/// ever held, released or touched by Swift.
public final class YtDlpEngine: @unchecked Sendable {
    public static let shared = YtDlpEngine()

    public struct Configuration: Sendable {
        /// Folder that contains `lib/python3.13`.
        public var pythonHome: String?
        /// Folders with `freetube_engine.py`, yt-dlp and certifi.
        public var modulePaths: [String]
        /// Writable folder for compiled Python files, so later launches start faster.
        public var bytecodeCache: String?
        /// Runs JavaScript for yt-dlp's signature solver.
        public var evaluateJavaScript: @Sendable (String) throws -> String

        public init(pythonHome: String?, modulePaths: [String], bytecodeCache: String?,
                    evaluateJavaScript: @escaping @Sendable (String) throws -> String) {
            self.pythonHome = pythonHome
            self.modulePaths = modulePaths
            self.bytecodeCache = bytecodeCache
            self.evaluateJavaScript = evaluateJavaScript
        }
    }

    /// Commands the user is waiting for run before queued background ones.
    public enum Priority: Sendable { case high, low }

    /// A log line or download progress. Only the fields for its `type` are set.
    public struct Event: Decodable, Sendable {
        public var type: String
        public var level: String?
        public var message: String?
        public var status: String?
        public var downloaded: Int?
        public var total: Int?
        public var speed: Int?
        public var eta: Int?
        public var phase: String?
    }

    public struct EngineError: LocalizedError, Decodable, Sendable {
        public var type: String
        public var message: String
        public var errorDescription: String? { message }
    }

    private struct Job {
        let id: Int64
        let run: () -> Void
    }

    private struct Envelope<Value: Decodable>: Decodable {
        var ok: Value?
        var error: EngineError?
    }

    private let condition = NSCondition()
    // All guarded by `condition`.
    private var makeConfiguration: (@Sendable () -> Configuration)?
    private var high: [Job] = []
    private var low: [Job] = []
    private var lastID: Int64 = 0
    private var handlers: [Int64: @Sendable (Event) -> Void] = [:]
    private var cancelled: Set<Int64> = []
    private var thread: Thread?
    // Only used on the engine thread, then read-only.
    private var javaScript: (@Sendable (String) throws -> String)?
    private var startFailure: String?

    private init() {}

    /// Say how to start the engine. Costs nothing: Python starts with the first command.
    public func configure(_ make: @escaping @Sendable () -> Configuration) {
        locked { makeConfiguration = make }
    }

    /// Runs a `freetube_engine` command. `arguments` must be a JSON object.
    /// Cancelling the task stops a download at its next progress step.
    public func call<Result: Decodable & Sendable>(
        _ command: String,
        _ arguments: [String: Any],
        priority: Priority = .low,
        returning: Result.Type = Result.self,
        onEvent: (@Sendable (Event) -> Void)? = nil
    ) async throws -> Result {
        let id: Int64 = locked {
            lastID += 1
            handlers[lastID] = onEvent
            return lastID
        }
        defer { locked { handlers[id] = nil; cancelled.remove(id) } }

        var payload = arguments
        payload["job"] = id
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)

        let reply: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(Job(id: id) { [self] in
                    if isCancelled(id) {
                        continuation.resume(throwing: CancellationError())
                    } else if let startFailure {
                        continuation.resume(throwing: EngineError(type: "StartError", message: startFailure))
                    } else {
                        continuation.resume(returning: Self.take(ft_python_call(command, json)) ?? "{}")
                    }
                }, priority: priority)
            }
        } onCancel: {
            locked { _ = cancelled.insert(id) }
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let envelope = try decoder.decode(Envelope<Result>.self, from: Data(reply.utf8))
        if let value = envelope.ok { return value }
        if envelope.error?.type == "DownloadCancelled" { throw CancellationError() }
        throw envelope.error ?? EngineError(type: "EngineError", message: "Empty reply")
    }

    // MARK: - Engine thread

    private func enqueue(_ job: Job, priority: Priority) {
        locked {
            if priority == .high { high.append(job) } else { low.append(job) }
            if thread == nil {
                let new = Thread { [self] in threadMain() }
                new.name = "FreeTube engine"
                new.qualityOfService = .userInitiated
                new.stackSize = 16 << 20  // the JavaScript parser and yt-dlp recurse deeply
                thread = new
                new.start()
            }
            condition.signal()
        }
    }

    private func threadMain() {
        Self.pooled { start() }
        while true {
            condition.lock()
            while high.isEmpty && low.isEmpty { condition.wait() }
            let job = high.isEmpty ? low.removeFirst() : high.removeFirst()
            condition.unlock()
            Self.pooled { job.run() }
        }
    }

    private func start() {
        guard let configuration = locked({ makeConfiguration })?() else {
            startFailure = "The engine is not configured"
            return
        }
        javaScript = configuration.evaluateJavaScript
        let paths = configuration.modulePaths.map { strdup($0) }
        defer { paths.forEach { free($0) } }
        startFailure = paths.map { UnsafePointer($0) }.withUnsafeBufferPointer { buffer in
            Self.take(ft_python_start(
                configuration.pythonHome, buffer.baseAddress, Int32(buffer.count), configuration.bytecodeCache,
                { code, failed in YtDlpEngine.shared.runJavaScript(code, failed) },
                { job, json in YtDlpEngine.shared.receive(job, json) }
            ))
        }
    }

    private func runJavaScript(_ code: UnsafePointer<CChar>?, _ failed: UnsafeMutablePointer<Bool>?) -> UnsafeMutablePointer<CChar>? {
        guard let code, let javaScript else { return nil }
        do {
            return strdup(try javaScript(String(cString: code)))
        } catch {
            failed?.pointee = true
            return strdup(String(describing: error))
        }
    }

    /// May arrive on one of yt-dlp's download threads. Returns true to cancel the job.
    private func receive(_ job: Int64, _ json: UnsafePointer<CChar>?) -> Bool {
        let (handler, stop) = locked { (handlers[job], cancelled.contains(job)) }
        if let handler, let json,
           let event = try? JSONDecoder().decode(Event.self, from: Data(String(cString: json).utf8)) {
            handler(event)
        }
        return stop
    }

    // MARK: - Helpers

    private func isCancelled(_ id: Int64) -> Bool { locked { cancelled.contains(id) } }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    private static func take(_ text: UnsafeMutablePointer<CChar>?) -> String? {
        guard let text else { return nil }
        defer { free(text) }
        return String(cString: text)
    }

    private static func pooled(_ body: () -> Void) {
        #if canImport(ObjectiveC)
        autoreleasepool(invoking: body)
        #else
        body()
        #endif
    }
}
