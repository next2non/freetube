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
            VideoFormat(id: "18", url: combined, mimeType: "video/mp4; codecs=\"avc1.64001f, mp4a.40.2\"", height: 360, width: 640, bitrate: 1000,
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
        precondition(source.direct(quality: .p360).map(\.url) == [hls, combined].compactMap { $0 })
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
        let page = URL(string: "https://www.youtube.com/watch?v=abcDEF123_-")!
        precondition(RemoteMedia.youtubeVideoID(from: page) == "abcDEF123_-")
        precondition(RemoteMedia.youtubeVideoID(from: URL(string: "https://youtu.be/abcDEF123_-?t=5")!) == "abcDEF123_-")
        precondition(RemoteMedia.youtubeVideoID(from: URL(string: "https://m.youtube.com/shorts/abcDEF123_-")!) == "abcDEF123_-")
        precondition(RemoteMedia.youtubeVideoID(from: URL(string: "https://youtube.com.evil.invalid/watch?v=abcDEF123_-")!) == nil)
        precondition(RemoteMedia.youtubeVideoID(from: URL(string: "https://youtube.com/watch?v=short")!) == nil)
        let native = RemoteMedia.fromNative(info: info, formats: formats, webpageURL: page)
        precondition(native?.title == "Fixture")
        precondition(native?.formats.count == 4)
        precondition(native?.formats.first?.vcodec == "avc1.64001f")
        precondition(native?.formats.first?.acodec == "mp4a.40.2")
        precondition(native?.formats.first?.isProgressive == true)
        precondition(native?.formats.first(where: { $0.id == "140" })?.isAudioOnly == true)
        precondition(native?.formats.first(where: { $0.id == "native-hls" })?.label == "HLS (auto)")
        precondition(native.map { MediaSource(media: $0).direct(quality: .p360).contains { $0.url == hls } } == true)
        let emptyInfo = VideoInfo(video: video, descriptionText: nil, likeCount: nil, isLikedByUser: false,
                                  isDislikedByUser: false, recommended: [], streamingURL: nil,
                                  mediaUserAgent: nil, formats: [])
        precondition(RemoteMedia.fromNative(info: emptyInfo, formats: [], webpageURL: page) == nil)
        precondition(RemoteMedia.fromNative(info: emptyInfo, formats: [formats[1]], webpageURL: page) == nil)
        print("Media source and native link fixtures passed")
    }
}
