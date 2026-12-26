import UIKit

/// Background-task registration belongs to the process launch lifecycle, not a
/// SwiftUI view or state initializer which the framework may recreate.
@available(iOS 17.0, *)
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BackgroundDownloadCoordinator.shared.registerBackgroundTasks()
        return true
    }
}
