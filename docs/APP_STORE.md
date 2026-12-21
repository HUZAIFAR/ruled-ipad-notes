# App Store readiness

Where Ruled stands for an App Store submission: what's done, what's left, the
decisions only you can make, and text to paste into App Store Connect.
Checked against the App Review Guidelines dated October 16, 2026, and against
Apple's privacy-manifest and export-compliance documentation as of December 2026.

## Done

| Item | How it was checked |
|---|---|
| Privacy manifest, `Ruled/PrivacyInfo.xcprivacy`: no tracking, no tracking domains, no collected data, and four required-reason APIs: **UserDefaults → CA92.1**, **file timestamps → C617.1**, **system boot time → 35F9.1**, **disk space → E174.1** | The two scans under "Notes on the manifest", run on a Release device build. The file is in the built `.app`. |
| Export compliance: `ITSAppUsesNonExemptEncryption = NO` (build setting `INFOPLIST_KEY_ITSAppUsesNonExemptEncryption`) | The built `Info.plist` has `false`. |
| Release device builds declare only `_ruledlive._tcp`. The simulator-only test type `_ruledlive-dev._tcp` is removed by the "Strip simulator-only Bonjour type" build phase. | `plutil -p` on the Info.plist of a clean Release-iphoneos build, an incremental one and an archive. Debug builds and simulator builds keep both types. |
| App icon: a single 1024×1024 RGB PNG with no alpha channel | `sips` |
| iPhone and iPad (`TARGETED_DEVICE_FAMILY = "1,2"`: an iPad-only app can't be installed on iPhone Duo, and it can't be offered there without the other iPhones), all four orientations on iPad and all but upside down on iPhone, `UIRequiresFullScreen` not set (so Split View, Slide Over and Stage Manager work), generated launch screen, category Productivity, minimum iOS and iPadOS 17.0, version 1.0 (1) | build settings and the built Info.plist |
| Nothing debug-only ships: no entitlements file; `DEBUG` and testability are set for Debug only | `project.pbxproj` |

### Notes on the manifest

- **System boot time (35F9.1):** the page bitmap cache and the library's drag and drop read `ProcessInfo.systemUptime` to measure the time between events in the app, which is what 35F9.1 covers. Ruled also calls `CACurrentMediaTime()` (laser pointer fade, hold-to-snap timing), which isn't on Apple's list.
- **Disk space (E174.1):** when a PDF export comes out incomplete, the free space decides whether Ruled says that the storage is full.
- **File timestamps (C617.1):** exports and shared recordings clean up their own temp folders by date, ZIP exports carry each file's modification date, Repair Library reads the dates of the notes' files and of the kept copies of the list, and audio notes read `creationDateKey` on recordings. All of these files are in the app's container, which C617.1 covers. The CollaNote import reads file *sizes* (`fileSizeKey`) in the folder the user picks. That API isn't on Apple's list, so it needs no reason. If code is ever added that reads *timestamps* of user-picked files, add **3B52.1**.
- **Re-check after every merge**, on a Release device build. It takes two scans, because neither sees everything: `nm -u` lists imported symbols but not Objective-C selectors, and the selector scan misses imported constants.

  ```bash
  # Imported symbols
  nm -u Ruled.app/Ruled | grep -E 'NSUserDefaults|[Mm]odificationDate|[Cc]reationDate|NSFileSystem|_stat|getattrlist|mach_absolute_time|[Vv]olumeAvailable'
  # Objective-C selectors
  otool -v -s __TEXT __objc_methname Ruled.app/Ruled | grep -wE 'systemUptime|fileModificationDate|fileCreationDate|creationDate|modificationDate|attributesOfItemAtPath:error:|attributesOfFileSystemForPath:error:|volumeAvailableCapacity.*|activeInputModes'
  ```

  Expected as of December 21, 2026: the first prints `NSUserDefaults` (also inside `AppStorage` symbols), `NSFileCreationDate`, `NSFileModificationDate`, `NSURLContentModificationDateKey`, `NSURLCreationDateKey`, `NSURLVolumeAvailableCapacityKey` and the matching `URLResourceValues` getters; the second prints only `systemUptime` and `attributesOfItemAtPath:error:`. Anything else needs a reason in the manifest before uploading, or App Store Connect answers with ITMS-91053.

## Must do before submitting

