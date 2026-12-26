//
//  FreeTubeApp.swift
//  FreeTube
//
//  Created by leshko on 17/5/26.
//
//  CLAUDE.md says iOS 16.0+, but SwiftData and `@Observable` require iOS 17.0+. The deployment
//  target should be bumped to 17.0 in the Xcode project; this file requires iOS 17.
//

import SwiftUI
import SwiftData

@main
@available(iOS 17.0, *)
struct FreeTubeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appEnvironment = AppEnvironment.shared
    @State private var showStorageWarning = false

    var body: some Scene {
        WindowGroup {
            Group {
                if let container = PersistenceController.sharedContainer {
                    RootView()
                        .environment(appEnvironment.playerStateManager)
                        .modelContainer(container)
                        .onAppear {
                            showStorageWarning = PersistenceController.isTemporary
                        }
                        .alert("Temporary local storage", isPresented: $showStorageWarning) {
                            Button("OK", role: .cancel) {}
                        } message: {
                            Text("The saved database could not be opened. Existing data has not been deleted. New history and favorites will not persist until the database can be opened.")
                        }
                } else {
                    ContentUnavailableView(
                        "Local storage unavailable",
                        systemImage: "externaldrive.badge.exclamationmark",
                        description: Text("FreeTube could not open local storage. Your existing database has not been deleted. Restart the app and check available storage.")
                    )
                }
            }
            .preferredColorScheme(.dark)
        }
        // Menu-bar items + keyboard shortcuts. Only meaningful on Mac (via "Designed for
        // iPad on Mac" — Catalyst would also pick them up if we ever enable it), but
        // harmless to register everywhere — iPhone shows no menu bar, iPad-with-keyboard
        // picks up the shortcuts which is a fine bonus. See `MacCommands`.
        .commands {
            MacCommands(player: appEnvironment.playerStateManager)
        }
    }
}
