import SwiftUI

@available(iOS 17.0, *)
struct VideoDownloadButton: View {
    let video: Video

    private var isBusy: Bool {
        DownloadManager.shared.activeTasks.contains { task in
            guard task.videoID == video.id else { return false }
            switch task.state {
            case .queued, .downloading, .paused: return true
            default: return false
            }
        }
    }

    var body: some View {
        if !video.id.hasPrefix("fetch-"), DownloadManager.shared.localFile(for: video.id) == nil {
            Button {
                Task {
                    // DownloadManager records progress and failures in the Downloads screen.
                    _ = try? await DownloadManager.shared.ensureDownloaded(
                        video: video, quality: UserPreferences().preferredQuality, priority: .userInitiated
                    )
                }
            } label: {
                Label(isBusy ? "Downloading…" : "Download", systemImage: "arrow.down.circle")
            }
            .disabled(isBusy)
        }
    }
}
