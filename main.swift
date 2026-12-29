// SnapShelf — minimal screenshot shelf for macOS.
// Hotkeys: ⌃⌘2 area capture, ⌃⌘1 full screen. Also via menu bar icon.
// Thumbnail floats bottom-left; hover it and a dark fade reveals icon controls (copy, OCR, crop, markup, link, ✕); ✕ dismisses.
// Drag the image into any window to drop the PNG. Clicking the image, Markup, or Crop
// opens a big centered in-app editor: pen, arrow, box, text, color, undo, crop.
// ponytail: capture delegates to /usr/sbin/screencapture — Apple's selection UI for free.

import Cocoa
import Carbon.HIToolbox
import ImageIO
import ServiceManagement
import Vision

private let maxThumbWidth: CGFloat = 220
private let maxThumbHeight: CGFloat = 165
private let screenMargin: CGFloat = 16
private let autoCleanupDays = 60   // captures older than this are deleted at launch and daily
private let autoCleanupInterval: TimeInterval = 24 * 60 * 60

// Newest-first list of every saved capture.
private func capturedFiles(in directory: URL = saveDir) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: directory,
                                                   includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
        .filter { $0.pathExtension.lowercased() == "png" }
        .sorted {
            let da = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let db = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return da > db
        }
}

// All captures live here — survives reboots, browsable in Finder.
private let saveDir: URL = {
    let d = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SnapShelf")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    // Owner-only, best-effort: captures and the OCR index can hold private text.
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
    return d
}()

// File identity includes nanosecond timestamps: same-name replacements and rapid edits
// invalidate background OCR even when the file size or second-level mtime is unchanged.
private func fileRevision(_ url: URL) -> String? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
}

// The pixels' identity only: opening, tagging or indexing a file changes its ctime but not
// this, so an open editor is not warned about edits that never happened.
private func contentRevision(_ url: URL) -> String? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
}

// The capture was changed by another app while its editor was open.
struct SaveConflict: Error {}

final class CaptureClipboard {
    private let pasteboard: NSPasteboard
    private var owner: URL?
    private var changeCount = -1
    var currentChangeCount: Int { pasteboard.changeCount }

    init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    func copy(_ url: URL) {
        guard let image = Self.imageWriter(for: url) else { return }
        pasteboard.clearContents()
        if pasteboard.writeObjects([image, url as NSURL]) {
            owner = url
            changeCount = pasteboard.changeCount
        } else { owner = nil }
    }

    // The file's own PNG bytes: an NSImage writer decodes the capture and pushes it as an
    // uncompressed TIFF (58MB for a 5K shot). macOS still offers TIFF to apps that ask.
    private static func imageWriter(for url: URL) -> NSPasteboardWriting? {
        guard let data = try? Data(contentsOf: url),
              data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return NSImage(contentsOf: url) }
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        return item
    }

    func refreshAfterSave(_ url: URL) {
        guard owner == url, pasteboard.changeCount == changeCount else { return }
        copy(url)
    }

    func copyText(_ text: String, from url: URL? = nil) {
        pasteboard.clearContents()
        if pasteboard.setString(text, forType: .string) {
            owner = url
            changeCount = pasteboard.changeCount
        } else { owner = nil }
    }
}

private enum CaptureFiles {
    static func destination(in directory: URL, date: Date = Date()) -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return directory.appendingPathComponent("Screenshot \(df.string(from: date)) \(UUID().uuidString).png")
    }

    static func succeeded(at url: URL, status: Int32, reason: Process.TerminationReason) -> Bool {
        status == 0 && reason == .exit && NSImage(contentsOf: url) != nil
    }

    // Asks the disk, not the URL: a listed URL caches its date, so a file replaced after the
    // listing still looked old and was deleted. Regular files only, never a folder.
    static func isStale(_ url: URL, cutoff: Date) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return TimeInterval(info.st_mtimespec.tv_sec) < cutoff.timeIntervalSince1970
    }

    static func save(_ data: Data, to url: URL) throws {
        // A deleted screenshot must not be silently resurrected by an open editor.
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        try data.write(to: url, options: .atomic)
    }
}

private enum LoginPreference {
    static let key = "startAtLogin"
    static func registerOnLaunch(defaults: UserDefaults, status: SMAppService.Status) -> Bool {
        if defaults.object(forKey: key) == nil {
            // An absent preference cannot distinguish first launch from an older
            // installation whose owner switched login off. Preserve the OS choice.
            let enabled = status == .enabled || status == .requiresApproval
            defaults.set(enabled, forKey: key)
        }
        return defaults.bool(forKey: key) && status == .notRegistered
    }
}

// Main-thread state; OCR workers return individual entries, never a stale disk snapshot.
final class CaptureIndex {
    private struct Entry: Codable { let revision: String; let text: String }
    private struct Cache: Codable { let version: Int; let entries: [String: Entry] }
    private let directory: URL
    private let indexURL: URL
    private let recognize: (URL) -> String?
    private let workerQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var entries: [String: Entry] = [:]
    private var generations: [String: Int] = [:]
    private var pending: [String: Int] = [:]
    // File revision each pending OCR is reading, so a repeat reindex for the same pixels
    // (editor save, then the thumbnail's file watcher) does not start a second OCR.
    private var pendingRevisions: [String: String] = [:]
    private var changeNotificationPending = false
    var onChange: (() -> Void)?
    var onError: ((Error) -> Void)?
    var isIndexing: Bool { !pending.isEmpty }

    init(directory: URL, recognize: @escaping (URL) -> String? = HistoryWindow.recognizeText) {
        self.directory = directory
        self.indexURL = directory.appendingPathComponent(".ocr-index.json")
        self.recognize = recognize
        if let data = try? Data(contentsOf: indexURL),
           let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 3 {
            entries = cache.entries
        }
        // Version 3 keeps line breaks, so Copy Text can reuse the entry.
        // Legacy filename-only caches cannot prove which pixels their text came from.
        // Rewrite immediately so previously removed secrets do not survive migration.
        do { try prune(); try save() }
        catch { report(error) }
    }

    func text(for url: URL) -> String? {
        guard let entry = entries[url.lastPathComponent], entry.revision == fileRevision(url) else { return nil }
        return entry.text
    }

    func indexFile(_ url: URL) {
        let name = url.lastPathComponent
        guard text(for: url) == nil, let revision = fileRevision(url) else { return }
        let generation = generations[name, default: 0]
        guard pending[name] != generation else { return }
        pending[name] = generation
        pendingRevisions[name] = revision
        notifyChange()
        let recognize = self.recognize
        workerQueue.addOperation { [weak self] in
            let text = recognize(url)
            DispatchQueue.main.async {
                guard let self, self.generations[name, default: 0] == generation else { return }
                self.pending[name] = nil
                self.pendingRevisions[name] = nil
                guard fileRevision(url) == revision else {
                    do { try self.reindex(url) }
                    catch { self.report(error) }
                    return
                }
                if let text { self.entries[name] = Entry(revision: revision, text: text) }
                do { try self.save() }
                catch { self.report(error) }
                self.notifyChange()
            }
        }
    }

    private func invalidate(_ url: URL) throws {
        let name = url.lastPathComponent
        generations[name, default: 0] += 1
        entries[name] = nil
        pending[name] = nil
        pendingRevisions[name] = nil
        notifyChange()
        try save()
    }

    func reindex(_ url: URL) throws {
        // Nothing stored to drop and OCR already reading these exact pixels: no-op.
        let name = url.lastPathComponent
        if entries[name] == nil, pending[name] != nil,
           let revision = pendingRevisions[name], revision == fileRevision(url) { return }
        try invalidate(url)
        indexFile(url)
    }

    func prune() throws {
        let names = Set(entries.keys).union(pending.keys)
        for name in names {
            let url = directory.appendingPathComponent(name)
            let revision = fileRevision(url)
            if revision == nil || (entries[name] != nil && entries[name]?.revision != revision) {
                try invalidate(url)
            }
        }
    }

    func build() {
        do { try prune() }
        catch { report(error); return }
        for url in capturedFiles(in: directory) { indexFile(url) }
    }

    private func notifyChange() {
        guard !changeNotificationPending else { return }
        changeNotificationPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.changeNotificationPending = false
            self.onChange?()
        }
    }

    private func report(_ error: Error) {
        DispatchQueue.main.async { [weak self] in
            if let onError = self?.onError { onError(error) }
            else { NSLog("SnapShelf OCR cache privacy error: %@", error.localizedDescription) }
        }
    }

    private func save() throws {
        do {
            let data = try JSONEncoder().encode(Cache(version: 3, entries: entries))
            try data.write(to: indexURL, options: .atomic)
            // OCR text is private: owner-only, best-effort (never fails the save).
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
        } catch {
            // This file is rebuildable. A failed rewrite must not leave text from the
            // previous image on disk after the edited PNG has already been saved.
            do { try FileManager.default.removeItem(at: indexURL) }
            catch let purgeError as NSError where purgeError.domain == NSCocoaErrorDomain
                && purgeError.code == NSFileNoSuchFileError { return }
            catch {
                throw NSError(domain: "SnapShelf.OCRPrivacy", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "The previous OCR cache could not be cleared. Check disk space and permissions for \(indexURL.path), then try saving again.",
                    NSUnderlyingErrorKey: error,
                ])
            }
        }
    }
}

// Decode a downsampled copy straight from disk via ImageIO. `maxPixel` bounds the longer
// side. Used everywhere a preview is drawn so the full-res bitmap (60MB for a 5K shot)
// never sits in a layer or a menu.
private func downsampledImage(at url: URL, maxPixel: CGFloat) -> NSImage? {
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel),
    ]
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return NSImage(cgImage: cg, size: .zero)
}

// Displays: capture the one under the pointer, and keep the shelf where the last capture was.
enum Displays {
    static func id(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static var underPointer: CGDirectDisplayID? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }.flatMap(id)
    }

    static var active: [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    // screencapture numbers displays from 1 = main, the same order CoreGraphics lists them.
    static func captureArguments(for display: CGDirectDisplayID?, active: [CGDirectDisplayID]) -> [String] {
        guard let display, let i = active.firstIndex(of: display), i > 0 else { return ["-m"] }
        return ["-D", String(i + 1)]
    }
}

