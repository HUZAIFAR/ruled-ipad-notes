import Foundation
#if RULED_PRIVATE_PENCILKIT
import ObjectiveC
#endif

/// PencilKit reads all the handwriting on a canvas in the background, for
/// Apple's auto-refine, proofreading and data detection. Ruled uses none of
/// those, and on a long note the reading takes minutes of full CPU, a lot of
/// memory and large disk writes, every time a note opens with ink PencilKit
/// hasn't read yet (and after edits that replace the drawing).
///
/// There is no public switch, so this replaces the private method that starts
/// the reading with one that does nothing. If a later iOS renames the method
/// or changes its shape, nothing is replaced and PencilKit behaves as before.
///
/// App Review doesn't allow private methods (guideline 2.5.1), so only builds
/// with `RULED_PRIVATE_PENCILKIT` set (Debug) have this. A Release build, the
/// one for the App Store, holds none of these names and leaves PencilKit alone.
enum HandwritingRecognition {
    #if RULED_PRIVATE_PENCILKIT
    private static let starters = [
        "_initializeRecognitionForDrawingIfNecessary:",
        "_initializeRecognitionForDrawingIfNecessary:withVisibleOnscreenStrokes:",
        "_initializeRecognitionForDrawingIfNecessary:withVisibleOnscreenStrokes:createIfDrawingIfEmpty:",
    ]

    private static var done = false

    /// Call once, on the main thread, before any canvas is made.
    static func turnOff() {
        guard !done else { return }
        done = true
        guard let cls = NSClassFromString("PKAttachmentView") else {
            #if DEBUG
            NSLog("Ruled: PKAttachmentView doesn't exist; handwriting recognition left on")
            #endif
            return
        }
        let nothing: @convention(block) (AnyObject) -> Void = { _ in }
        let imp = imp_implementationWithBlock(nothing)
        var replaced = 0
        for name in starters {
            let selector = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(cls, selector),
                  let types = method_getTypeEncoding(method),
                  types.pointee == UInt8(ascii: "v") // returns nothing, so doing nothing is safe
            else { continue }
            method_setImplementation(method, imp)
            replaced += 1
        }
        #if DEBUG
        NSLog("Ruled: handwriting recognition starters replaced: \(replaced) of \(starters.count)")
        #endif
    }
    #else
    static func turnOff() {}
    #endif
}
