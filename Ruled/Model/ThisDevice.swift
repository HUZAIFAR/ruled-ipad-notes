import UIKit

enum ThisDevice {
    /// What to call the device in a sentence: "iPhone" or "iPad".
    static let name = UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "iPad"
}
