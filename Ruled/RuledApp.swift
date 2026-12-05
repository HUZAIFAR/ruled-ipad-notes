import SwiftUI

@main
struct RuledApp: App {
    @StateObject private var store = LibraryStore()

    var body: some Scene {
        WindowGroup {
            LibraryRootView()
                .environmentObject(store)
        }
    }
}
