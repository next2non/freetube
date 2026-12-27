import Foundation

@main
struct MediaSourceTests {
    static func main() throws {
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
        precondition(MediaExtractionFailure.classify("HTTP Error 403") == .access)
        print("Media source fixtures passed")
    }
}
