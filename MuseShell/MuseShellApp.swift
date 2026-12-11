import SwiftUI

@main
struct MuseShellApp: App {
    var body: some Scene {
        WindowGroup {
            #if PREVIEW_TEST_HOST
            // XCTest uses local fixtures; do not load the live service in its host.
            Color.clear
            #else
            ContentView()
            #endif
        }
    }
}