// Hotkeys — edit here, rebuild with build.sh. id 1 = area capture, id 2 = full screen.
// Command-Control shortcuts avoid conflicts with macOS system screenshot hotkeys.
private let hotkeys: [(keyCode: Int, modifiers: Int, id: UInt32)] = [
    (kVK_ANSI_2, cmdKey | controlKey, 1),
    (kVK_ANSI_1, cmdKey | controlKey, 2),
]

// A shortcut another app already owns can't be registered. Say so on its status-menu
// item rather than failing silently; no alert at launch.
func captureMenuTitle(_ title: String, hotkeyID: UInt32, failed: Set<UInt32>) -> String {
    failed.contains(hotkeyID) ? title + " — shortcut unavailable" : title
}

// After a failed capture, explain Screen Recording only when access is actually missing,
// and at most once per interval. Access is checked only after a failure (hasAccess is
// lazy), and a capture is never blocked or skipped because of it.
enum CapturePermission {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    static let explainInterval: TimeInterval = 10 * 60

    static func shouldExplain(captureFailed: Bool, hasAccess: () -> Bool, lastShown: Date?,
                              now: Date, interval: TimeInterval = explainInterval) -> Bool {
        guard captureFailed, !hasAccess() else { return false }
        guard let lastShown else { return true }
        return now.timeIntervalSince(lastShown) >= interval
    }
}

