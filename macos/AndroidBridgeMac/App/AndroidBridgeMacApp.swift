import SwiftUI

/// App entry point.
///
/// There is deliberately no WindowGroup: this product has no Dock icon and no main
/// window (LSUIElement = YES in Info.plist). Everything lives behind the status item
/// created by MenuBarManager, and the only Scene below exists so SwiftUI has a
/// scene to attach to — it is never shown.
@main
struct AndroidBridgeMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
