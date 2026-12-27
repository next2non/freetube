import SwiftUI

@available(iOS 17.0, *)
struct SettingsScreen: View {
    @State private var model = SettingsViewModel()
    @State private var showingResetConfirmation = false
    @State private var auth = AuthState.shared
    @State private var showingGuestSession = false
    @State private var hasGuestSession = false

    /// Drives the live cache-usage line under the download cache limit picker. The store is
    /// `@Observable`, so reading `entries` here re-renders the view when downloads land or
    /// the cache eviction sweep deletes files.
    @State private var downloads = DownloadsStore.shared

    /// Observed so the "Save logs to file" section re-renders when the writer opens / closes
    /// the current log file.
    @State private var logWriter = LogFileWriter.shared

    /// Wraps a single URL for the Share sheet. Optional because the sheet only presents when
    /// the user taps "Share latest log" AND there's a file to share. `nil` → sheet not shown.
    @State private var shareLogURL: URL?

    /// "Are you sure?" confirmation for the destructive Clear-all-logs button.
    @State private var showingClearLogsConfirmation = false

    private var currentCacheBytes: Int64 {
        downloads.entries.reduce(0) { $0 + $1.fileSize }
    }

    private var formattedCacheUsage: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: currentCacheBytes)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Preferred quality", selection: Bindable(model).preferredQuality) {
                        ForEach(VideoQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    Toggle("Download if streaming fails", isOn: Bindable(model).downloadIfStreamingFails)
                    Toggle("Autoplay next video", isOn: Bindable(model).autoplayNext)
                } header: {
                    Text("Playback")
                } footer: {
                    Text("FreeTube always tries streaming first. If no playable stream opens, it can download a playable file and start playback. Turn off the fallback to stream only.")
                }

                if auth.status == .loggedOut {
                    Section {
                        LabeledContent("Guest session", value: hasGuestSession ? "Prepared" : "Not prepared")
                        Button {
                            showingGuestSession = true
                        } label: {
                            Label(hasGuestSession ? "Refresh guest session" : "Prepare guest session", systemImage: "person.crop.circle")
                        }
                        if hasGuestSession {
                            Button("Clear guest session", role: .destructive) {
                                CookieStore.shared.clearGuestSession()
                                hasGuestSession = false
                            }
                        }
                    } header: {
                        Text("Guest session")
                    } footer: {
                        Text("Use YouTube without an account when the source allows it. Guest consent and visitor cookies are stored separately from account credentials, and can be cleared here. Some sources still require sign-in.")
                    }
                }

                Section("Search") {
                    Toggle("Restricted search mode", isOn: Bindable(model).restrictedSearchMode)
                }

                Section {
                    Toggle("Allow cellular data", isOn: Bindable(model).allowCellularDownloads)
                    Picker("Cache limit", selection: Bindable(model).downloadCacheLimit) {
                        ForEach(DownloadCacheLimit.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    Picker("Parallel fragments", selection: Bindable(model).concurrentFragments) {
                        ForEach([1, 2, 4, 8, 16], id: \.self) { value in
                            Text(value == 1 ? "1 (sequential)" : "\(value)").tag(value)
                        }
                    }
                } header: {
                    Text("Downloads")
                } footer: {
                    Text("Currently using \(formattedCacheUsage). When the cache exceeds the limit, the oldest downloads are removed to fit.\n\nParallel fragments controls how many HLS/DASH chunks yt-dlp fetches at once inside a single download — higher values are faster on good connections; values above 8 can trigger YouTube rate-limiting.")
                }

                Section {
                    LabeledContent("Version") {
                        Text(model.ytDlpVersion.isEmpty ? "Not yet loaded" : model.ytDlpVersion)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    LabeledContent("Python runtime") {
                        Text(verbatim: model.pythonVersion)
                            .foregroundStyle(.secondary)
                    }
                    if let upstream = model.ytDlpUpstreamVersion {
                        LabeledContent("Latest upstream") {
                            Text(verbatim: upstream).foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("Last updated") {
                        Text(model.ytDlpLastUpdatedDisplay ?? "Never")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        model.updateYtDlpNow()
                    } label: {
                        HStack {
                            Label("Update now", systemImage: "arrow.down.circle")
                            if model.isUpdatingYtDlp {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(model.isUpdatingYtDlp)

                    if let status = model.ytDlpUpdateStatus {
                        switch status {
                        case .success(let version):
                            Label("Updated to \(version)", systemImage: "checkmark.circle")
                                .foregroundStyle(.green)
                                .font(.footnote)
                        case .noChange(let version):
                            Label("Latest compatible version (\(version))", systemImage: "checkmark.circle")
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        case .failure(let message):
                            Label(message, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                                .font(.footnote)
                        }
                    }
                } header: {
                    Text(verbatim: "yt-dlp")
                } footer: {
                    Text("Experimental engine: Python 3.13, yt-dlp 2026.12.12 and upstream EJS 0.9.0. Update verifies the bundled version and checks GitHub. New engine versions require a rebuilt IPA until runtime compatibility is verified.")
                }

                Section {
                    Toggle("Save logs to file", isOn: Bindable(model).logToFile)
                    if model.logToFile, let url = logWriter.currentLogFileURL {
                        LabeledContent("Current log") {
                            Text(url.lastPathComponent)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Button {
                        // Prefer the active file; fall back to the latest historical one
                        // so the Share button still works right after the toggle is flipped
                        // off (writer closes the file, currentLogFileURL goes nil, but the
                        // file is still on disk and shareable).
                        shareLogURL = logWriter.currentLogFileURL ?? LogFileWriter.allLogFiles().first
                    } label: {
                        Label("Share latest log…", systemImage: "square.and.arrow.up")
                    }
                    .disabled(LogFileWriter.allLogFiles().isEmpty)
                    if MacIntegration.isRunningOnMac {
                        Button {
                            MacIntegration.revealInFinder(LogFileWriter.logsDirectory())
                        } label: {
                            Label("Show log folder", systemImage: "folder")
                        }
                    }
                    Button(role: .destructive) {
                        showingClearLogsConfirmation = true
                    } label: {
                        Label("Clear all logs", systemImage: "trash")
                    }
                    .disabled(LogFileWriter.allLogFiles().isEmpty)
                } header: {
                    Text("Diagnostics")
                } footer: {
                    Text("When enabled, every app launch creates a new log file under Documents/Logs/ (visible in the Files app). Each file starts with the app version, build, iOS version, and device model, followed by timestamped entries from FreeTube's subsystem. Useful for sharing diagnostics with the developer when something breaks in TestFlight or sideload installs.")
                }

                Section {
                    Button {
                        showingResetConfirmation = true
                    } label: {
                        Label("Reset session", systemImage: "arrow.counterclockwise")
                            .foregroundStyle(.white)
                    }
                } header: {
                    Text("Troubleshooting")
                } footer: {
                    Text("Wipes stored cookies and the visitor token. The next playback attempt will run anonymously. Use this if playback or sign-in is stuck.")
                }

                Section {
                    Text("FreeTube is a personal/sideload-only YouTube client. It uses YouTubeKit (cookie-based, no Google API key) plus yt-dlp for downloads. YouTube can change its internal API at any time — please be patient when things break.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("About")
                } footer: {
                    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                    Text("v\(version) (\(build)) — [freetube.io](https://freetube.io)")
                }
            }
            .navigationTitle("Settings")
            .onAppear { hasGuestSession = CookieStore.hasGuestSession() }
            .onChange(of: auth.status) { _, _ in
                hasGuestSession = CookieStore.hasGuestSession()
            }
            .sheet(isPresented: $showingGuestSession, onDismiss: {
                hasGuestSession = CookieStore.hasGuestSession()
            }) {
                GuestSessionScreen()
            }
            .confirmationDialog("Reset session?", isPresented: $showingResetConfirmation, titleVisibility: .visible) {
                Button("Reset", role: .destructive) {
                    Task { await SessionManager.shared.handleExpiredSession() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This signs you out and clears cached cookies.")
            }
            // System Share sheet for the log file. `ShareLink` would be cleaner, but
            // file:// URLs inside SwiftUI's `ShareLink` sometimes serialize as plain text
            // — UIActivityViewController via the existing `ActivityShareSheet` is the
            // reliable path for picking "Save to Files", AirDrop, Mail, etc.
            .sheet(isPresented: Binding(
                get: { shareLogURL != nil },
                set: { if !$0 { shareLogURL = nil } }
            )) {
                if let url = shareLogURL {
                    ActivityShareSheet(activityItems: [url])
                }
            }
            .confirmationDialog(
                "Delete all log files?",
                isPresented: $showingClearLogsConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    model.clearLogFiles()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes every file under Documents/Logs/. If \"Save logs to file\" is on, a fresh log file will be opened for new entries.")
            }
        }
    }
}
