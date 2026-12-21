import QuartzCore
import UIKit

/// Renders page bitmaps off the main thread, most important first.
///
/// The caller describes what it wants *now* with `setWanted(_:)` (called on
/// every visible-range change), ordered by priority. Each lane renders one job
/// at a time and only ever picks its next job from the latest wanted list, so
/// pages that scrolled past are never rendered and nothing piles up behind a
/// slow page: after dragging the scroll bar over 300 pages the old FIFO queue
/// rendered 299 pages before the one you stopped on.
///
/// Three lanes, each with its own thread (and, for PDFs, its own document):
/// - `preview`: quick low-resolution images so a page is never blank for long;
/// - `full`: the sharp page bitmaps and zoomed-in detail;
/// - `heavy`: full-sharpness renders of heavy pages, which take seconds and
///   can't be interrupted, so they never hold up the other pages.
final class PageRenderQueue {
    enum Lane: Int, CaseIterable {
        case preview, full, heavy
    }

    struct Job {
        /// Cache key of the image this job produces.
        let key: String
        let lane: Lane
        /// Runs on the lane's thread.
        let render: () -> CGImage?
    }

    let cache = PageBitmapCache<CGImage>()
    /// Called on the main thread after a job finishes: its image is in the
    /// cache, or (if it rendered nothing) its key is in `failed`.
    var onImageReady: ((String) -> Void)?
    /// Renders finished so far (for measuring).
    private(set) var finishedRenders = 0
    /// When the last memory warning arrived (render nothing ahead for a while after one).
    private(set) var lastMemoryWarning: CFTimeInterval = -.infinity

    private var wanted: [Job] = []
    private var running: [Lane: String] = [:]
    /// Keys whose job rendered nothing (a page the PDF lists but doesn't
    /// have, a file that can't be opened again, no memory for the bitmap).
    /// They are skipped until a memory warning or going to the background,
    /// when documents are reopened and memory freed. Without this the view
    /// asked for the same failed page again at once: 23,000 renders a
    /// second and a core kept busy for as long as the page was on screen.
    private var failed: Set<String> = []
    private let queues: [DispatchQueue]

    init() {
        queues = Lane.allCases.map { DispatchQueue(label: "ruled.page.render.\($0)", qos: .userInitiated) }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didReceiveMemoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Replaces the wanted list (most important first). Main thread only.
    func setWanted(_ jobs: [Job]) {
        wanted = jobs
        pump()
    }

    /// Whether a job with this key is rendering right now.
    func isRunning(_ key: String) -> Bool {
        running.values.contains(key)
    }

    var isIdle: Bool { running.isEmpty }

    /// Whether a job with this key rendered nothing (see `failed`).
    func hasFailed(_ key: String) -> Bool {
        failed.contains(key)
    }

    /// Records that `key` can't be rendered for now (for images rendered
    /// outside the queue).
    func markFailed(_ key: String) {
        failed.insert(key)
    }

    private func pump() {
        for lane in Lane.allCases where running[lane] == nil {
            guard let index = wanted.firstIndex(where: { job in
                job.lane == lane && !cache.contains(job.key) && !running.values.contains(job.key)
                    && !failed.contains(job.key)
            }) else { continue }
            let job = wanted.remove(at: index)
            running[lane] = job.key
            queues[lane.rawValue].async { [weak self] in
                let image = autoreleasepool { job.render() }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.running[lane] = nil
                    self.finishedRenders += 1
                    if let image {
                        self.cache.setObject(image, forKey: job.key, cost: image.bytesPerRow * image.height)
                    } else {
                        self.failed.insert(job.key)
                    }
                    self.onImageReady?(job.key)
                    self.pump()
                }
            }
        }
    }

    @objc private func didReceiveMemoryWarning() {
        lastMemoryWarning = CACurrentMediaTime()
        cache.purgeAndShrink()
        failed.removeAll()
    }

    @objc private func didEnterBackground() {
        // Keep about the pages on screen so coming back doesn't flash white.
        cache.trim(toCost: PageBitmapCache<CGImage>.megabytes(32))
        failed.removeAll()
    }
}

/// Opaque page bitmaps in the format Core Animation shows without converting.
enum PageBitmap {
    /// Renders `region` of a page (page-local `PageLayout` points) at `scale`
    /// pixels per point. `draw` gets a UIKit-style context: origin at the
    /// page's top-left corner, y down, one unit per `PageLayout` point. The
    /// region fills the bitmap exactly: when its size isn't a whole number of
    /// pixels, `scale` is stretched a hair to the next one. Otherwise the
    /// layer showing the bitmap over the page would shift what is on it, by
    /// more the further down the page, and rules wouldn't sit under the ink.
    static func render(region: CGRect, scale: CGFloat, background: UIColor = .white,
                       draw: (CGContext) -> Void) -> CGImage? {
        let width = Int((region.width * scale).rounded(.up))
        let height = Int((region.height * scale).rounded(.up))
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        ctx.setFillColor(background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: CGFloat(width) / region.width, y: -CGFloat(height) / region.height)
        ctx.translateBy(x: -region.minX, y: -region.minY)
        ctx.clip(to: region)
        ctx.interpolationQuality = .high
        UIGraphicsPushContext(ctx)
        draw(ctx)
        UIGraphicsPopContext()
        return ctx.makeImage()
    }
}
