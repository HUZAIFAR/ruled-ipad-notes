import Foundation

/// A voice/lecture recording attached to a note.
struct AudioRecording: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var fileName: String
    var created: Date = Date()
    var duration: TimeInterval = 0
    /// Shared by the parts of one lecture, recorded in several files because
    /// something cut it short, with each one's place in it from 1. Missing
    /// from recordings made before these existed.
    var lectureID: UUID?
    var part: Int?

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
        lectureID = c.lenient(UUID.self, forKey: .lectureID)
        part = c.lenient(Int.self, forKey: .part)
    }
}

extension Array where Element == AudioRecording {
    /// As the panel lists them: lectures in the order their latest part has
    /// here (newest first), and each one's parts in the order they were recorded.
    var byLecture: [AudioRecording] {
        var order: [UUID] = []
        var parts: [UUID: [AudioRecording]] = [:]
        for item in self {
            let lecture = item.lectureID ?? item.id
            if parts[lecture] == nil { order.append(lecture) }
            parts[lecture, default: []].append(item)
        }
        return order.flatMap { parts[$0, default: []].sorted { ($0.part ?? 1, $0.created) < ($1.part ?? 1, $1.created) } }
    }

    /// The part of the same lecture to play after `item`.
    func nextPart(after item: AudioRecording, where canPlay: (AudioRecording) -> Bool) -> AudioRecording? {
        guard let lecture = item.lectureID, let part = item.part else { return nil }
        return filter { $0.lectureID == lecture && ($0.part ?? 0) > part && canPlay($0) }
            .min { ($0.part ?? 0) < ($1.part ?? 0) }
    }
}

extension AudioRecording: FiniteForSaving {
    func finiteForSaving() -> AudioRecording {
        var copy = self
        if !duration.isFinite { copy.duration = 0 }
        return copy
    }
}
