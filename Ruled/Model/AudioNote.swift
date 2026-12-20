import Foundation

/// A voice/lecture recording attached to a note.
struct AudioRecording: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var fileName: String
    var created: Date = Date()
    var duration: TimeInterval = 0

    var formattedDuration: String {
        let total = max(0, Int(duration.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
