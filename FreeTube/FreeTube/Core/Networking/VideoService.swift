import Foundation
import OSLog
import YouTubeKit

struct VideoInfoWithFormats: Sendable {
    let info: VideoInfo
    let formats: [VideoFormat]
}

protocol VideoServicing: Sendable {
    func fetchInfo(id: String) async throws -> VideoInfo
    func fetchInfoWithFormats(id: String) async throws -> VideoInfoWithFormats
    func fetchMoreInfo(id: String) async throws -> VideoInfo
    /// Alternate fetch using the `TVHTML5_SIMPLY_EMBEDDED_PLAYER` client — same response shape
    /// as `fetchInfo`, but the returned per-format URLs aren't PoT-protected. Used by the resolver
    /// as a fallback when the iOS client gives us only PoT-locked adaptive streams.
    func fetchInfoViaTVHTML5(id: String) async throws -> VideoInfo
}

/// Wraps `VideoInfosResponse`, `VideoInfosWithDownloadFormatsResponse`, `MoreVideoInfosResponse`.
final class VideoService: VideoServicing {
    private let client: YouTubeKitClient
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "VideoService")

    nonisolated init(client: YouTubeKitClient = .shared) {
        self.client = client
    }

    func fetchInfo(id: String) async throws -> VideoInfo {
        log.info("fetchInfo[IOS] start id=\(id, privacy: .public)")
        // `VideoInfosResponse` requires a `visitorData` token. Bootstrap may not have completed yet
        // if the user taps a video immediately on launch; ensureVisitorData no-ops when one's already set.
        await client.ensureVisitorData()
        do {
            let response = try await DirectVideoInfosResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.query: id]
            )
            let info = Self.videoInfo(from: response.info, id: id, recommended: [], userAgent: Self.userAgent(client.model.getHeaders(forType: .videoInfos)))
            log.info("fetchInfo[IOS] ok id=\(id, privacy: .public) hls=\(info.streamingURL != nil, privacy: .public) formats=\(info.formats.count, privacy: .public)")
            return info
        } catch {
            log.error("fetchInfo[IOS] FAILED id=\(id, privacy: .public): \(String(describing: error), privacy: .private)")
            await Self.clearSessionIfLoginRequired(error)
            throw YouTubeServiceError.network(error)
        }
    }

    func fetchInfoViaTVHTML5(id: String) async throws -> VideoInfo {
        log.info("fetchInfo[TVHTML5] start id=\(id, privacy: .public)")
        await client.ensureVisitorData()
        do {
            let response = try await DirectVideoInfosResponse.sendThrowingRequest(
                youtubeModel: client.tvHtmlModel,
                data: [.query: id]
            )
            let info = Self.videoInfo(from: response.info, id: id, recommended: [], userAgent: Self.userAgent(client.tvHtmlModel.getHeaders(forType: .videoInfos)))
            log.info("fetchInfo[TVHTML5] ok id=\(id, privacy: .public) hls=\(info.streamingURL != nil, privacy: .public) formats=\(info.formats.count, privacy: .public)")
            return info
        } catch {
            log.error("fetchInfo[TVHTML5] FAILED id=\(id, privacy: .public): \(String(describing: error), privacy: .private)")
            throw YouTubeServiceError.network(error)
        }
    }

    func fetchInfoWithFormats(id: String) async throws -> VideoInfoWithFormats {
        Self.prepareDecodedPlayerCache()
        log.info("Fetching video info+formats \(id, privacy: .public)")
        do {
            let response = try await VideoInfosWithDownloadFormatsResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.query: id]
            )
            let agent = Self.userAgent(client.model.getHeaders(forType: .videoInfosWithDownloadFormats))
            let info = Self.videoInfo(from: response.videoInfos, id: id, recommended: [], userAgent: agent)
            let formats = Self.mapFormats(combined: response.defaultFormats, adaptive: response.downloadFormats, userAgent: agent)
            return VideoInfoWithFormats(info: info, formats: formats)
        } catch {
            log.error("VideoInfosWithDownloadFormatsResponse failed: \(String(describing: error), privacy: .private)")
            await Self.clearSessionIfLoginRequired(error)
            throw YouTubeServiceError.streamExtractionFailed
        }
    }

    func fetchMoreInfo(id: String) async throws -> VideoInfo {
        log.info("Fetching more video info \(id, privacy: .public)")
        do {
            let response = try await MoreVideoInfosResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.query: id]
            )
            let recommended = response.recommendedVideos.compactMap { $0 as? YTVideo }.map(Mappers.video(from:))
            let descriptionText = response.videoDescription?.compactMap(\.text).joined()
            let video = Video(
                id: id,
                title: response.videoTitle ?? "",
                channelID: response.channel?.channelId ?? "",
                channelName: response.channel?.name ?? "",
                channelThumbnailURL: Mappers.bestThumbnailURL(response.channel?.thumbnails ?? []),
                thumbnailURL: nil,
                duration: nil,
                viewCount: nil,
                publishedAt: nil,
                descriptionSnippet: descriptionText,
                isLive: false,
                isShort: false
            )
            return VideoInfo(
                video: video,
                descriptionText: descriptionText,
                likeCount: response.likesCount.defaultState.flatMap { Int($0) },
                isLikedByUser: response.authenticatedInfos?.likeStatus == .liked,
                isDislikedByUser: response.authenticatedInfos?.likeStatus == .disliked,
                recommended: recommended,
                streamingURL: nil,
                mediaUserAgent: nil,
                formats: []
            )
        } catch {
            throw YouTubeServiceError.network(error)
        }
    }

    /// Older builds cached only a JavaScript snippet, whereas the pinned decoder
    /// expects the complete player script. Clear that old cache once after upgrading.
    private static func prepareDecodedPlayerCache() {
        let key = "com.leshko.freetube.youtubekit-player-cache-v2"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try VideoInfosWithDownloadFormatsResponse.removePlayersCache()
            UserDefaults.standard.set(true, forKey: key)
        } catch {
            // A cache folder may be absent on a fresh install. Continue with extraction.
        }
    }

    // MARK: - Cookie hygiene

    /// Unavailable or login-required media does not establish that the account's current
    /// session is invalid. Only explicit session-expiry/credential errors invalidate it.
    private static func clearSessionIfLoginRequired(_ error: Error) async {
        let description = String(describing: error)
        let signals = ["Cookie expired", "Invalid authentication credentials"]
        guard signals.contains(where: { description.localizedCaseInsensitiveContains($0) }) else { return }
        await SessionManager.shared.handleExpiredSession()
    }

    // MARK: - Mapping helpers

    private static func userAgent(_ headers: HeadersList) -> String? {
        headers.headers.first { $0.name.caseInsensitiveCompare("User-Agent") == .orderedSame }?.content
    }

    /// YouTubeKit decodes both formats and adaptiveFormats into the same VideoDownloadFormat
    /// type. Their origin, not their Swift type, determines whether audio is included.
    private static func mapFormats(combined: [any DownloadFormat], adaptive: [any DownloadFormat], userAgent: String?) -> [VideoFormat] {
        combined.map { Mappers.format(from: $0, combined: true, userAgent: userAgent) } +
            adaptive.map { Mappers.format(from: $0, combined: false, userAgent: userAgent) }
    }

    private static func videoInfo(from response: VideoInfosResponse, id: String, recommended: [Video], userAgent: String?) -> VideoInfo {
        let video = Video(
            id: response.videoId ?? id,
            title: response.title ?? "",
            channelID: response.channel?.channelId ?? "",
            channelName: response.channel?.name ?? "",
            channelThumbnailURL: Mappers.bestThumbnailURL(response.channel?.thumbnails ?? []),
            thumbnailURL: Mappers.bestThumbnailURL(response.thumbnails),
            duration: nil,
            viewCount: response.viewCount.flatMap { Int($0) },
            publishedAt: nil,
            descriptionSnippet: response.videoDescription,
            isLive: response.isLive ?? false,
            isShort: false
        )
        let formats = mapFormats(combined: response.defaultFormats, adaptive: response.downloadFormats, userAgent: userAgent)
        return VideoInfo(
            video: video,
            descriptionText: response.videoDescription,
            likeCount: nil,
            isLikedByUser: false,
            isDislikedByUser: false,
            recommended: recommended,
            streamingURL: response.streamingURL,
            mediaUserAgent: userAgent,
            formats: formats
        )
    }
}


// The pinned YouTubeKit update changed VideoInfosResponse itself to decode HTML using
// the same endpoint as VideoInfosWithDownloadFormatsResponse. Preserve the lightweight
// JSON response for the existing fast paths; only the decoded tier uses the HTML parser.
private nonisolated struct DirectVideoInfosResponse: YouTubeResponse {
    static let headersType: HeaderTypes = .videoInfos
    static let parametersValidationList: ValidationList = [.query: .videoIdValidator, .visitorData: .existenceValidator]
    let info: VideoInfosResponse

    static func decodeJSON(json: JSON) throws -> Self {
        Self(info: try VideoInfosResponse.decodeJSON(json: json))
    }
}