final class ActionButton: NSButton {
    var onClick: (() -> Void)?
    var onChange: (() -> Void)?   // setSymbol swapped the icon (transient feedback started or ended)
    private(set) var symbol = ""
    private var idleSymbol = ""
    private var highlights = false   // icon buttons only: light pill under the pointer
    private var hoverArea: NSTrackingArea?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    convenience init(title: String) {
        self.init(title: title, target: nil, action: nil)
        target = self
        action = #selector(clicked)
        bezelStyle = .recessed
        showsBorderOnlyWhileMouseInside = true
        controlSize = .small
        font = .systemFont(ofSize: 11)
        sizeToFit()
    }
    // Icon-only, white on the thumbnail's dark fade. The size is fixed here, so setSymbol
    // state swaps never resize the button.
    convenience init(symbol: String, label: String) {
        self.init(title: "")
        imagePosition = .imageOnly
        isBordered = false
        showsBorderOnlyWhileMouseInside = false
        contentTintColor = .white
        wantsLayer = true
        layer?.cornerRadius = 6
        highlights = true
        idleSymbol = symbol
        setSymbol(symbol, label: label)
        setFrameSize(NSSize(width: 26, height: 22))
    }
    // Showing anything but the idle icon (✓, …, ✗) is feedback the user must be able to see;
    // the Retry icon is a standing state, not feedback.
    var isBusy: Bool { symbol != idleSymbol && symbol != "arrow.clockwise" }
    func setSymbol(_ symbol: String, label: String) {
        self.symbol = symbol
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        toolTip = label
        setAccessibilityLabel(label)
        onChange?()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard highlights else { return }
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) {
        guard highlights else { return super.mouseEntered(with: event) }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
    }
    override func mouseExited(with event: NSEvent) {
        guard highlights else { return super.mouseExited(with: event) }
        layer?.backgroundColor = nil
    }
    @objc private func clicked() { onClick?() }
    // Editor Done/Cancel: Return and Esc belong to an open text field first.
    var allowsKeyEquivalent: (() -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let allowsKeyEquivalent, !allowsKeyEquivalent() { return false }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Annotations

enum Tool: Int { case pen = 0, highlight, arrow, box, text, blur, redact, crop }

enum Annotation {
    case pen([NSPoint], NSColor)
    case highlight([NSPoint], NSColor)   // wide translucent multiply stroke
    case arrow(NSPoint, NSPoint, NSColor)
    case box(NSRect, NSColor)
    case text(String, NSPoint, NSColor, CGFloat)
    case blur(NSRect, NSImage)   // rect + prebuilt pixelated tile of that region
    case redact(NSRect)   // opaque pixels, unlike cosmetic pixelation

    func draw(lineWidth lw: CGFloat) {
        switch self {
        case .pen(let pts, let c):
            guard pts.count > 1 else { return }
            c.setStroke()
            let p = NSBezierPath()
            p.lineWidth = lw
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            p.move(to: pts[0])
            for pt in pts.dropFirst() { p.line(to: pt) }
            p.stroke()
        case .highlight(let pts, let c):
            guard pts.count > 1 else { return }
            let cgc = NSGraphicsContext.current?.cgContext
            cgc?.saveGState()
            cgc?.setBlendMode(.multiply)
            c.withAlphaComponent(0.45).setStroke()
            let p = NSBezierPath()
            p.lineWidth = lw
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            p.move(to: pts[0])
            for pt in pts.dropFirst() { p.line(to: pt) }
            p.stroke()
            cgc?.restoreGState()
        case .arrow(let a, let b, let c):
            c.setStroke()
            c.setFill()
            let p = NSBezierPath()
            p.lineWidth = lw
            p.lineCapStyle = .round
            p.move(to: a)
            p.line(to: b)
            p.stroke()
            let ang = atan2(b.y - a.y, b.x - a.x)
            let hl = lw * 4
            let p1 = NSPoint(x: b.x - hl * cos(ang - .pi / 7), y: b.y - hl * sin(ang - .pi / 7))
            let p2 = NSPoint(x: b.x - hl * cos(ang + .pi / 7), y: b.y - hl * sin(ang + .pi / 7))
            let head = NSBezierPath()
            head.move(to: b)
            head.line(to: p1)
            head.line(to: p2)
            head.close()
            head.fill()
        case .box(let r, let c):
            c.setStroke()
            let p = NSBezierPath(rect: r)
            p.lineWidth = lw
            p.stroke()
        case .text(let s, let pt, let c, let fs):
            NSAttributedString(string: s, attributes: [
                .font: NSFont.boldSystemFont(ofSize: fs),
                .foregroundColor: c,
            ]).draw(at: pt)
        case .blur(let r, let tile):
            let ctx = NSGraphicsContext.current
            let prev = ctx?.imageInterpolation ?? .default
            ctx?.imageInterpolation = .none   // hard pixel blocks, no smoothing
            tile.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
            ctx?.imageInterpolation = prev
        case .redact(let r):
            NSColor.black.setFill()
            NSBezierPath(rect: r).fill()
        }
    }

    func translated(by d: NSPoint) -> Annotation {
        func t(_ p: NSPoint) -> NSPoint { NSPoint(x: p.x + d.x, y: p.y + d.y) }
        switch self {
        case .pen(let pts, let c): return .pen(pts.map(t), c)
        case .highlight(let pts, let c): return .highlight(pts.map(t), c)
        case .arrow(let a, let b, let c): return .arrow(t(a), t(b), c)
        case .box(let r, let c): return .box(NSRect(origin: t(r.origin), size: r.size), c)
        case .text(let s, let p, let c, let f): return .text(s, t(p), c, f)
        case .blur(let r, let tile): return .blur(NSRect(origin: t(r.origin), size: r.size), tile)
        case .redact(let r): return .redact(NSRect(origin: t(r.origin), size: r.size))
        }
    }
}

// MARK: - Editor canvas: draws image + annotations, handles tool input in image coords

final class EditorCanvas: NSView {
    var image: NSImage {
        didSet {
            superview?.needsLayout = true
            needsDisplay = true
        }
    }
    struct Mark {
        let a: Annotation
        let width: CGFloat
    }
    var marks: [Mark] = [] { didSet { needsDisplay = true } }
    var searchHighlights: [NSRect] = [] { didSet { needsDisplay = true } }   // view-only, never saved
    var tool: Tool = .pen
    var color: NSColor = .systemRed
    var widthScale: CGFloat = 1   // set by the S/M/L picker
    var onTextRequest: ((NSPoint) -> Void)?   // image-point where user clicked with text tool
    private(set) var editGeneration = 0

    // One snapshot per edit. Images are shared references, so a snapshot costs almost nothing.
    private typealias State = (image: NSImage, marks: [Mark])
    private var undoStack: [State] = []
    private var redoStack: [State] = []

    private var currentPen: [NSPoint] = []
    private var dragStart: NSPoint?
    private var dragCurrent: NSPoint?

    static func strokeWidth(for image: NSImage) -> CGFloat { max(2, image.size.width / 250) }
    static func fontSize(for image: NSImage) -> CGFloat { max(14, image.size.width / 30) }

    var viewScale: CGFloat { bounds.width / max(image.size.width, 1) }
    private func toImage(_ e: NSEvent) -> NSPoint {
        let p = convert(e.locationInWindow, from: nil)
        return NSPoint(x: p.x / viewScale, y: p.y / viewScale)
    }

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("unused") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        guard image.size.width > 0 else { return }
        let t = NSAffineTransform()
        t.scale(by: viewScale)
        t.concat()
        image.draw(in: NSRect(origin: .zero, size: image.size))
        if !searchHighlights.isEmpty {
            NSColor.systemYellow.withAlphaComponent(0.45).setFill()
            for r in searchHighlights { NSBezierPath(rect: r.insetBy(dx: -3, dy: -3)).fill() }
        }
        for m in marks { m.a.draw(lineWidth: m.width) }
        let lw = Self.strokeWidth(for: image) * widthScale
        if currentPen.count > 1 {
            if tool == .highlight {
                Annotation.highlight(currentPen, color).draw(lineWidth: lw * 5)
            } else {
                Annotation.pen(currentPen, color).draw(lineWidth: lw)
            }
        }
        if let s = dragStart, let c = dragCurrent {
            let r = rect(from: s, to: c)
            switch tool {
            case .arrow: Annotation.arrow(s, c, color).draw(lineWidth: lw)
            case .box: Annotation.box(r, color).draw(lineWidth: lw)
            case .blur, .redact:
                NSColor.black.withAlphaComponent(tool == .redact ? 1 : 0.35).setFill()
                NSBezierPath(rect: r).fill()
            case .crop:
                NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
                NSBezierPath(rect: r).fill()
                NSColor.controlAccentColor.setStroke()
                let p = NSBezierPath(rect: r)
                p.lineWidth = max(1, lw / 2)
                p.setLineDash([6, 4], count: 2, phase: 0)
                p.stroke()
            default: break
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)   // commits any active text field
        let p = toImage(event)
        switch tool {
        case .text: onTextRequest?(p)
        case .pen, .highlight: currentPen = [p]
        default: dragStart = p; dragCurrent = p
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = toImage(event)
        if tool == .pen || tool == .highlight { currentPen.append(p) } else { dragCurrent = p }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { currentPen = []; dragStart = nil; dragCurrent = nil; needsDisplay = true }
        let p = toImage(event)
        switch tool {
        case .pen:
            if currentPen.count > 1 { addMark(.pen(currentPen, color)) }
        case .highlight:
            if currentPen.count > 1 { addMark(.highlight(currentPen, color)) }
        case .arrow:
            if let s = dragStart, hypot(p.x - s.x, p.y - s.y) * viewScale > 6 {
                addMark(.arrow(s, p, color))
            }
        case .box:
            if let s = dragStart {
                let r = rect(from: s, to: p)
                if r.width * viewScale > 6, r.height * viewScale > 6 { addMark(.box(r, color)) }
            }
        case .blur:
            if let s = dragStart {
                let r = rect(from: s, to: p).intersection(NSRect(origin: .zero, size: image.size))
                if r.width * viewScale > 6, r.height * viewScale > 6, let tile = pixelTile(for: r) {
                    addMark(.blur(r, tile))
                }
            }
        case .redact:
            if let s = dragStart {
                let r = rect(from: s, to: p).intersection(NSRect(origin: .zero, size: image.size))
                if r.width * viewScale > 6, r.height * viewScale > 6 { addMark(.redact(r)) }
            }
        case .crop:
            if let s = dragStart {
                let r = rect(from: s, to: p)
                if r.width * viewScale > 8, r.height * viewScale > 8 { applyCrop(imageRect: r) }
            }
        case .text: break
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            event.modifierFlags.contains(.shift) ? redo() : undo()
            return
        }
        super.keyDown(with: event)
    }

    // Something applied that a save would keep. Undoing back to the original is clean again.
    var hasEdits: Bool { !undoStack.isEmpty }

    private func willEdit() {
        editGeneration += 1
        searchHighlights = []
        undoStack.append((image, marks))
        redoStack = []
    }

    func addMark(_ a: Annotation) {
        willEdit()
        var w = Self.strokeWidth(for: image) * widthScale
        if case .highlight = a { w *= 5 }
        marks.append(Mark(a: a, width: w))
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append((image, marks))
        restore(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append((image, marks))
        restore(next)
    }

    private func restore(_ state: State) {
        editGeneration += 1
        searchHighlights = []
        image = state.image
        marks = state.marks
    }

    private func applyCrop(imageRect r: NSRect) {
        let r = r.intersection(NSRect(origin: .zero, size: image.size)).integral
        guard !r.isEmpty else { return }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let s = CGFloat(cg.width) / max(image.size.width, 1)
        let px = CGRect(x: r.minX * s, y: (image.size.height - r.maxY) * s,
                        width: r.width * s, height: r.height * s).integral
        guard px.width > 2, px.height > 2, let cropped = cg.cropping(to: px) else { return }
        willEdit()
        image = NSImage(cgImage: cropped, size: NSSize(width: px.width / s, height: px.height / s))
        let d = NSPoint(x: -r.minX, y: -r.minY)
        marks = marks.map { Mark(a: $0.a.translated(by: d), width: $0.width) }
    }

    private func rect(from a: NSPoint, to b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    // Downscale the region to ~12pt blocks; drawn back up with interpolation off = pixelate.
    private func pixelTile(for r: NSRect) -> NSImage? {
        // Sample visible edits as well as the original image. Sampling the original
        // could bring a secret back when Blur is applied over an existing redaction.
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let s = CGFloat(cg.width) / max(image.size.width, 1)
        let px = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s).integral
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard px.width > 1, px.height > 1, let region = render(cg, pixels: px) else { return nil }
        let w = max(Int(r.width / 12), 2)
        let h = max(Int(CGFloat(w) * r.height / max(r.width, 1)), 2)
        guard let ctx = Self.bitmapContext(width: w, height: h, like: cg) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(region, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: w, height: h)) }
    }

    // Render image + annotations at full pixel resolution.
    func renderPNG() -> Data? { renderBitmap()?.representation(using: .png, properties: [:]) }

    func renderBitmap() -> NSBitmapImageRep? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let out = render(cg, pixels: CGRect(x: 0, y: 0, width: cg.width, height: cg.height)) else { return nil }
        let rep = NSBitmapImageRep(cgImage: out)
        rep.size = image.size   // keeps the Retina resolution in the PNG
        return rep
    }

    // Same colour space as the capture: a generic RGB bitmap dulled Display P3 reds and greens.
    private static func bitmapContext(width: Int, height: Int, like cg: CGImage) -> CGContext? {
        func make(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        if let space = cg.colorSpace, space.model == .rgb, let ctx = make(space) { return ctx }
        return CGColorSpace(name: CGColorSpace.sRGB).flatMap(make)
    }

    // Image + annotations inside `pixels` (bottom-left origin).
    private func render(_ cg: CGImage, pixels: CGRect) -> CGImage? {
        guard let ctx = Self.bitmapContext(width: Int(pixels.width), height: Int(pixels.height), like: cg) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ctx.translateBy(x: -pixels.minX, y: -pixels.minY)
        ctx.scaleBy(x: CGFloat(cg.width) / max(image.size.width, 1),
                    y: CGFloat(cg.height) / max(image.size.height, 1))
        image.draw(in: NSRect(origin: .zero, size: image.size))
        for m in marks { m.a.draw(lineWidth: m.width) }
        return ctx.makeImage()
    }
}

// MARK: - Editor window: centered, big, toolbar of tools + Done/Cancel

final class EditorController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    let window: NSWindow
    private let canvas: EditorCanvas
    private let toolPicker: NSSegmentedControl
    private let widthPicker = NSSegmentedControl(labels: ["S", "M", "L"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let colorWell = NSColorWell()
    private let onSave: (Data) throws -> Void
    private var activeField: NSTextField?
    private var pendingTextPoint = NSPoint.zero
    // The highlighter keeps its own colour, so going back to the pen is not suddenly yellow.
    private var inkColor = NSColor.systemRed
    private var highlightColor = NSColor.systemYellow
    var onClosed: (() -> Void)?
    var onSaveError: ((Error) -> Void)?
    // Another app changed the file since this editor opened. nil shows the sheet.
    enum ConflictChoice { case saveCopy, replace, keepEditing }
    var resolveConflict: ((@escaping (ConflictChoice) -> Void) -> Void)?
    var onSaveCopy: ((Data) throws -> Void)?
    var onReplace: ((Data) throws -> Void)?
    // Asked before closing with unsaved edits; call the handler with true to discard.
    // nil shows the "Discard changes?" sheet. Tests inject the answer, like onSaveError.
    var confirmDiscard: ((@escaping (Bool) -> Void) -> Void)?
    var editGeneration: Int { canvas.editGeneration }
    // A mark or crop is applied, or the open text field has typed text in it.
    var hasUnsavedChanges: Bool { canvas.hasEdits || !(activeField?.stringValue.isEmpty ?? true) }

    init(image: NSImage, tool: Tool, onSave: @escaping (Data) throws -> Void) {
        self.onSave = onSave
        canvas = EditorCanvas(image: image)
        canvas.tool = tool
        toolPicker = NSSegmentedControl(labels: ["Pen", "Highlight", "Arrow", "Box", "Text", "Blur", "Redact", "Crop"],
                                        trackingMode: .selectOne, target: nil, action: nil)
        toolPicker.selectedSegment = tool.rawValue

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let barH: CGFloat = 48
        let avail = NSSize(width: screen.width * 0.8, height: screen.height * 0.85 - barH)
        let s = min(avail.width / max(image.size.width, 1), avail.height / max(image.size.height, 1))
        let content = NSSize(width: max(image.size.width * s, 480),
                             height: image.size.height * s + barH)

        window = NSWindow(contentRect: NSRect(origin: .zero, size: content),
                          styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        super.init()

        window.title = "Edit Screenshot"
        window.isReleasedWhenClosed = false
        window.delegate = self

        toolPicker.target = self
        toolPicker.action = #selector(toolChanged)
        widthPicker.selectedSegment = 1
        widthPicker.target = self
        widthPicker.action = #selector(widthChanged)
        colorWell.color = canvas.color
        colorWell.target = self
        colorWell.action = #selector(colorChanged)

        let undoBtn = ActionButton(title: "Undo")
        undoBtn.bezelStyle = .rounded
        undoBtn.showsBorderOnlyWhileMouseInside = false
        undoBtn.onClick = { [weak self] in self?.canvas.undo() }
        undoBtn.sizeToFit()

        let redoBtn = ActionButton(title: "Redo")
        redoBtn.bezelStyle = .rounded
        redoBtn.showsBorderOnlyWhileMouseInside = false
        redoBtn.onClick = { [weak self] in self?.canvas.redo() }
        redoBtn.sizeToFit()

        let cancelBtn = ActionButton(title: "Cancel")
        cancelBtn.bezelStyle = .rounded
        cancelBtn.showsBorderOnlyWhileMouseInside = false
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.onClick = { [weak self] in self?.requestClose() }
        cancelBtn.allowsKeyEquivalent = { [weak self] in self?.activeField == nil }
        cancelBtn.sizeToFit()

        let doneBtn = ActionButton(title: "Done")
        doneBtn.bezelStyle = .rounded
        doneBtn.showsBorderOnlyWhileMouseInside = false
        doneBtn.keyEquivalent = "\r"
        doneBtn.onClick = { [weak self] in self?.saveAndClose() }
        doneBtn.allowsKeyEquivalent = { [weak self] in self?.activeField == nil }
        doneBtn.sizeToFit()

        let container = EditorContainer(canvas: canvas, barHeight: barH,
                                        barItems: [toolPicker, widthPicker, colorWell, undoBtn, redoBtn],
                                        rightItems: [cancelBtn, doneBtn])
        window.contentView = container
        window.initialFirstResponder = canvas

        // Never narrower than the toolbar: a narrow capture used to open a 480pt window
        // with Undo past the right edge and Cancel/Done drawn over the S/M/L picker.
        let barMin = 12 + toolPicker.frame.width + 10 + widthPicker.frame.width + 10 + 44 + 10
            + undoBtn.frame.width + 10 + redoBtn.frame.width + 10 + 24 + cancelBtn.frame.width + 8 + doneBtn.frame.width + 12
        if content.width < barMin {
            window.setContentSize(NSSize(width: barMin, height: content.height))
        }
        window.minSize = NSSize(width: barMin, height: barH + 160)

        canvas.onTextRequest = { [weak self] p in self?.beginText(at: p) }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window.close() }

    func showSearchHighlights(_ rects: [NSRect], query: String) {
        canvas.searchHighlights = rects
        window.title = rects.isEmpty
            ? "No matches for “\(query)”"
            : "\(rects.count) match\(rects.count == 1 ? "" : "es") for “\(query)”"
    }

    // Cancel button (and Esc): same path as the red close button.
    private func requestClose() {
        if windowShouldClose(window) { window.close() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasUnsavedChanges else { return true }
        let decide: (Bool) -> Void = { [weak self] discard in
            guard discard, let self else { return }
            self.discardActiveField()
            self.window.close()
        }
        if let confirmDiscard {
            confirmDiscard(decide)
        } else if window.attachedSheet == nil {
            let alert = NSAlert()
            alert.messageText = "Discard changes?"
            alert.informativeText = "Your edits to this screenshot have not been saved."
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { decide($0 == .alertFirstButtonReturn) }
        }
        return false
    }

    private func saveAndClose() {
        commitActiveField()
        // Nothing changed: close without re-encoding or rewriting the file.
        guard canvas.hasEdits else { window.close(); return }
        save(with: onSave)
    }

    private func askAboutConflict() {
        let decide: (ConflictChoice) -> Void = { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .saveCopy: if let onSaveCopy = self.onSaveCopy { self.save(with: onSaveCopy) }
            case .replace: if let onReplace = self.onReplace { self.save(with: onReplace) }
            case .keepEditing: break
            }
        }
        if let resolveConflict { resolveConflict(decide); return }
        let alert = NSAlert()
        alert.messageText = "This screenshot was changed in another app"
        alert.informativeText = "Saving here would replace that newer version."
        alert.addButton(withTitle: "Save as New Capture")
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { answer in
            // After the sheet is gone, so a failed save can present its own.
            DispatchQueue.main.async {
                decide(answer == .alertFirstButtonReturn ? .saveCopy
                       : answer == .alertSecondButtonReturn ? .replace : .keepEditing)
            }
        }
    }

    private func save(with write: (Data) throws -> Void) {
        do {
            guard let data = canvas.renderPNG() else { throw CocoaError(.fileWriteUnknown) }
            try write(data)
            window.close()
        } catch is SaveConflict {
            askAboutConflict()
        } catch {
            if let onSaveError { onSaveError(error); return }
            let alert = NSAlert()
            alert.messageText = "Screenshot could not be saved"
            alert.informativeText = "Your edits are still open. \(error.localizedDescription)"
            alert.beginSheetModal(for: window)
        }
    }

    @objc private func toolChanged() {
        commitActiveField()
        canvas.tool = Tool(rawValue: toolPicker.selectedSegment) ?? .pen
        canvas.color = canvas.tool == .highlight ? highlightColor : inkColor
        colorWell.color = canvas.color
        window.makeFirstResponder(canvas)
    }

    @objc private func widthChanged() {
        canvas.widthScale = [0.6, 1, 2][max(widthPicker.selectedSegment, 0)]
    }

    @objc private func colorChanged() {
        canvas.color = colorWell.color
        activeField?.textColor = canvas.color
        if canvas.tool == .highlight { highlightColor = canvas.color } else { inkColor = canvas.color }
    }

    // MARK: Text tool — overlay field, committed into an annotation

    private func beginText(at imagePoint: NSPoint) {
        commitActiveField()
        pendingTextPoint = imagePoint
        let fs = EditorCanvas.fontSize(for: canvas.image) * canvas.viewScale
        let field = NSTextField(frame: NSRect(x: imagePoint.x * canvas.viewScale,
                                              y: imagePoint.y * canvas.viewScale,
                                              width: max(canvas.bounds.width - imagePoint.x * canvas.viewScale, 120),
                                              height: fs + 10))
        field.font = .boldSystemFont(ofSize: fs)
        field.textColor = canvas.color
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .exterior
        field.delegate = self
        canvas.addSubview(field)
        activeField = field
        window.makeFirstResponder(field)
    }

    func controlTextDidEndEditing(_ obj: Notification) { commitActiveField() }

    // In the text field, Return commits the annotation and Esc drops it. Neither closes
    // the editor; with no field open they keep meaning Done and Cancel.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === activeField else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            commitActiveField()
        case #selector(NSResponder.cancelOperation(_:)):
            discardActiveField()
        default:
            return false
        }
        window.makeFirstResponder(canvas)
        return true
    }

    private func commitActiveField() {
        guard let field = activeField else { return }
        activeField = nil
        let text = field.stringValue
        field.removeFromSuperview()
        guard !text.isEmpty else { return }
        canvas.addMark(.text(text, pendingTextPoint, canvas.color,
                             EditorCanvas.fontSize(for: canvas.image)))
    }

    // Drop the open text field without turning it into an annotation.
    private func discardActiveField() {
        guard let field = activeField else { return }
        activeField = nil   // first, so the end-editing callback has nothing to commit
        field.removeFromSuperview()
    }

    func windowWillClose(_ notification: Notification) {
        activeField?.removeFromSuperview()
        activeField = nil
        NSColorPanel.shared.close()
        onClosed?()
    }
}

// Lays out the toolbar row on top and keeps the canvas aspect-fit centered below.
final class EditorContainer: NSView {
    private let canvas: EditorCanvas
    private let barHeight: CGFloat
    private let barItems: [NSView]
    private let rightItems: [NSView]

    init(canvas: EditorCanvas, barHeight: CGFloat, barItems: [NSView], rightItems: [NSView]) {
        self.canvas = canvas
        self.barHeight = barHeight
        self.barItems = barItems
        self.rightItems = rightItems
        super.init(frame: .zero)
        addSubview(canvas)
        (barItems + rightItems).forEach { addSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError("unused") }

    override func layout() {
        super.layout()
        let barY = bounds.height - barHeight
        var x: CGFloat = 12
        for item in barItems {
            var f = item.frame
            if item is NSColorWell { f.size = NSSize(width: 44, height: 24) }
            f.origin = NSPoint(x: x, y: barY + (barHeight - f.height) / 2)
            item.frame = f
            x += f.width + 10
        }
        var rx = bounds.width - 12
        for item in rightItems.reversed() {
            var f = item.frame
            f.origin = NSPoint(x: rx - f.width, y: barY + (barHeight - f.height) / 2)
            item.frame = f
            rx -= f.width + 8
        }

        let img = canvas.image.size
        let avail = NSRect(x: 0, y: 0, width: bounds.width, height: barY).insetBy(dx: 12, dy: 12)
        guard img.width > 0, img.height > 0, avail.width > 0, avail.height > 0 else { return }
        let s = min(avail.width / img.width, avail.height / img.height)
        let size = NSSize(width: img.width * s, height: img.height * s)
        canvas.frame = NSRect(x: avail.minX + (avail.width - size.width) / 2,
                              y: avail.minY + (avail.height - size.height) / 2,
                              width: size.width, height: size.height)
    }
}

// MARK: - Thumbnail image view: drag out, click to dismiss

final class ThumbView: NSView, NSDraggingSource {
    // Downsampled preview only — the full-res capture stays on disk.
    var preview: NSImage { didSet { layer?.contents = preview } }
    let fileURL: URL
    var onClick: (() -> Void)?
    private var downPoint = NSPoint.zero
    private var dragging = false

    init(preview: NSImage, fileURL: URL) {
        self.preview = preview
        self.fileURL = fileURL
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contents = preview
        // Aspect-fit, not fill: a narrow capture sits centered in a panel that is
        // as wide as the toolbar needs, instead of being cropped to fill it.
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
    required init?(coder: NSCoder) { fatalError("unused") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        downPoint = event.locationInWindow
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        let p = event.locationInWindow
        guard !dragging, hypot(p.x - downPoint.x, p.y - downPoint.y) > 4 else { return }
        dragging = true
        // ponytail: drag payload is the file URL only — covers Finder, Slack, browsers,
        // mail, chat. Add an NSImage writer too if some app refuses file drops.
        let item = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        item.setDraggingFrame(bounds, contents: preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if !dragging { onClick?() }   // click (no drag) opens the editor
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

// MARK: - Hover controls: dark fade over the top of the thumbnail, icons on it

// Card root: reports the pointer entering/leaving it. .activeAlways because the app is never active.
final class HoverContainer: NSView {
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

final class HoverBar: NSView {
    static let fadeHeight: CGFloat = 58   // gradient band at the top of the card
    static let rowHeight: CGFloat = 30    // the icon row sits in the top of the band
    static var fadeDuration: TimeInterval = 0.15
    private(set) var shown = false

    init() {
        super.init(frame: .zero)
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError("unused") }

    func setShown(_ on: Bool) {
        shown = on
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            animator().alphaValue = on ? 1 : 0
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let black = NSColor.black
        NSGradient(colorsAndLocations: (black.withAlphaComponent(0.82), 0), (black.withAlphaComponent(0.55), 0.5),
                   (black.withAlphaComponent(0), 1))?.draw(in: bounds, angle: -90)
    }

    // Only the buttons take clicks, and only while shown: everything else in the fade falls
    // through to the image (click → editor, drag → file), and an invisible button never fires.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard shown else { return nil }
        let local = convert(point, from: superview)
        return subviews.lazy.compactMap { $0.hitTest(local) }.first
    }
}

// MARK: - One pinned screenshot: panel + image + hover controls + file watcher

final class ShelfItem: NSObject {
    let panel: NSPanel
    let url: URL
    var onClosed: ((ShelfItem) -> Void)?
    var onSaved: ((URL) -> Void)?   // editor wrote a new version of the file
    var onEdit: ((URL, Tool) -> Void)?
    var onTrash: ((ShelfItem) -> Void)?
    var onLayoutChanged: (() -> Void)?
    var indexedText: ((URL) -> String?)?   // text already read for search, if current
    var isOverflow = false   // no room on the shelf; the next capture closes it
    // Hidden while its editor is open — no mouseExited arrives, so drop the hover state here
    // or the controls would still be up when the thumbnail returns.
    var isEditing = false { didSet { if isEditing { setHover(false) } } }
    private let clipboard: CaptureClipboard

    // Only the point size is kept; the pixels live on disk and in the downsampled preview.
    private var imageSize: NSSize
    private let thumbView: ThumbView
    private let bar = HoverBar()
    private var hovering = false
    private let copyBtn = ActionButton(symbol: "doc.on.doc", label: "Copy")
    private let ocrBtn = ActionButton(symbol: "text.viewfinder", label: "Copy Text (OCR)")
    private let cropBtn = ActionButton(symbol: "crop", label: "Crop")
    private let markupBtn = ActionButton(symbol: "pencil.tip.crop.circle", label: "Markup")
    private let linkBtn = ActionButton(symbol: "link", label: "Share Link (72h)")
    private let closeBtn = ActionButton(symbol: "xmark", label: "Close")
    private var watcher: DispatchSourceFileSystemObject?
    private var closed = false
    private var visibleFrame: NSRect
    // Share Link is two-step: the first click arms, a second click within linkArmSeconds uploads.
    static let armedLinkSymbol = "arrow.up.circle.fill"
    static let uncopiedLinkSymbol = "doc.on.clipboard"
    static var linkArmSeconds: TimeInterval = 4
    // Bumped on every link-button state change, so a stale delayed reset never reverts a newer state.
    private var linkGeneration = 0
    private var uploadTask: URLSessionTask?
    private var uploadRevision: String?
    private var uncopiedLink: String?   // uploaded, but the clipboard had moved on
    var isSharing: Bool { uploadTask != nil || uncopiedLink != nil }
    lazy var uploadLink: () -> Void = { [weak self] in self?.shareLink() }

    static func thumbSize(for imageSize: NSSize, maximum: NSSize = NSSize(width: maxThumbWidth, height: maxThumbHeight)) -> NSSize {
        let scale = min(1, maximum.width / max(imageSize.width, 1), maximum.height / max(imageSize.height, 1))
        return NSSize(width: max(imageSize.width * scale, 60),
                      height: max(imageSize.height * scale, 40))
    }

    // The newest suffix that fits remains visible; overflow remains in History/Recent.
    static func frames(for sizes: [NSSize], in visibleFrame: NSRect) -> [NSRect?] {
        let area = visibleFrame.insetBy(dx: screenMargin, dy: screenMargin)
        var result = [NSRect?](repeating: nil, count: sizes.count)
        var used: CGFloat = 0
        var first = sizes.count
        for i in sizes.indices.reversed() {
            let extra = sizes[i].height + (first == sizes.count ? 0 : 8)
            guard sizes[i].width <= area.width, used + extra <= area.height else { break }
            used += extra
            first = i
        }
        var y = area.minY
        for i in first..<sizes.count {
            result[i] = NSRect(origin: NSPoint(x: area.minX, y: y), size: sizes[i])
            y += sizes[i].height + 8
        }
        return result
    }

    // Retina-sharp at thumb size, nothing bigger. Falls back to the full image only if
    // ImageIO can't read the file (then it's the old behavior, not a blank thumb).
    private static func preview(for url: URL, imageSize: NSSize, fallback: NSImage) -> NSImage {
        preparePreview(for: url, imageSize: imageSize, scale: previewScale) ?? fallback
    }

    // Sharp on whichever display the shelf ends up on.
    static var previewScale: CGFloat { NSScreen.screens.map(\.backingScaleFactor).max() ?? 2 }

    // Safe off the main thread: a new capture is decoded before the main thread hears of it.
    static func preparePreview(for url: URL, imageSize: NSSize, scale: CGFloat) -> NSImage? {
        let size = thumbSize(for: imageSize)
        return downsampledImage(at: url, maxPixel: max(size.width, size.height) * scale)
    }

    init(url: URL, image: NSImage, origin: NSPoint, clipboard: CaptureClipboard = CaptureClipboard(), preview: NSImage? = nil) {
        self.url = url
        self.clipboard = clipboard
        self.visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        self.imageSize = image.size
        self.thumbView = ThumbView(preview: preview ?? ShelfItem.preview(for: url, imageSize: image.size, fallback: image),
                                   fileURL: url)

        let size = ShelfItem.thumbSize(for: image.size)
        panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()

        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = HoverContainer(frame: NSRect(origin: .zero, size: size))
        container.wantsLayer = true
        container.layer?.cornerRadius = 12
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 0.5
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.5).cgColor
        container.onHover = { [weak self] in self?.setHover($0) }
        let menu = NSMenu()
        menu.addItem(withTitle: "Move to Trash", action: #selector(trashClicked), keyEquivalent: "").target = self
        container.menu = menu   // right-click anywhere on the thumbnail

        thumbView.onClick = { [weak self] in self?.openEditor(tool: .pen) }
        copyBtn.onClick = { [weak self] in self?.copyToClipboard() }
        ocrBtn.onClick = { [weak self] in self?.runOCR() }
        cropBtn.onClick = { [weak self] in self?.openEditor(tool: .crop) }
        markupBtn.onClick = { [weak self] in self?.openEditor(tool: .pen) }
        linkBtn.onClick = { [weak self] in self?.linkClicked() }
        closeBtn.onClick = { [weak self] in self?.close() }

        container.addSubview(thumbView)
        buttons.forEach {
            $0.onChange = { [weak self] in self?.updateBar() }
            bar.addSubview($0)
        }
        container.addSubview(bar)
        panel.contentView = container

        layout()
        startWatching()
    }

    private var buttons: [ActionButton] { [copyBtn, ocrBtn, cropBtn, markupBtn, linkBtn, closeBtn] }

    // The controls fade in while the pointer is over the card and out when it leaves, but stay
    // up while any button shows feedback (✓, …, ✗) so the result is never missed.
    private func setHover(_ on: Bool) {
        hovering = on
        updateBar()
    }

    private func updateBar() {
        let show = hovering || buttons.contains(where: \.isBusy)
        if show != bar.shown { bar.setShown(show) }
    }

    // The icon row's natural width. The panel never goes narrower, so a narrow capture
    // can't push the link/✕ icons off the edge (✕ used to land on top of Crop).
    private var barMinWidth: CGFloat {
        let left = [copyBtn, ocrBtn, cropBtn, markupBtn, linkBtn].reduce(CGFloat(6)) { $0 + $1.frame.width + 4 }
        return left + 4 + closeBtn.frame.width + 6
    }

    private func layout() {
        let maximum = NSSize(width: min(maxThumbWidth, max(60, visibleFrame.width - 2 * screenMargin)),
                             height: min(maxThumbHeight, max(40, visibleFrame.height - 2 * screenMargin)))
        let fit = ShelfItem.thumbSize(for: imageSize, maximum: maximum)
        let size = NSSize(width: max(fit.width, barMinWidth), height: fit.height)
        var frame = panel.frame
        frame.size = size
        panel.setFrame(frame, display: true)   // origin fixed → stays anchored bottom-left

        let card = panel.frame.size   // AppKit may round the frame up to whole points
        thumbView.frame = NSRect(origin: .zero, size: card)
        let fade = min(HoverBar.fadeHeight, card.height)
        bar.frame = NSRect(x: 0, y: card.height - fade, width: card.width, height: fade)

        let rowY = fade - HoverBar.rowHeight
        var x: CGFloat = 6
        for btn in [copyBtn, ocrBtn, cropBtn, markupBtn, linkBtn] {
            btn.frame.origin = NSPoint(x: x, y: rowY + (HoverBar.rowHeight - btn.frame.height) / 2)
            x += btn.frame.width + 4
        }
        closeBtn.frame.origin = NSPoint(x: card.width - closeBtn.frame.width - 6,
                                        y: rowY + (HoverBar.rowHeight - closeBtn.frame.height) / 2)
        onLayoutChanged?()
    }

    func fit(to frame: NSRect) { visibleFrame = frame; layout() }

    // MARK: Actions

    private func copyToClipboard() {
        clipboard.copy(url)
        copyBtn.setSymbol("checkmark", label: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.copyBtn.setSymbol("doc.on.doc", label: "Copy")
        }
    }

    // On-device text recognition → clipboard.
    // Every capture is already read for search, so this is usually instant.
    private func runOCR() {
        guard ocrBtn.symbol != "ellipsis" else { return }   // already reading
        if let text = indexedText?(url) {
            if !text.isEmpty { clipboard.copyText(text, from: url) }
            showOCRResult(found: !text.isEmpty)
            return
        }
        ocrBtn.setSymbol("ellipsis", label: "Working…")
        let u = url
        let revision = fileRevision(u)
        let clipboardCount = clipboard.currentChangeCount
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let text = HistoryWindow.recognizeText(in: u) ?? ""
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                guard revision != nil, fileRevision(u) == revision else {
                    self.ocrBtn.setSymbol("arrow.clockwise", label: "Retry OCR")
                    return
                }
                guard text.isEmpty || self.clipboard.currentChangeCount == clipboardCount else {
                    self.ocrBtn.setSymbol("arrow.clockwise", label: "Retry OCR")
                    return
                }
                if !text.isEmpty { self.clipboard.copyText(text, from: u) }
                self.showOCRResult(found: !text.isEmpty)
            }
        }
    }

    private func showOCRResult(found: Bool) {
        ocrBtn.setSymbol(found ? "checkmark" : "text.badge.xmark", label: found ? "Copied" : "No text found")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.ocrBtn.symbol != "ellipsis" else { return }
            self.ocrBtn.setSymbol("text.viewfinder", label: "Copy Text (OCR)")
        }
    }

    // Upload to litterbox (catbox.moe's temp host, no account needed) and copy the URL.
    // The upload is public, so one stray click must not send it: arm first, upload on the second.
    private func linkClicked() {
        if let link = uncopiedLink {
            uncopiedLink = nil
            guard contentRevision(url) == uploadRevision else {   // the link shows older pixels
                showLinkResult("exclamationmark.triangle", label: "File changed since upload — link not copied")
                return
            }
            clipboard.copyText(link)
            showLinkResult("checkmark", label: "Link copied")
            return
        }
        if linkBtn.symbol == ShelfItem.armedLinkSymbol {
            linkGeneration += 1
            uploadLink()
            return
        }
        guard linkBtn.symbol != "ellipsis" else { return }   // an upload is already in flight
        linkGeneration += 1
        let generation = linkGeneration
        linkBtn.setSymbol(ShelfItem.armedLinkSymbol, label: "Click again to upload a public link")
        DispatchQueue.main.asyncAfter(deadline: .now() + ShelfItem.linkArmSeconds) { [weak self] in
            guard let self, self.linkGeneration == generation,
                  self.linkBtn.symbol == ShelfItem.armedLinkSymbol else { return }
            self.linkBtn.setSymbol("link", label: "Share Link (72h)")
        }
    }

    private func showLinkResult(_ symbol: String, label: String) {
        linkGeneration += 1
        let generation = linkGeneration
        linkBtn.setSymbol(symbol, label: label)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.linkGeneration == generation else { return }
            self.linkBtn.setSymbol("link", label: "Share Link (72h)")
        }
    }

    // nil link/status = the upload failed. Only an unchanged file and clipboard get the link copied.
    static func shareResult(link: String?, status: Int?, fileUnchanged: Bool,
                            clipboardUnchanged: Bool) -> (copy: Bool, symbol: String, label: String) {
        guard let link, link.hasPrefix("http"), status == 200 else {
            return (false, "exclamationmark.triangle", "Upload failed")
        }
        guard fileUnchanged else {
            return (false, "exclamationmark.triangle", "File changed during upload — link not copied")
        }
        guard clipboardUnchanged else { return (false, uncopiedLinkSymbol, "Uploaded — click to copy the link") }
        return (true, "checkmark", "Link copied")
    }

    // Anyone with the link can view it, so redact secrets first; expires after 72 hours.
    private func shareLink() {
        linkBtn.setSymbol("ellipsis", label: "Working…")
        let revision = contentRevision(url)
        guard let fileData = try? Data(contentsOf: url), revision != nil, contentRevision(url) == revision else {
            showLinkResult("exclamationmark.triangle", label: "Upload failed")
            return
        }
        let clipboardCount = clipboard.currentChangeCount
        var req = URLRequest(url: URL(string: "https://litterbox.catbox.moe/resources/internals/api.php")!)
        req.httpMethod = "POST"
        let boundary = "snapshelf-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        req.setValue("SnapShelf/\(version)", forHTTPHeaderField: "User-Agent")
        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"reqtype\"\r\n\r\nfileupload\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"time\"\r\n\r\n72h\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"fileToUpload\"; filename=\"\(url.lastPathComponent)\"\r\nContent-Type: image/png\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        let task = URLSession.shared.uploadTask(with: req, from: body) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.uploadTask = nil
                let link = data.flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let result = ShelfItem.shareResult(
                    link: link, status: (response as? HTTPURLResponse)?.statusCode,
                    fileUnchanged: contentRevision(self.url) == revision,
                    clipboardUnchanged: self.clipboard.currentChangeCount == clipboardCount)
                if result.copy, let link { self.clipboard.copyText(link) }
                self.finishShare(result, link: link)
            }
        }
        uploadRevision = revision
        uploadTask = task
        task.resume()
    }

    private func finishShare(_ result: (copy: Bool, symbol: String, label: String), link: String?) {
        if result.symbol == ShelfItem.uncopiedLinkSymbol {   // stays up until clicked
            uncopiedLink = link
            linkGeneration += 1
            linkBtn.setSymbol(result.symbol, label: result.label)
        } else { showLinkResult(result.symbol, label: result.label) }
    }

    @objc private func trashClicked() { onTrash?(self) }

    private func openEditor(tool: Tool) {
        onEdit?(url, tool)
    }

    func close() {
        guard !closed else { return }
        closed = true
        uploadTask?.cancel()   // closing the thumbnail stops the share
        watcher?.cancel()
        watcher = nil
        panel.orderOut(nil)
        onClosed?(self)
    }

    deinit { watcher?.cancel() }

    // MARK: File watcher — editor saves land back on the thumbnail

    private func startWatching() {
        guard !closed, watcher == nil else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, !self.closed, let w = self.watcher else { return }
            let flags = w.data
            // Atomic saves replace the file: re-arm the watch on the new inode.
            if flags.contains(.delete) || flags.contains(.rename) {
                w.cancel()
                self.watcher = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, !self.closed else { return }
                    self.reloadFromDisk()
                    self.startWatching()
                }
            } else {
                self.reloadFromDisk()
            }
        }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        watcher = src
    }

    func reloadFromDisk() {
        guard !closed else { return }
        guard let img = NSImage(contentsOf: url) else {
            onSaved?(url)
            if !FileManager.default.fileExists(atPath: url.path) { close() }
            return
        }
        // The pixels the user agreed to share are gone: disarm, and stop sending the old ones.
        if linkBtn.symbol == ShelfItem.armedLinkSymbol { linkBtn.setSymbol("link", label: "Share Link (72h)") }
        if contentRevision(url) != uploadRevision {
            uploadTask?.cancel()
            if uncopiedLink != nil {   // never hand out the version from before a redaction
                uncopiedLink = nil
                linkGeneration += 1
                linkBtn.setSymbol("link", label: "Share Link (72h)")
            }
        }
        imageSize = img.size
        thumbView.preview = ShelfItem.preview(for: url, imageSize: img.size, fallback: img)
        layout()
        onSaved?(url)
    }
}

