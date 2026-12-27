import Foundation

enum PlaybackSource: Sendable, Hashable {
    /// A stream AVPlayer opens over the network. Nothing is saved. Some addresses only answer to the
    /// user agent they were made for.
    case stream(URL, userAgent: String?, from: StreamProvider)
    /// A video the user downloaded earlier.
    case localFile(URL)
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

@MainActor
protocol PlaybackResolving {
    /// - Parameter after: skip this provider and the ones before it. Used when its stream wouldn't play.
    func resolve(videoID: String, quality: VideoQuality, after: StreamProvider?) async throws -> PlaybackSource
    /// Looks up a stream ahead of time so it opens at once later. Downloads no video.
    func prepare(videoID: String, quality: VideoQuality) async
}
