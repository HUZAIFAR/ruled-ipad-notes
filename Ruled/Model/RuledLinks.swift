import Foundation

/// The web pages the app links to.
enum RuledLinks {
    /// App Review needs the policy linked from inside the app (guideline 5.1.1(i)).
    static let privacyPolicy = URL(string: "https://github.com/HUZAIFAR/ruled-ipad-notes/blob/main/docs/PRIVACY.md")!
    static let support = URL(string: "https://github.com/HUZAIFAR/ruled-ipad-notes/issues")!
}