// MARK: - History window: searchable grid of every capture

final class HistoryCell: NSView, NSDraggingSource {
    let url: URL
    let revision: String?
    var onPin: ((URL) -> Void)?
    private var downPoint = NSPoint.zero
    private var dragging = false

    init(url: URL) {
        self.url = url
        self.revision = fileRevision(url)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
        toolTip = url.deletingPathExtension().lastPathComponent
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let img = downsampledImage(at: url, maxPixel: 400) else { return }
            DispatchQueue.main.async { self?.layer?.contents = img }
        }
    }
    required init?(coder: NSCoder) { fatalError("unused") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        downPoint = event.locationInWindow
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        let p = event.locationInWindow
        guard !dragging, hypot(p.x - downPoint.x, p.y - downPoint.y) > 4 else { return }
        dragging = true
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: layer?.contents)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if !dragging { onPin?(url) }
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

final class HistoryGrid: NSView {
    var onPin: ((URL) -> Void)?
    private let cellSize = NSSize(width: 168, height: 116)
    private let gap: CGFloat = 10

    override var isFlipped: Bool { true }   // newest capture top-left

    func show(urls: [URL]) {
        let existing = Dictionary(uniqueKeysWithValues: subviews.compactMap { view -> (URL, HistoryCell)? in
            guard let cell = view as? HistoryCell else { return nil }
            return (cell.url, cell)
        })
        subviews = urls.map { u -> NSView in
            if let cell = existing[u], cell.revision == fileRevision(u) { return cell }
            let c = HistoryCell(url: u)
            c.onPin = { [weak self] in self?.onPin?($0) }
            return c
        }
        relayout()
    }