1. **Privacy policy URL (guideline 5.1.1(i)).** The policy is `docs/PRIVACY.md`, and the library's ••• menu links to it (`RuledLinks.privacyPolicy`). **Push the repository before submitting**, or both links lead nowhere, and enter the same address in App Store Connect.
2. **Third-party AI disclosure and consent for Live to Computer (5.1.2(i)).** **Done:** Ruled asks once, before it looks for a computer or sends anything, and names who can read shared notes. Raise `LiveShareService.consentVersion` if that text changes in substance. The background is under "Guideline risks".
3. **The private PencilKit calls (2.5.1): done.** Release builds leave them out (see below). Before each upload, check that `strings -a Ruled.app/Ruled | grep -E 'PKAttachmentView|PKSelectionGestureView|_initializeRecognition'` prints nothing.
4. **Companion link.** `LiveShareService.companionRepoURL` points at this source repository on GitHub. Point it at a page made for App Store users: a product page, or a releases repository with plain install steps. Without that, a reviewer who taps "Get Ruled Live for Mac & Windows" lands on an app project's source code. The README already plans for this.
5. **Screenshots and metadata:** App Store Connect requires iPhone and iPad screenshots (check its current size list; it asks for the largest display of each). Add iPhone Duo ones too, of both displays: they earn a badge on the product page, and every submission needs them from April 2027. Keep competitor names (CollaNote, Claude Code, Codex, Antigravity) out of the app name, subtitle and keywords (2.3.7). Describing compatibility in the description is fine.
6. **Signing:** archive with your paid team (the personal team can't upload). `DEVELOPMENT_TEAM` stays blank in the repo because the repo is public: set it locally in Xcode when archiving.

## Decisions for you

| Decision | Options | Recommendation |
|---|---|---|
| Private PencilKit calls | (a) keep as is; (b) compile them out of App Store builds; (c) restructure to avoid the cost | **Decided: (b).** `RULED_PRIVATE_PENCILKIT` is set in Debug only. (c) is possible follow-up work. |
| Live disclosure | (a) a one-time consent sheet before the first connection; (b) rely on the local-network prompt text and the review notes | **(a).** The guideline now names "third-party AI" explicitly. |
| Export compliance | `NO` (exempt: only OS-provided TLS, plus SHA-256 used as a fingerprint) | Keep `NO`. Whether you also owe BIS an annual self-classification report for mass-market software isn't settled here. Since 2021 most mass-market items are exempt from it, but confirm for your situation (bis.gov, "annual self-classification"). |
| Privacy label | "Data Not Collected" | **Yes**, with the reasoning below. |
| Save to Photos | Add `NSPhotoLibraryAddUsageDescription` so the share sheet offers Save Image, or leave it out (Save to Files still works) | Your call. It's a small feature, not a fix. |
| Category | Productivity (current) or Education | Productivity. Education also fits a study app. It only affects browsing. |

## Guideline risks

### 2.5.1 Public APIs only: private PencilKit calls (resolved for Release builds)

Option 2 below is in place: only Debug builds, for sideloading, contain these calls. The rest of this section is the reasoning.

**What the code does (Debug builds)**

- `Ruled/Editor/HandwritingRecognition.swift` looks up the private class `PKAttachmentView` with `NSClassFromString`. It then replaces three private methods with no-ops using `class_getInstanceMethod` and `method_setImplementation`:
  - `_initializeRecognitionForDrawingIfNecessary:`
  - `…:withVisibleOnscreenStrokes:`
  - `…:withVisibleOnscreenStrokes:createIfDrawingIfEmpty:`

  This stops PencilKit's background handwriting recognition, which on long notes used minutes of CPU and got the app killed.
- `Ruled/Editor/FingerSelection.swift` finds the private view `PKSelectionGestureView` by class name inside `PKCanvasView` and sets `isUserInteractionEnabled = false`. This turns off PencilKit's finger selection and its Select All / Insert Space menu.

**What Apple's static analysis sees.** These literal strings are in the Release binary (`strings Ruled.app/Ruled`):
`PKAttachmentView`, `PKSelectionGestureView`, and the three `_initializeRecognitionForDrawingIfNecessary…` selectors. The binary also imports `NSClassFromString`, `NSSelectorFromString`, `class_getInstanceMethod` and `method_setImplementation`. App Store Connect's checks match strings like these against Apple's private symbols. A leading-underscore selector on a framework class combined with runtime method replacement is the classic pattern behind a "Non-public API usage" rejection at upload (reported to developers as ITMS-90338) or a 2.5.1 rejection by a reviewer. Detection isn't guaranteed and apps sometimes pass. When they don't, the cost is a resubmission. A later OS can also rename these internals: the code already does nothing if the names are missing, so it won't crash, but the CPU problem comes back silently.

**Is there a public switch?** No. A search of the iOS 27.3 SDK (PencilKit headers and Swift interface) found nothing that turns off recognition, auto-refine, proofreading or data detection on `PKCanvasView`/`PKDrawing`:
- iOS 27 adds `PKStrokeRecognizer`, a public, opt-in recognizer you create yourself. It doesn't control the canvas's built-in one.
- `maximumSupportedContentVersion` (iOS 17) limits ink features, not recognition.
- `drawingPolicy`, `drawingEnabled` (iOS 18) and `selectedStrokeIDs`/`selection` (iOS 27) are public. None of them turns off the finger-selection gestures.

**Options**

1. **Keep it and submit.**
   - Pros: no behaviour change, no work.
   - Cons: a real chance of a 2.5.1 rejection, now or at any later update. If rejected, you pick (2) or (3) under time pressure.
2. **Compile both out of App Store builds.** Wrap the bodies of `HandwritingRecognition.turnOff()` and `FingerSelection.turnOff(in:)` in an `#if` on a custom flag, for example `RULED_PRIVATE_PENCILKIT`. Set it in Debug, or in an extra "Sideload" configuration, and leave it unset in Release.
   - The acceptance test is that `strings` on the Release binary shows none of the five names above.
   - Pros: the App Store build is clean. Your own sideloaded build keeps today's behaviour.
   - Cons: App Store users get PencilKit's recognition CPU cost on long notes (the memory kills seen earlier) and PencilKit's finger-selection menu. Ruled's own Select All / Insert Space still work.
   - Don't try to hide the strings (splitting or encoding them). That violates 2.5.1 and is treated more harshly than plain use.
3. **Reduce what PencilKit has to read, using public API only.** Recognition cost grows with the strokes in one canvas. Possible approaches:
   - Keep only the pages near the viewport in the live `PKCanvasView` and show the others as rendered images (`PKDrawing.image(from:scale:)`).
   - Use one canvas per page.

   For finger selection, a public-API approach is to add Ruled's own gesture recognizers that win over PencilKit's: `require(toFail:)` and delegate rules on the canvas's public gesture recognizers. Selection still runs on a private subview, so test it on device.
   - Pros: no private API, and it may also speed up opening long notes.
   - Cons: a large change to `CanvasViewController` and the page model. It needs careful testing with the Pencil.

### 5.1.2(i) Sharing with third-party AI (medium risk)

The guideline now reads, in part: *"You must clearly disclose where personal data will be shared with third parties, including with third-party AI, and obtain explicit permission before doing so."*

**What Live actually does.** The confirmed data flow:
- The only network code is `NWConnection` and `NWBrowser` in `Ruled/Live/*`. It uses TLS with a pinned certificate, connects only to Bonjour services on the local network (`includePeerToPeer = false`), and reaches only a computer the user paired with a 6-digit code.
- No branch has `URLSession`, WebKit or analytics.
- The note goes to the user's own computer. There, AI coding tools the user runs themselves (Claude Code, Codex, Antigravity) read it when asked, and those tools may send it to their providers under the provider's terms.

So Ruled sends nothing to any AI company itself. But the feature exists so that an AI can read the note, and the UI says so ("Share this note with Claude Code, Antigravity, or Codex"). A reviewer can reasonably call that sharing with third-party AI.

**Today's disclosure:**
- The Live panel says what it does.
- The local-network prompt says "so your AI coding session there can read it".
- Sharing is off by default and chosen per note.

**What's missing** is an explicit, recorded permission step that names the AI tools. Recommended (a code change in `Ruled/Live/LiveViews.swift`): a one-time sheet shown before the first connection. For example:

> **Share notes with your computer?** Notes you share are sent to Ruled Live on your Mac or PC over your Wi‑Fi. AI assistants you run there (Claude Code, Codex, Antigravity) can read them, and may send them to their providers under those providers' terms. Ruled itself doesn't send your notes anywhere else. You choose which notes to share, and can stop at any time. [Not Now] [Continue]

Store the answer, and let the user withdraw it from the Live panel. "Forget This Mac" already exists.

### 2.1 Completeness and 4.2.3 working on its own (low risk if explained)

Ruled is a complete notes app without a computer: Live to Computer is optional, and off by default. A reviewer will see the Live panel's "Connect your computer" state, with "Looking for computers running Ruled Live…" and the download link. Explain this in the review notes and attach a short screen recording of pairing and "check my work". Reviewers rarely install desktop companions. The app has no built-in demo receiver, so don't promise one.

### Other things checked

- **Info.plist purpose strings.** These meet 5.1.1(ii) as written:
  - Microphone: "Ruled records voice and lecture audio attached to your notes while you write."
  - Local network: "Ruled sends the note you're writing to your computer (Mac or Windows), so your AI coding session there can read it."

  An optional, plainer local-network string: "Ruled finds Ruled Live on your Mac or PC on this network and sends it the notes you choose to share, so AI assistants you run there can read them." It hasn't been changed in `Ruled-Info.plist` yet.
- **Photos.** Ruled uses `PHPickerViewController` only, which runs out of process and needs no photo-library permission or purpose string.
- **Device name.** Pairing sends `UIDevice.current.name`. Since iOS 16 that returns a generic "iPad" or "iPhone" unless the app has Apple's user-assigned-device-name entitlement, which Ruled doesn't.
- **Background audio.** `UIBackgroundModes = [audio]` keeps a lecture recording going while the iPad is locked. Background audio is an allowed use (2.5.4). The review notes below say why it is there.
- **One window.** `UIApplicationSupportsMultipleScenes = NO` (so two windows can't overwrite the same note). Without `UIRequiresFullScreen`, Split View, Slide Over and Stage Manager still work with one Ruled window.

### "Save Image" from the share sheet (no crash; optional feature)

Exporting PNGs hands `.png` file URLs to `UIActivityViewController`, and neither share sheet excludes any activity. Checked on the iPadOS 27.0 simulator (Debug build): note → Share → PNG Images. The sheet offers Copy, Assign to Contact, Print, Add to Shared Album, Create Watch Face and Save to Files, but **no Save Image**. The likely reason is that the app has no `NSPhotoLibraryAddUsageDescription`, so the system leaves the action out. Either way, there is nothing to crash.

Whether to offer it is your call. To let people save exported pages straight to Photos, set the build setting `INFOPLIST_KEY_NSPhotoLibraryAddUsageDescription` (no edit to `Ruled-Info.plist`), for example: "Ruled saves the pages you export as images to your photo library." The system then asks for add-only Photos access the first time.

## Suggested App Review notes

> Ruled is a handwriting notes app for iPad and iPhone. Everything in it works on the device alone: notes, PDF import and annotation, audio notes, export and sharing.
>
> No Apple Pencil is needed. Where a Pencil hasn't been used in Ruled, a finger draws and two fingers scroll and zoom. The first time a Pencil is used, one finger starts to scroll instead, and Ruled says so. "Draw with Finger" in a note's ••• menu turns finger drawing on or off at any time.
>
> **Live to Computer** (the radio-waves button in a note's toolbar) is optional and off by default. It sends the note being written, over the local Wi‑Fi, to a free companion called Ruled Live that the user installs on their own Mac or Windows PC. AI coding assistants the user runs on that computer (such as Claude Code) can then read the handwriting and help. The connection is encrypted with TLS and pinned to the computer the user paired with a 6-digit code shown on that computer. Ruled does not send notes to us or to any server. It has no accounts, no analytics and no internet traffic of its own.
>
> Testing without a computer: open any note and tap Live to Computer. Ruled first explains where shared notes go and which AI assistants can read them, and asks for consent. After Continue, the panel lists computers running Ruled Live on the network, or explains how to install it. A screen recording of pairing and use is attached: [link]. The companion is available at [companion URL].
>
> Ruled looks for computers on the local network, and so asks for Local Network permission, only once the user has agreed to that. The microphone is used only for audio notes.
>
> The audio background mode keeps a lecture recording going when the device locks.

## Privacy "nutrition label"

Recommend **Data Not Collected**. Apple defines "collect" as transmitting data off the device in a way that lets you (the developer) or your third-party partners access it beyond what's needed to service the request in real time. In Ruled's case:
- Notes, audio and images stay in the app's container.
- Live sends notes only to a computer the user owns and paired, never to you, and through no third-party SDK.
- There are no accounts, analytics, crash-reporting SDKs or ads.
- Exports go wherever the user sends them through the system share sheet.

What the user's own AI assistant does on their computer is outside the app. It's disclosed in the app (see 5.1.2(i)), not on the label. If you later add crash reporting, analytics, accounts or a hosted companion, revisit the label and the manifest's `NSPrivacyCollectedDataTypes`.

## Export compliance

Ruled uses the OS's TLS through Network.framework and CryptoKit's SHA-256 to fingerprint the companion's certificate (pinning), and nothing else. There's no proprietary or bundled cryptography. Apple's guidance is that encryption built into the operating system is typically exempt, so the key is `NO`, and App Store Connect won't ask the export questions on each upload. In the App Store Connect questionnaire, the matching answer is probably "None of the algorithms mentioned above". That wording comes from a third-party report, so confirm it in App Store Connect. The app also hashes file contents with SHA-256 to skip identical writes. Hashing isn't encryption for confidentiality, so the answer doesn't change.
