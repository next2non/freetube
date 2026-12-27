import Foundation

@main
struct MediaSourceTests {
    static func main() throws {
        // Native bytes, missing totals, extractor estimates, fragments, and HLS timestamps.
        precondition(TransferProgress.fraction(received: 20, total: 100) == 0.2)
        precondition(TransferProgress.fraction(received: 20, total: nil, estimate: 80) == 0.25)
        precondition(TransferProgress.fraction(received: 20, total: 0, fragmentIndex: 2, fragmentCount: 5) == 0.4)
        precondition(TransferProgress.fraction(received: 20, total: -1) == nil)
        precondition(TransferProgress.fraction(received: 200, total: 100) == 1)
        precondition(TransferProgress.ffmpegFraction(report: "out_time_us=20000000\nprogress=continue\n", duration: 100) == 0.2)
        precondition(TransferProgress.ffmpegFraction(report: "out_time_ms=25000000\nprogress=continue\n", duration: 100) == 0.25)
        precondition(TransferProgress.ffmpegFraction(report: "out_time_us=N/A\n", duration: 100) == nil)
        precondition(TransferProgress.ffmpegFraction(report: "out_time_us=20000000", duration: 100) == nil)
        precondition(TransferProgress.ffmpegFraction(report: "out_time_us=20000000\n", duration: 0) == nil)
        let hls = URL(string: "https://example.invalid/master.m3u8")
        let combined = URL(string: "https://example.invalid/combined.mp4")
        let separateVideo = URL(string: "https://example.invalid/video.mp4")
        let separateAudio = URL(string: "https://example.invalid/audio.m4a")
        let video = Video(id: "fixture", title: "Fixture", channelID: "", channelName: "",
                          channelThumbnailURL: nil, thumbnailURL: nil, duration: 30,
                          viewCount: nil, publishedAt: nil, descriptionSnippet: nil, isLive: false, isShort: false)
        let formats = [
            VideoFormat(id: "18", url: combined, mimeType: "video/mp4", height: 360, width: 640, bitrate: 1000,
                        audioSampleRate: nil, isVideoOnly: false, isAudioOnly: false, containsBothTracks: true, userAgent: "test"),
            VideoFormat(id: "137", url: separateVideo, mimeType: "video/mp4", height: 1080, width: 1920, bitrate: 2000,
                        audioSampleRate: nil, isVideoOnly: true, isAudioOnly: false, containsBothTracks: false, userAgent: "test"),
            VideoFormat(id: "140", url: separateAudio, mimeType: "audio/mp4", height: nil, width: nil, bitrate: 128,
                        audioSampleRate: 44100, isVideoOnly: false, isAudioOnly: true, containsBothTracks: false, userAgent: "test")
        ]
        let info = VideoInfo(video: video, descriptionText: nil, likeCount: nil, isLikedByUser: false,
                             isDislikedByUser: false, recommended: [], streamingURL: hls,
                             mediaUserAgent: "test", formats: formats)
        let source = MediaSource(info: info, formats: formats)
        precondition(source.direct(quality: .p360).map(\.url) == [combined, hls].compactMap { $0 })
        precondition(source.direct(quality: .p720).map(\.url) == [hls, combined].compactMap { $0 })
        precondition(source.direct(quality: .audioOnly).map(\.url) == [separateAudio].compactMap { $0 })
        precondition(source.video(quality: .p720).first?.url == separateVideo)
        precondition(source.audio.first?.url == separateAudio)
        precondition(source.direct(quality: .p360).allSatisfy { $0.userAgent == "test" })

        let variant = RemoteFormat(id: "hls-video", url: separateVideo, ext: "mp4", width: 640, height: 360,
                                   fps: 30, vcodec: "avc1", acodec: nil, vbr: nil, abr: nil, filesize: nil,
                                   protocolKind: .hls, rawProtocol: "m3u8_native", userAgent: "test", manifestURL: hls)
        let media = RemoteMedia(id: "fixture", webpageURL: nil, title: "Fixture", uploader: nil,
                                thumbnailURL: nil, duration: 30, isLive: false, formats: [variant],
                                subtitles: [], descriptionText: nil, extractor: nil)
        precondition(MediaSource(media: media).direct(quality: .p360).first?.url == hls)
        precondition(MediaStream(url: URL(string: "file:///tmp/fixture.mp4"), kind: .combined, userAgent: nil) == nil)
        let probe = """
        {"id":"fixture","title":"Fixture","duration":42,"http_headers":{"User-Agent":"fixture-agent"},"formats":[
          {"format_id":"18","url":"https://example.invalid/combined.mp4","ext":"mp4","vcodec":"avc1","acodec":"mp4a","height":360,"protocol":"https"},
          {"format_id":"140","url":"https://example.invalid/audio.m4a","ext":"m4a","vcodec":"none","acodec":"mp4a","protocol":"https"},
          {"format_id":"drm","url":"https://example.invalid/drm.mp4","has_drm":true,"vcodec":"avc1","acodec":"mp4a"},
          {"format_id":"invalid","url":"file:///tmp/fixture.mp4","vcodec":"avc1","acodec":"mp4a"}
        ]}
        """
        let decoded = try RemoteMediaDecoder.decode(Data(probe.utf8), originalURL: "https://example.invalid/watch")
        precondition(decoded.title == "Fixture" && decoded.formats.count == 2)
        precondition(decoded.formats.first?.height == 360)
        precondition(decoded.formats.first?.userAgent == "fixture-agent")
        precondition(MediaSource(media: decoded).direct(quality: .p360).first?.url == combined)
        for (input, expected) in [
            ("null", MediaExtractionFailure.empty),
            ("{}", MediaExtractionFailure.invalidData),
            (#"{"id":"fixture","title":"Fixture","formats":[]}"#, MediaExtractionFailure.noFormats)
        ] {
            do {
                _ = try RemoteMediaDecoder.decode(Data(input.utf8), originalURL: "https://example.invalid/watch")
                preconditionFailure("Unexpected successful empty probe")
            } catch let failure as MediaExtractionFailure {
                precondition(failure == expected)
            }
        }
        precondition(MediaExtractionFailure.classify("CERTIFICATE_VERIFY_FAILED") == .tls)
        precondition(MediaExtractionFailure.classify("ModuleNotFoundError: test") == .engine)
        precondition(MediaExtractionFailure.classify("HTTP Error 403") == .forbidden)
        precondition(MediaExtractionFailure.classify("HTTP Error 429") == .rateLimited)
        precondition(MediaExtractionFailure.classify("Sign in to confirm you're not a bot") == .verification)
        precondition(MediaExtractionFailure.classify("Sign in to view") == .authentication)
        precondition(MediaExtractionFailure.classifyFailure(exception: "HTTP Error 403", diagnostic: "WARNING: sign in") == .forbidden)
        precondition(MediaExtractionFailure.verification.shouldStopRetrying)
        precondition(!MediaExtractionFailure.network.shouldStopRetrying)

        // Fake cookies only; no actual accounts, external requests or protected media.
        func makeCookie(_ domain: String, expires: Date? = nil) -> HTTPCookie? {
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: "fixture", .value: "not-a-secret", .domain: domain,
                .path: "/", .secure: "TRUE"
            ]
            if let expires { properties[.expires] = expires }
            return HTTPCookie(properties: properties)
        }
        let domainCookie = makeCookie(".youtube.com").flatMap { ExtractorSessionCookie(cookie: $0) }
        precondition(domainCookie?.isDomainCookie == true)
        let hostCookie = makeCookie("www.youtube.com").flatMap { ExtractorSessionCookie(cookie: $0) }
        precondition(hostCookie?.isDomainCookie == false)
        for domain in [".google.com", "notyoutube.com", ".youtube.com.example.invalid"] {
            precondition(makeCookie(domain).flatMap { ExtractorSessionCookie(cookie: $0) } == nil)
        }
        precondition(makeCookie(".youtube.com", expires: Date().addingTimeInterval(-60))
            .flatMap { ExtractorSessionCookie(cookie: $0) } == nil)
        precondition(ExtractorSessionCookie.isYouTubeSource("https://www.youtube.com/watch?v=fixture"))
        precondition(ExtractorSessionCookie.isYouTubeSource("https://youtu.be/fixture"))
        for url in ["http://www.youtube.com", "https://youtube.com.example.invalid", "https://notyoutube.com",
                    "https://www.youtube.com:8443", "https://user@www.youtube.com"] {
            precondition(!ExtractorSessionCookie.isYouTubeSource(url))
        }
        // Ordinary guest cookies can be reused, but account credentials and
        // all other cookies must be excluded even when they have a valid domain.
        func guestFixture(_ name: String, domain: String = ".youtube.com") -> HTTPCookie? {
            HTTPCookie(properties: [
                .name: name, .value: "not-a-secret", .domain: domain,
                .path: "/", .secure: "TRUE"
            ])
        }
        let allowed = ["PREF", "SOCS", "CONSENT", "VISITOR_INFO1_LIVE", "VISITOR_PRIVACY_METADATA", "YSC"]
        for name in allowed {
            precondition(guestFixture(name).flatMap { ExtractorSessionCookie(cookie: $0) }?.isGuestCookie == true)
        }
        for name in ["SID", "LOGIN_INFO", "SAPISID", "__Secure-3PAPISID", "__Secure-1PSIDTS", "unknown"] {
            precondition(guestFixture(name).flatMap { ExtractorSessionCookie(cookie: $0) }?.isGuestCookie == false)
        }
        precondition(ExtractorSessionCookie.containsAccountCookies([guestFixture("LOGIN_INFO")].compactMap { $0 }))
        precondition(!ExtractorSessionCookie.containsAccountCookies(allowed.compactMap { guestFixture($0) }))
        precondition(guestFixture("PREF", domain: ".google.com").flatMap { ExtractorSessionCookie(cookie: $0) } == nil)
        print("Media source fixtures passed")
    }
}
