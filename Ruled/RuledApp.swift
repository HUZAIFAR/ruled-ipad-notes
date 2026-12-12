import SwiftUI

@main
struct RuledApp: App {
    @StateObject private var store = LibraryStore()

    init() {
        HandwritingRecognition.turnOff()
    }

    var body: some Scene {
        WindowGroup {
            LibraryRootView()
                .environmentObject(store)
        }
    }
}
