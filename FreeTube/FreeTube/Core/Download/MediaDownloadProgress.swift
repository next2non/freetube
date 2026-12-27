import Foundation

/// The async download API owns the temporary URL. The delegate only reports byte counts;
/// no URLs or credentials leave the transfer.
@available(iOS 17.0, *)
nonisolated final class MediaDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64, Int64) -> Void

    private let sizeHint: Int64?

    init(sizeHint: Int64? = nil, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.sizeHint = sizeHint
        self.progress = progress
        super.init()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (sizeHint ?? -1))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // URLSession.download(for:delegate:) returns the file location to its awaiting caller.
    }
}

/// Shared native transfer path for the Links tab and video downloads. Parallel ranges are
/// optional, bounded, and used only when the server explicitly advertises a stable resource.
@available(iOS 17.0, *)
nonisolated enum MediaFileTransfer {
    enum Failure: LocalizedError {
        case http(Int), invalidResponse, incomplete
        var errorDescription: String? {
            switch self {
            case .http(let code): return "Media server returned HTTP \(code)."
            case .invalidResponse: return "The server did not return a media file."
            case .incomplete: return "The media transfer was incomplete."
            }
        }
    }

    static func fetch(url: URL, userAgent: String?, destination: URL, sizeHint: Int64? = nil,
                      parallelism: Int = 1, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        let count = max(1, min(4, parallelism))
        let minimum: Int64 = 16 * 1024 * 1024
        if count > 1, sizeHint.map({ $0 >= minimum }) ?? true {
            var head = request
            head.httpMethod = "HEAD"
            head.timeoutInterval = 5
            if let (_, response) = try? await URLSession.shared.data(for: head),
               let http = response as? HTTPURLResponse, http.statusCode == 200,
               http.expectedContentLength >= minimum,
               http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes",
               let validator = http.value(forHTTPHeaderField: "ETag"), !validator.hasPrefix("W/") {
                do {
                    try await ranges(request: request, length: http.expectedContentLength, validator: validator,
                                     count: count, destination: destination, progress: progress)
                    return
                } catch is CancellationError { throw CancellationError() }
                catch let error as Failure {
                    if case .http(let code) = error, code == 403 || code == 429 { throw error }
                    try Task.checkCancellation()
                } catch { try Task.checkCancellation() }
            }
        }
        try Task.checkCancellation()
        let delegate = MediaDownloadProgress(sizeHint: sizeHint, progress: progress)
        let (temporary, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        let http = try validate(response)
        let bytes = try size(of: temporary)
        guard bytes > 0, http.expectedContentLength <= 0 || bytes == http.expectedContentLength else {
            throw Failure.incomplete
        }
        if http.statusCode == 206 {
            guard http.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(bytes - 1)/\(bytes)" else {
                throw Failure.incomplete
            }
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        progress(bytes, bytes)
    }

    private static func ranges(request: URLRequest, length: Int64, validator: String, count: Int,
                               destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FreeTubeRanges-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reporter = RangeProgressReporter(length: length, progress: progress)
        let completed = try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            for index in 0..<count {
                let start = length / Int64(count) * Int64(index)
                let end = index == count - 1 ? length - 1 : length / Int64(count) * Int64(index + 1) - 1
                var partial = request
                partial.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                partial.setValue(validator, forHTTPHeaderField: "If-Range")
                let piece = folder.appendingPathComponent(String(index))
                group.addTask {
                    let delegate = MediaDownloadProgress { written, _ in
                        reporter.report(index: index, bytes: min(written, end - start + 1))
                    }
                    let (temporary, response) = try await URLSession.shared.download(for: partial, delegate: delegate)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    let http = try validate(response)
                    guard http.statusCode == 206,
                          http.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(length)",
                          try size(of: temporary) == end - start + 1 else { throw Failure.incomplete }
                    if let etag = http.value(forHTTPHeaderField: "ETag"), etag != validator { throw Failure.incomplete }
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: temporary, to: piece)
                    return (index, end - start + 1)
                }
            }
            var written: Int64 = 0
            for try await (index, bytes) in group {
                written += bytes
                reporter.report(index: index, bytes: bytes)
            }
            return written
        }
        guard completed == length else { throw Failure.incomplete }
        let assembled = folder.appendingPathComponent("assembled")
        guard FileManager.default.createFile(atPath: assembled.path, contents: nil) else { throw Failure.incomplete }
        let handle = try FileHandle(forWritingTo: assembled)
        do {
            for index in 0..<count {
                let input = try FileHandle(forReadingFrom: folder.appendingPathComponent(String(index)))
                defer { try? input.close() }
                while let data = try input.read(upToCount: 512 * 1024), !data.isEmpty {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: data)
                }
            }
            try handle.close()
        } catch { try? handle.close(); throw error }
        guard try size(of: assembled) == length else { throw Failure.incomplete }
        try FileManager.default.moveItem(at: assembled, to: destination)
        progress(length, length)
    }

    private static func size(of url: URL) throws -> Int64 {
        Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }

    private static func validate(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        guard http.statusCode == 200 || http.statusCode == 206 else { throw Failure.http(http.statusCode) }
        let mime = http.mimeType?.lowercased() ?? ""
        guard !mime.hasPrefix("text/"), !mime.contains("json"), !mime.contains("mpegurl") else {
            throw Failure.invalidResponse
        }
        return http
    }
}

/// Aggregate live per-range callbacks rather than waiting for entire chunks.
private nonisolated final class RangeProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesByRange: [Int: Int64] = [:]
    private let length: Int64
    private let progress: @Sendable (Int64, Int64) -> Void

    init(length: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.length = length
        self.progress = progress
    }

    func report(index: Int, bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
        bytesByRange[index] = max(bytesByRange[index] ?? 0, bytes)
        progress(bytesByRange.values.reduce(0, +), length)
    }
}
