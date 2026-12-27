import SwiftUI

/// The menu entry that saves a video to the device. Shows nothing once the file is there.
@available(iOS 17.0, *)
struct DownloadMenuButton: View {
    let video: Video

    var body: some View {
        if DownloadManager.shared.localFile(for: video.id) == nil {
            if DownloadManager.shared.isDownloading(video.id) {
                Button {} label: {
                    Label("Downloading…", systemImage: "arrow.down.circle.dotted")
                }
                .disabled(true)
            } else {
                Button {
                    DownloadManager.shared.startDownload(video)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }
        }
    }
}