    func relayout() {
        let w = max(bounds.width, cellSize.width + 2 * gap)
        let cols = max(Int((w - gap) / (cellSize.width + gap)), 1)
        for (i, v) in subviews.enumerated() {
            let row = i / cols, col = i % cols
            v.frame = NSRect(x: gap + CGFloat(col) * (cellSize.width + gap),
                             y: gap + CGFloat(row) * (cellSize.height + gap),
                             width: cellSize.width, height: cellSize.height)
        }
        let rows = (subviews.count + cols - 1) / cols
        setFrameSize(NSSize(width: w, height: gap + CGFloat(max(rows, 1)) * (cellSize.height + gap)))
    }

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        relayout()
    }
}

final class HistoryWindow: NSObject {
    var onPin: ((URL) -> Void)?
    var onPreview: ((URL, String) -> Void)?   // click during an active search

    private let window: NSWindow
    private let search = NSSearchField()
    private let grid = HistoryGrid()
    private let scroll = NSScrollView()
    private let index: CaptureIndex
    private let directory: URL
    private var displayedFiles: [String] = []

    init(directory: URL = saveDir) {
        self.directory = directory
        self.index = CaptureIndex(directory: directory)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
                          styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "SnapShelf History"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 300)

        search.placeholderString = "Search text inside screenshots"
        search.target = self
        search.action = #selector(searchChanged)
        search.isContinuous = true

        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        grid.autoresizingMask = [.width]
        grid.onPin = { [weak self] url in
            guard let self else { return }
            let q = self.search.stringValue
            // Searching? Open the big preview with matches highlighted. Otherwise re-pin.
            if q.isEmpty { self.onPin?(url) } else { self.onPreview?(url, q) }
        }

