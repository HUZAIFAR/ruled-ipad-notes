import Foundation

/// A voice/lecture recording attached to a note.
struct AudioRecording: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var fileName: String
    var created: Date = Date()
    var duration: TimeInterval = 0

    var formattedDuration: String {
        guard duration.isFinite, duration > 0 else { return "0:00" }
        let total = Int(min(duration, 359_999).rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

extension AudioRecording {
    /// Missing or damaged fields fall back to defaults; only the recording's
    /// file name is required.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fileName = try c.decode(String.self, forKey: .fileName)
        id = c.lenient(UUID.self, forKey: .id) ?? UUID()
        title = c.lenient(String.self, forKey: .title) ?? "Recording"
        created = c.lenient(Date.self, forKey: .created) ?? Date()
        let seconds = c.lenient(TimeInterval.self, forKey: .duration) ?? 0
        duration = seconds.isFinite ? max(0, seconds) : 0
    }
}

extension AudioRecording: FiniteForSaving {
    func finiteForSaving() -> AudioRecording {
        var copy = self
        if !duration.isFinite { copy.duration = 0 }
        return copy
    }
}
