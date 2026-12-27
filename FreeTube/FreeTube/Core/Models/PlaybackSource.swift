import Foundation

enum PlaybackSource: Sendable, Hashable {
    /// A stream AVPlayer opens over the network. Nothing is saved.
    case stream(URL, from: StreamProvider)
    /// A video the user downloaded earlier.
    case localFile(URL)

    var url: URL {
        switch self {
        case .stream(let url, _): return url
        case .localFile(let url): return url
        }
    }
}

/// Ways to find a stream, in the order they are tried.
enum StreamProvider: Int, CaseIterable, Sendable {
    /// One direct request to YouTube. Fastest.
    case vision
    /// yt-dlp. Slower, but the one that keeps up with YouTube's changes.
    case ytDlp
    /// YouTubeKit's iOS and TV clients.
    case youTubeKit
}

protocol PlaybackResolving {
    /// - Parameter after: skip this provider and the ones before it. Used when its stream wouldn't play.
    func resolve(videoID: String, quality: VideoQuality, after: StreamProvider?) async throws -> PlaybackSource
    /// Looks up a stream ahead of time so it opens at once later. Downloads no video.
    func prepare(videoID: String, quality: VideoQuality) async
}