        let container = HistoryContainer(search: search, scroll: scroll)
        window.contentView = container
        index.onChange = { [weak self] in
            guard let self else { return }
            self.window.title = self.index.isIndexing ? "SnapShelf History — indexing…" : "SnapShelf History"
            if self.window.isVisible { self.reload() }
        }
        index.onError = { [weak self] error in self?.showIndexError(error) }
    }

    func open() {
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        prune()
        reload()
        buildIndex()
    }

    @objc private func searchChanged() { reload() }

    private func reload() {
        let q = search.stringValue.lowercased()
        var urls = capturedFiles(in: directory)
        if !q.isEmpty {
            urls = urls.filter {
                $0.lastPathComponent.lowercased().contains(q)
                    || (index.text(for: $0)?.replacingOccurrences(of: "\n", with: " ").lowercased().contains(q) ?? false)
            }
        }
        let files = urls.map { "\($0.path)|\(fileRevision($0) ?? "missing")" }
        guard files != displayedFiles else { return }
        displayedFiles = files
        grid.show(urls: urls)
    }

    // Image-point rects of every occurrence of query, via Vision word boxes.
    static func matchRects(in url: URL, query: String) -> [NSRect] {
        guard !query.isEmpty, let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        do { try VNImageRequestHandler(cgImage: cg).perform([req]) } catch { return [] }
        let w = img.size.width, h = img.size.height
        let q = query.lowercased()
        var rects: [NSRect] = []
        for obs in req.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let text = cand.string.lowercased()
            var from = text.startIndex
            while let r = text.range(of: q, range: from..<text.endIndex) {
                // Vision boxes are normalized with a bottom-left origin — same as image points.
                if let box = try? cand.boundingBox(for: r) {
                    let bb = box.boundingBox
                    rects.append(NSRect(x: bb.minX * w, y: bb.minY * h,
                                        width: bb.width * w, height: bb.height * h))
                }
                from = r.upperBound
            }
        }
        return rects
    }

    static func recognizeText(in url: URL) -> String? {
        guard let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let req = VNRecognizeTextRequest()
        // .accurate, not .fast — fast mode mangles screenshot text into
        // garbage that no search query can match. Runs once per file.
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        do { try VNImageRequestHandler(cgImage: cg).perform([req]) } catch { return nil }
        return (req.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }

    func indexedText(for url: URL) -> String? { index.text(for: url) }

    // Called on every new capture so search is current without reopening the window.
    func indexFile(_ url: URL) {
        index.indexFile(url)
    }

    // The file changed under an existing entry (editor save). Drop the old text NOW so a
    // blurred secret is unsearchable immediately, then OCR the new pixels.
    func reindex(_ url: URL) throws {
        try index.reindex(url)
    }

    func fileChanged(_ url: URL) {
        do { try reindex(url) }
        catch { showIndexError(error) }
    }

    // Text must not outlive its screenshot (60-day cleanup, manual deletes in Finder).
    func prune() {
        do { try index.prune() }
        catch { showIndexError(error) }
    }

    // OCR every un-indexed capture in the background so search-by-content works.
    private func buildIndex() {
        index.build()
    }

    private func showIndexError(_ error: Error) {
        // The save path already presents its error on the editor. Avoid stacking a
        // second alert if a watcher reports the same failed cache purge afterward.
        guard NSApp.keyWindow?.attachedSheet == nil else { return }
        let alert = NSAlert(error: error)
        if let parent = NSApp.keyWindow { alert.beginSheetModal(for: parent) }
        else { alert.runModal() }
    }
}

final class HistoryContainer: NSView {
    private let search: NSSearchField
    private let scroll: NSScrollView

    init(search: NSSearchField, scroll: NSScrollView) {
        self.search = search
        self.scroll = scroll
        super.init(frame: .zero)
        addSubview(search)
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError("unused") }

    override func layout() {
        super.layout()
        let pad: CGFloat = 10
        search.frame = NSRect(x: pad, y: bounds.height - 28 - pad,
                              width: bounds.width - 2 * pad, height: 28)
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width,
                              height: bounds.height - 28 - 2 * pad)
    }
}

// MARK: - Main menu
// Never visible (accessory app), but its key equivalents give the editor's text field and
// the History search field Cut/Copy/Paste/Select All, and every window ⌘W. No Undo/Redo:
// EditorCanvas.keyDown owns ⌘Z and ⇧⌘Z. No ⌘Q: quitting stays in the status menu.

func makeMainMenu() -> NSMenu {
    let main = NSMenu()
    let appItem = NSMenuItem()
    appItem.submenu = NSMenu(title: "SnapShelf")
    main.addItem(appItem)

    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let editItem = NSMenuItem()
    editItem.submenu = edit
    main.addItem(editItem)

    let window = NSMenu(title: "Window")
    window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    let windowItem = NSMenuItem()
    windowItem.submenu = window
    main.addItem(windowItem)
    return main
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var items: [ShelfItem] = []
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var hotkeyFailures: Set<UInt32> = []
    private var areaItem: NSMenuItem!
    private var fullItem: NSMenuItem!
    // Screen Recording explanation after a failed capture. Injectable for tests.
    var hasScreenCaptureAccess: () -> Bool = { CGPreflightScreenCaptureAccess() }
    var explainPermission: (() -> Void)?
    private var permissionExplainedAt: Date?
    private var cleanupTimer: Timer?
    private var loginItem: NSMenuItem!
    private let recentMenu = NSMenu()
    private let history: HistoryWindow
    private let directory: URL
    private let clipboard: CaptureClipboard
    private var editors: [URL: EditorController] = [:]
    private var isReflowing = false
    private var shelfDisplay: CGDirectDisplayID?   // where the latest capture was taken
    // Recent Captures icons. Keyed on path + mtime so an editor save invalidates the entry.
    private var menuThumbs: [String: NSImage] = [:]

    init(directory: URL = saveDir, pasteboard: NSPasteboard = .general) {
        self.directory = directory
        self.history = HistoryWindow(directory: directory)
        self.clipboard = CaptureClipboard(pasteboard: pasteboard)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "camera.viewfinder",
                                           accessibilityDescription: "SnapShelf")
        let menu = NSMenu()
        let area = NSMenuItem(title: "Capture Area", action: #selector(captureArea), keyEquivalent: "2")
        area.keyEquivalentModifierMask = [.command, .control]
        area.target = self
        let full = NSMenuItem(title: "Capture Full Screen", action: #selector(captureFull), keyEquivalent: "1")
        full.keyEquivalentModifierMask = [.command, .control]
        full.target = self
        areaItem = area
        fullItem = full
        let clear = NSMenuItem(title: "Dismiss All Thumbnails", action: #selector(dismissAll), keyEquivalent: "")
        clear.target = self
        let restart = NSMenuItem(title: "Restart SnapShelf", action: #selector(restartApp), keyEquivalent: "r")
        restart.target = self
        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        let recent = NSMenuItem(title: "Recent Captures", action: nil, keyEquivalent: "")
        recentMenu.delegate = self
        recent.submenu = recentMenu
        let historyItem = NSMenuItem(title: "History…", action: #selector(openHistory), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(area)
        menu.addItem(full)
        menu.addItem(.separator())
        menu.addItem(recent)
        menu.addItem(historyItem)
        menu.addItem(clear)
        menu.addItem(.separator())
        menu.addItem(loginItem)
        menu.addItem(restart)
        menu.addItem(NSMenuItem(title: "Quit SnapShelf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        NSApp.mainMenu = makeMainMenu()

        registerHotkeys()

        if LoginPreference.registerOnLaunch(defaults: .standard, status: SMAppService.mainApp.status) {
            do { try SMAppService.mainApp.register() }
            catch { NSLog("SnapShelf login registration failed: %@", error.localizedDescription) }
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off

        history.onPin = { [weak self] url in self?.showThumb(for: url) }
        history.onPreview = { [weak self] url, query in self?.openSearchPreview(url: url, query: query) }
        NotificationCenter.default.addObserver(self, selector: #selector(reflowShelf),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        scheduleCleanup()
    }

    // Once at launch, then daily, so an app left running for weeks still ages captures out.
    private func scheduleCleanup() {
        cleanupOldCaptures()
        cleanupTimer?.invalidate()
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: autoCleanupInterval, repeats: true) { [weak self] _ in
            self?.cleanupOldCaptures()
        }
    }

    @objc private func openHistory() { history.open() }

    private func openSearchPreview(url: URL, query: String) {
        openEditor(url: url, tool: .pen, query: query)
    }

    private func saveCapture(_ data: Data, to url: URL, didWrite: () -> Void = {}) throws {
        try CaptureFiles.save(data, to: url)
        didWrite()
        clipboard.refreshAfterSave(url)
        try history.reindex(url)
        for item in items where item.url == url { item.reloadFromDisk() }
        reflowShelf()
    }

    private func openEditor(url: URL, tool: Tool, query: String? = nil) {
        if let existing = editors[url] { existing.show(); return }
        var opened = contentRevision(url)   // read before the pixels, so a change in between is caught
        guard let image = NSImage(contentsOf: url) else { return }
        let replace: (Data) throws -> Void = { [weak self] data in
            guard let self else { throw CocoaError(.fileWriteUnknown) }
            try self.saveCapture(data, to: url) { opened = contentRevision(url) }
        }
        let e = EditorController(image: image, tool: tool) { data in
            // A deleted file is not a conflict: the save itself reports it.
            if let now = contentRevision(url), now != opened { throw SaveConflict() }
            try replace(data)
        }
        e.onReplace = replace
        e.onSaveCopy = { [weak self] data in
            guard let self else { throw CocoaError(.fileWriteUnknown) }
            let copy = CaptureFiles.destination(in: self.directory)
            try data.write(to: copy, options: .atomic)
            self.showThumb(for: copy)
        }
        e.onClosed = { [weak self, weak e] in
            guard let self, self.editors[url] === e else { return }
            self.editors[url] = nil
            for item in self.items where item.url == url { item.isEditing = false }
            self.reflowShelf()
        }
        editors[url] = e
        for item in items where item.url == url { item.isEditing = true }
        reflowShelf()
        e.show()
        guard let query else { return }
        e.window.title = "Finding “\(query)”…"
        let revision = fileRevision(url)
        let generation = e.editGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak e] in
            let rects = HistoryWindow.matchRects(in: url, query: query)
            DispatchQueue.main.async {
                guard let self, let e, self.editors[url] === e,
                      e.editGeneration == generation, fileRevision(url) == revision else { return }
                e.showSearchHighlights(rects, query: query)
            }
        }
    }

    private func cleanupOldCaptures() {
        let directory = self.directory
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cutoff = Date().addingTimeInterval(-Double(autoCleanupDays) * 86400)
            let old = capturedFiles(in: directory).filter { f in
                let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return d.map { $0 < cutoff } ?? false
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for f in old where self.editors[f] == nil && CaptureFiles.isStale(f, cutoff: cutoff) {
                    try? FileManager.default.removeItem(at: f)
                }
                self.history.prune()
            }
        }
    }

    @objc private func toggleLogin() {
        let enabled = SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval
        // Record intent first, including if the OS rejects the requested operation.
        UserDefaults.standard.set(!enabled, forKey: LoginPreference.key)
        do {
            if enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Start at Login could not be changed"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // Quit/Restart with unsaved editor changes asks once. Tests inject the answer
    // (true = quit anyway); nil shows the alert.
    var confirmQuit: ((EditorController) -> Bool)?
    private var quitConfirmed = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitConfirmed || confirmQuitIfNeeded() ? .terminateNow : .terminateCancel
    }

    private func confirmQuitIfNeeded() -> Bool {
        guard let dirty = editors.values.first(where: { $0.hasUnsavedChanges }) else { return true }
        let quit: Bool
        if let confirmQuit {
            quit = confirmQuit(dirty)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "You have unsaved screenshot edits"
            alert.informativeText = "Quitting now discards them."
            alert.addButton(withTitle: "Quit Anyway")
            alert.addButton(withTitle: "Cancel")
            quit = alert.runModal() == .alertFirstButtonReturn
        }
        if !quit {
            NSApp.activate(ignoringOtherApps: true)
            dirty.window.makeKeyAndOrderFront(nil)
        }
        return quit
    }

    // Replaced in tests so a restart can be checked without spawning or terminating.
    lazy var relaunch: () -> Void = {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.5; /usr/bin/open \"\(path)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    @objc private func restartApp() {
        // Ask before spawning the relaunch helper: a cancelled quit must not start a second copy.
        guard confirmQuitIfNeeded() else { return }
        quitConfirmed = true
        relaunch()
    }

    // MARK: - Global hotkeys (Carbon — no Accessibility permission needed)

    private func registerHotkeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        // Dispatcher target, not application target — app target only delivers
        // hotkeys while the app is active, and an accessory app never is.
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData in
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            let me = Unmanaged<AppDelegate>.fromOpaque(userData!).takeUnretainedValue()
            NSLog("SnapShelf hotkey fired: id=%d", hkID.id)
            DispatchQueue.main.async {
                hkID.id == 1 ? me.captureArea() : me.captureFull()
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)

        let sig = OSType(0x534E4150) // "SNAP"
        for (i, hk) in hotkeys.enumerated() {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(hk.keyCode), UInt32(hk.modifiers),
                                             EventHotKeyID(signature: sig, id: hk.id),
                                             GetEventDispatcherTarget(), 0, &ref)
            hotKeyRefs.append(ref)
            if status != noErr { hotkeyFailures.insert(hk.id) }
            NSLog("SnapShelf hotkey %d (action %d) registered: %d (0 = ok)", i, hk.id, status)
        }
        areaItem.title = captureMenuTitle("Capture Area", hotkeyID: 1, failed: hotkeyFailures)
        fullItem.title = captureMenuTitle("Capture Full Screen", hotkeyID: 2, failed: hotkeyFailures)
    }

    // MARK: - Capture

    @objc func captureArea() { runCapture(interactive: true) }
    @objc func captureFull() { runCapture(interactive: false) }

    private func runCapture(interactive: Bool) {
        let url = CaptureFiles.destination(in: directory)

        // Full screen: remember what was captured, the pointer may move before it finishes.
        // Area: the selection ends wherever the pointer is at the end.
        let display = interactive ? nil : Displays.underPointer

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = (interactive ? ["-i"] : Displays.captureArguments(for: display, active: Displays.active))
            + [url.path]
        let scale = ShelfItem.previewScale
        p.terminationHandler = { [weak self] process in   // runs on a background thread
            let preview = NSImage(contentsOf: url).flatMap {
                ShelfItem.preparePreview(for: url, imageSize: $0.size, scale: scale)
            }
            DispatchQueue.main.async {
                self?.captureFinished(url: url, status: process.terminationStatus,
                                      reason: process.terminationReason, preview: preview, display: display)
            }
        }
        do { try p.run() }
        catch { NSLog("SnapShelf capture could not start: %@", error.localizedDescription) }
    }

    private func captureFinished(url: URL, status: Int32, reason: Process.TerminationReason,
                                 preview: NSImage? = nil, display: CGDirectDisplayID? = nil) {
        guard CaptureFiles.succeeded(at: url, status: status, reason: reason) else {
            try? FileManager.default.removeItem(at: url)
            explainPermissionIfNeeded()
            return
        }
        showThumb(for: url, preview: preview, display: display)
    }

    // Never requests access (no system prompt from here) and never stops a capture.
    private func explainPermissionIfNeeded() {
        let now = Date()
        guard CapturePermission.shouldExplain(captureFailed: true, hasAccess: hasScreenCaptureAccess,
                                              lastShown: permissionExplainedAt, now: now) else { return }
        permissionExplainedAt = now
        if let explainPermission { explainPermission(); return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "SnapShelf needs Screen Recording permission"
        alert.informativeText = "The screenshot didn’t work because SnapShelf isn’t allowed to record the screen. "
            + "Turn on SnapShelf in System Settings › Privacy & Security › Screen Recording, then restart SnapShelf."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(CapturePermission.settingsURL) }
    }

    // MARK: - Thumbnail shelf

    private func showThumb(for url: URL, preview: NSImage? = nil, display: CGDirectDisplayID? = nil) {
        // Being edited: its thumbnail is hidden, so bring the editor forward instead.
        if let editor = editors[url] { editor.show(); return }
        shelfDisplay = display ?? Displays.underPointer ?? shelfDisplay
        if let existing = items.first(where: { $0.url == url }) {
            items.removeAll { $0 === existing }
            items.append(existing)
            reflowShelf()
            return
        }
        guard let image = NSImage(contentsOf: url), NSScreen.main != nil else { return }
        let item = ShelfItem(url: url, image: image, origin: .zero, clipboard: clipboard, preview: preview)
        item.indexedText = { [weak self] in self?.history.indexedText(for: $0) }
        item.onClosed = { [weak self] it in
            self?.items.removeAll { $0 === it }
            self?.reflowShelf()
        }
        item.onSaved = { [weak self] in self?.history.fileChanged($0) }
        item.onEdit = { [weak self] url, tool in self?.openEditor(url: url, tool: tool) }
        item.onTrash = { [weak self] in self?.trash($0) }
        item.onLayoutChanged = { [weak self] in self?.reflowShelf() }
        items.append(item)
        reflowShelf()
        closeOverflow()

        // Auto-copy: capture is on the clipboard immediately, no button needed.
        clipboard.copy(url)

        history.indexFile(url)   // searchable right away, no window reopen needed
        loadMenuThumb(for: url, into: nil)   // warm the Recent Captures icon off the main thread
    }

    @objc private func reflowShelf() {
        guard !isReflowing,
              let screen = NSScreen.screens.first(where: { Displays.id(of: $0) == shelfDisplay }) ?? NSScreen.main
        else { return }
        isReflowing = true
        defer { isReflowing = false }
        for item in items { item.fit(to: screen.visibleFrame) }
        let visible = items.filter { !$0.isEditing }
        let frames = ShelfItem.frames(for: visible.map { $0.panel.frame.size }, in: screen.visibleFrame)
        for item in items where item.isEditing { item.panel.orderOut(nil) }
        for (item, frame) in zip(visible, frames) {
            item.isOverflow = frame == nil
            if let frame {
                item.panel.setFrame(frame, display: true)
                item.panel.orderFrontRegardless()
            } else { item.panel.orderOut(nil) }
        }
    }

    // Thumbnails pushed off a full shelf used to stay alive, hidden, until Dismiss All. Only a
    // new capture closes them, so unplugging a display never does; History still has them.
    private func closeOverflow() {
        for item in items where item.isOverflow && !item.isEditing && !item.isSharing { item.close() }
    }

    private func menuThumbKey(_ f: URL) -> String {
        "\(f.path)|\(fileRevision(f) ?? "missing")"
    }

    // ImageIO thumbnail on a background queue, cached; the menu item (if any) is filled in
    // when it lands. The old path decoded ten full-res PNGs on the main thread per menu open.
    private func loadMenuThumb(for f: URL, into item: NSMenuItem?) {
        let key = menuThumbKey(f)
        if let cached = menuThumbs[key] { item?.image = cached; return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let img = downsampledImage(at: f, maxPixel: 128) else { return }
            let h: CGFloat = 32
            img.size = NSSize(width: max(h * img.size.width / max(img.size.height, 1), 8), height: h)
            DispatchQueue.main.async {
                guard let self, self.menuThumbKey(f) == key else { return }
                self.menuThumbs[key] = img
                item?.image = img
            }
        }
    }

    // Replaced in tests so they never touch the real Trash.
    var moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    // The clipboard is left alone: capture, trash, paste still works.
    private func trash(_ item: ShelfItem) {
        do { try moveToTrash(item.url) }
        catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert(error: error)
            alert.messageText = "Screenshot could not be moved to the Trash"
            alert.runModal()
            return
        }
        item.close()
        history.prune()   // its text goes too
    }

    // MARK: - Recent captures submenu (rebuilt each time the menu opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        let files = capturedFiles(in: directory).prefix(10)
        if files.isEmpty {
            menu.addItem(NSMenuItem(title: "No captures yet", action: nil, keyEquivalent: ""))
        }
        for f in files {
            let mi = NSMenuItem(title: f.deletingPathExtension().lastPathComponent,
                                action: #selector(rePin(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = f
            loadMenuThumb(for: f, into: mi)
            menu.addItem(mi)
        }
        let live = Set(files.map(menuThumbKey))
        menuThumbs = menuThumbs.filter { live.contains($0.key) }
        menu.addItem(.separator())
        let folder = NSMenuItem(title: "Open Captures Folder", action: #selector(openFolder), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)
    }

    @objc private func rePin(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        showThumb(for: url)
    }

    @objc private func openFolder() { NSWorkspace.shared.open(directory) }

    @objc private func dismissAll() {
        isReflowing = true   // one layout at the end, not one per thumbnail
        for item in items { item.close() }
        isReflowing = false
        reflowShelf()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
