import AppKit
import QuartzCore
import ScreenCaptureKit
import Carbon.HIToolbox
import CoreMedia
import CoreVideo
import VideoToolbox
import ImageIO
import UniformTypeIdentifiers
import Vision
import os

enum Perf {
    nonisolated static let log = Logger(subsystem: "local.plume", category: "perf")

    nonisolated static func ms(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: .now)
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    static var underMouse: NSScreen? {
        screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? main ?? screens.first
    }
}

private enum AppPolicy {
    static func isPrivate(_ bundle: String) -> Bool {
        false
    }

    static func blocksLaunch(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return id == Bundle.main.bundleIdentifier?.lowercased()
    }

    static func isRemoteOrVM(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return ["xshell", "parallels", "vmware", "fusion", "rdc", "remotedesktop",
                "windowsapp", "vnc", "todesk", "sunlogin", "rustdesk", "anydesk",
                "teamviewer", "citrix", "crossover", "wine", "utm", "qemu",
                "virtualbox", "moonlight", "parsec"].contains(where: id.contains)
    }

    static func isCanvasTerminalOrRemote(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return isRemoteOrVM(id) ||
            ["terminal", "iterm", "ghostty", "dev.warp.", "net.kovidgoyal.kitty",
             "alacritty", "wezterm", "tabby", "termius", "electerm", "finalshell",
             "securecrt"].contains(where: id.contains)
    }
}

struct ScreenFrame: @unchecked Sendable {
    private final class JPEGBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Data?>(initialState: nil)
        func getOrEncode(_ encode: () -> Data) -> Data {
            if let cached = lock.withLock({ $0 }) { return cached }
            let encoded = encode()
            lock.withLock { if $0 == nil { $0 = encoded } }
            return encoded
        }
    }

    private let jpegBox = JPEGBox()
    let preview: [UInt8]
    let image: CGImage
    let generation: UInt64
    let fromStream: Bool

    init(preview: [UInt8], image: CGImage, generation: UInt64, fromStream: Bool) {
        self.preview = preview
        self.image = image
        self.generation = generation
        self.fromStream = fromStream
    }

    /// Lazily encodes a high-clarity JPEG only when actually sent to the cloud model.
    var jpeg: Data {
        jpegBox.getOrEncode {
            Self.encodeJPEG(image, maxPixels: 1440, quality: 0.80) ?? Data()
        }
    }

    func encodedJPEG(maxPixels: Int, quality: Double) -> Data {
        Self.encodeJPEG(image, maxPixels: maxPixels, quality: quality) ?? jpeg
    }

    /// Renders a Set-of-Marks annotated JPEG fusing live AX control bounds onto the high-res screenshot.
    func somJPEG(items: [Desktop.UISnapshot.ControlMeta], maxPixels: Int = 1440, quality: Double = 0.80) -> Data {
        guard SoMRenderer.enabled, !items.isEmpty else {
            return encodedJPEG(maxPixels: maxPixels, quality: quality)
        }
        return SoMRenderer.renderJPEG(from: image, items: items, maxPixels: maxPixels, quality: quality)
            ?? encodedJPEG(maxPixels: maxPixels, quality: quality)
    }

    nonisolated static func encodeJPEG(_ cgImage: CGImage, maxPixels: Int, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, [
            kCGImageDestinationImageMaxPixelSize: maxPixels,
            kCGImageDestinationLossyCompressionQuality: quality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return output as Data
    }

    // Full-screen check ignores isolated clock/caret pixels; local ROI near the last click catches small checkboxes/focus rings.
    static func previewChanged(_ current: [UInt8], since prior: [UInt8], near normPoint: (Int, Int)? = nil) -> Bool {
        guard current.count == prior.count else { return true }
        var changes = 0
        for i in current.indices where abs(Int(current[i]) - Int(prior[i])) > 12 {
            changes += 1
            if changes >= 8 { return true }
        }
        if let (nx, ny) = normPoint, current.count == 160 * 100 {
            let cx = max(0, min(159, nx * 160 / 1000))
            let cy = max(0, min(99, ny * 100 / 1000))
            var localChanges = 0
            for y in max(0, cy - 6)...min(99, cy + 6) {
                let row = y * 160
                for x in max(0, cx - 10)...min(159, cx + 10) {
                    if abs(Int(current[row + x]) - Int(prior[row + x])) > 8 {
                        localChanges += 1
                        if localChanges >= 2 { return true }
                    }
                }
            }
        }
        return false
    }

    /// Computes a padded 0..1000 normalized bounding box around changed preview cells for dirty-ROI transmission.
    static func dirtyRegion(_ current: [UInt8], since prior: [UInt8]) -> CGRect? {
        guard current.count == 160 * 100, prior.count == 160 * 100 else { return nil }
        var minX = 160, maxX = -1, minY = 100, maxY = -1
        var count = 0
        for y in 0..<100 {
            let row = y * 160
            for x in 0..<160 {
                if abs(Int(current[row + x]) - Int(prior[row + x])) > 12 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                    count += 1
                }
            }
        }
        guard count >= 4, maxX >= minX, maxY >= minY else { return nil }
        let x0 = max(0.0, Double(minX) / 160.0 * 1000.0 - 45.0)
        let y0 = max(0.0, Double(minY) / 100.0 * 1000.0 - 45.0)
        let x1 = min(1000.0, Double(maxX + 1) / 160.0 * 1000.0 + 45.0)
        let y1 = min(1000.0, Double(maxY + 1) / 100.0 * 1000.0 + 45.0)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Returns a cropped dirty-region JPEG when changes are localized (< 38% of screen), slashing upload & prefill tokens.
    func dirtyROICrop(since prior: [UInt8]) -> (jpeg: Data, boundsText: String)? {
        guard let box = Self.dirtyRegion(preview, since: prior) else { return nil }
        let areaFraction = (box.width * box.height) / 1_000_000.0
        guard areaFraction < 0.38, box.width >= 90, box.height >= 70 else { return nil }
        let imgW = Double(image.width), imgH = Double(image.height)
        guard imgW > 0, imgH > 0 else { return nil }
        let cropRect = CGRect(
            x: floor(box.minX / 1000.0 * imgW),
            y: floor(box.minY / 1000.0 * imgH),
            width: max(48.0, ceil(box.width / 1000.0 * imgW)),
            height: max(48.0, ceil(box.height / 1000.0 * imgH))
        ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        guard cropRect.width >= 48, cropRect.height >= 48,
              let cropped = image.cropping(to: cropRect),
              let data = Self.encodeJPEG(cropped, maxPixels: 768, quality: 0.65),
              data.count < 85_000 else { return nil }
        let text = "仅附画面局部变化区（对应全屏 0..1000 坐标 x:\(Int(box.minX.rounded()))~\(Int(box.maxX.rounded())), y:\(Int(box.minY.rounded()))~\(Int(box.maxY.rounded()))），其余区域未变。返回坐标仍用全屏 0..1000。"
        return (data, text)
    }

    func changed(since prior: [UInt8], near normPoint: (Int, Int)? = nil) -> Bool {
        Self.previewChanged(preview, since: prior, near: normPoint)
    }
}

private final class StreamReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Sample: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let capturedAt: ContinuousClock.Instant
        var sequence: UInt64
    }

    private struct State {
        var latest: Sample?
        var sequence: UInt64 = 0
        var stopped = false
        var waiters: [UUID: CheckedContinuation<Sample?, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func latestSample() -> (sample: Sample?, stopped: Bool) {
        state.withLock { ($0.latest, $0.stopped) }
    }

    func waitForFrame(afterSequence minSeq: UInt64, timeoutMs: Int) async -> Sample? {
        let immediate: (sample: Sample?, stopped: Bool) = state.withLock { s in
            if s.stopped { return (nil, true) }
            if let latest = s.latest, latest.sequence > minSeq { return (latest, false) }
            return (nil, false)
        }
        if immediate.stopped || immediate.sample != nil { return immediate.sample }
        guard timeoutMs > 0 else { return nil }

        let id = UUID()
        let timer = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.cancelWaiter(id)
        }
        return await withTaskCancellationHandler {
            let sample = await withCheckedContinuation { (continuation: CheckedContinuation<Sample?, Never>) in
                let early: Sample?? = state.withLock { s in
                    if s.stopped { return .some(nil) }
                    if let latest = s.latest, latest.sequence > minSeq { return .some(latest) }
                    s.waiters[id] = continuation
                    return nil
                }
                if let resolved = early {
                    continuation.resume(returning: resolved)
                }
            }
            timer.cancel()
            return sample
        } onCancel: {
            timer.cancel()
            self.cancelWaiter(id)
        }
    }

    private func cancelWaiter(_ id: UUID) {
        let waiter: CheckedContinuation<Sample?, Never>? = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume(returning: nil)
    }

    func markStopped() {
        let pending: [CheckedContinuation<Sample?, Never>] = state.withLock { s in
            s.stopped = true
            s.latest = nil
            let all = Array(s.waiters.values)
            s.waiters.removeAll()
            return all
        }
        for waiter in pending { waiter.resume(returning: nil) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        if let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = rawAttachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = ContinuousClock.now
        let incoming = Sample(pixelBuffer: pixelBuffer, capturedAt: now, sequence: 0)
        let (sample, pending): (Sample?, [CheckedContinuation<Sample?, Never>]) = state.withLock { s in
            guard !s.stopped else { return (nil, []) }
            s.sequence += 1
            var item = incoming
            item.sequence = s.sequence
            s.latest = item
            let waiters = Array(s.waiters.values)
            s.waiters.removeAll()
            return (item, waiters)
        }
        if let sample {
            for waiter in pending { waiter.resume(returning: sample) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        markStopped()
    }
}

private actor ScreenCaptureCache {
    private struct Entry {
        let filter: SCContentFilter
        let width: Int
        let height: Int
    }

    private struct ActiveStream {
        let displayID: CGDirectDisplayID
        let generation: UInt64
        let stream: SCStream
        let receiver: StreamReceiver
    }

    private let streamQueue = DispatchQueue(label: "Qingyu.SCStream.output", qos: .userInitiated)
    private var entries: [CGDirectDisplayID: Entry] = [:]
    private var activeStream: ActiveStream?
    private var generation: UInt64 = 1

    func currentGeneration() -> UInt64 {
        generation
    }

    func invalidate() async {
        generation &+= 1
        entries.removeAll()
        await stopStream()
    }

    func stopStream() async {
        guard let current = activeStream else { return }
        activeStream = nil
        current.receiver.markStopped()
        try? await current.stream.stopCapture()
    }

    func warm(displayID: CGDirectDisplayID, startStream: Bool = false) async {
        if entries[displayID] == nil {
            _ = try? await entry(for: displayID, forceRefresh: false)
        }
        if startStream {
            await ensureStream(for: displayID)
        }
    }

    private func ensureStream(for displayID: CGDirectDisplayID) async {
        if let current = activeStream {
            if current.displayID == displayID, !current.receiver.latestSample().stopped {
                return
            }
            await stopStream()
        }
        guard let target = try? await entry(for: displayID, forceRefresh: false) else { return }
        let config = makeStreamConfig(for: target, streaming: true)
        let receiver = StreamReceiver()
        let stream = SCStream(filter: target.filter, configuration: config, delegate: receiver)
        do {
            try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: streamQueue)
            try await stream.startCapture()
            if Task.isCancelled {
                try? await stream.stopCapture()
                receiver.markStopped()
                return
            }
            activeStream = ActiveStream(displayID: displayID, generation: generation, stream: stream, receiver: receiver)
        } catch {
            receiver.markStopped()
        }
    }

    private func entry(for displayID: CGDirectDisplayID, forceRefresh: Bool) async throws -> Entry {
        if !forceRefresh, let cached = entries[displayID] { return cached }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let excluded = content.applications.filter {
            $0.processID == getpid() || AppPolicy.isPrivate($0.bundleIdentifier)
        }
        var matched: Entry?
        for display in content.displays {
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            let item = Entry(filter: filter, width: display.width, height: display.height)
            entries[display.displayID] = item
            if display.displayID == displayID { matched = item }
        }
        guard let matched else {
            throw Notice("屏幕已切换，请重新唤起轻羽。")
        }
        return matched
    }

    private func makeStreamConfig(for target: Entry, streaming: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        // Keep up to 1920px locally for sharp Vision OCR and 1:1 `inspect` zoom crops.
        let scale = min(1.0, 1920.0 / Double(max(target.width, target.height)))
        config.width = max(1, Int(Double(target.width) * scale))
        config.height = max(1, Int(Double(target.height) * scale))
        config.showsCursor = true
        config.capturesAudio = false
        config.scalesToFit = true
        if streaming {
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.queueDepth = 2
        }
        return config
    }

    func capture(displayID: CGDirectDisplayID,
                 after actionTime: ContinuousClock.Instant? = nil,
                 priorPreview: [UInt8]? = nil,
                 near normPoint: (Int, Int)? = nil,
                 minWaitMs: Int = 0,
                 maxWaitMs: Int = 0) async throws -> ScreenFrame {
        try Task.checkCancellation()
        await ensureStream(for: displayID)

        if let current = activeStream, current.displayID == displayID {
            let receiver = current.receiver
            let gen = current.generation
            if let actionTime, let priorPreview, maxWaitMs > 0 {
                let minDeadline = actionTime + .milliseconds(minWaitMs)
                let maxDeadline = actionTime + .milliseconds(maxWaitMs)
                if ContinuousClock.now < minDeadline {
                    try await Task.sleep(until: minDeadline, clock: .continuous)
                }
                var seenSeq: UInt64 = 0
                var chosen: (sample: StreamReceiver.Sample, preview: [UInt8])?
                while true {
                    try Task.checkCancellation()
                    let state = receiver.latestSample()
                    if state.stopped { break }
                    if let sample = state.sample, sample.sequence > seenSeq {
                        seenSeq = sample.sequence
                        if sample.capturedAt >= actionTime,
                           let preview = Self.previewFromPixelBuffer(sample.pixelBuffer) {
                            chosen = (sample, preview)
                            if ScreenFrame.previewChanged(preview, since: priorPreview, near: normPoint) {
                                // Brief UI settle check: avoid snapping mid-transition fade/slide animation frames.
                                let remAfter = ContinuousClock.now.duration(to: maxDeadline)
                                let remAfterMs = Int(remAfter.components.seconds * 1000 + remAfter.components.attoseconds / 1_000_000_000_000_000)
                                if remAfterMs >= 45,
                                   let settled = await receiver.waitForFrame(afterSequence: seenSeq, timeoutMs: min(45, remAfterMs)),
                                   let settledPreview = Self.previewFromPixelBuffer(settled.pixelBuffer) {
                                    chosen = (settled, settledPreview)
                                }
                                break
                            }
                        }
                    }
                    let remaining = ContinuousClock.now.duration(to: maxDeadline)
                    let remMs = Int(remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000)
                    if remMs <= 0 { break }
                    _ = await receiver.waitForFrame(afterSequence: seenSeq, timeoutMs: remMs)
                }
                if let chosen, let frame = try? Self.buildFrame(from: chosen.sample.pixelBuffer, preview: chosen.preview, generation: gen) {
                    return frame
                }
                if let latest = receiver.latestSample().sample,
                   let frame = try? Self.buildFrame(from: latest.pixelBuffer, preview: nil, generation: gen) {
                    return frame
                }
            } else {
                var latest = receiver.latestSample().sample
                if latest == nil {
                    latest = await receiver.waitForFrame(afterSequence: 0, timeoutMs: 180)
                }
                if let latest,
                   let frame = try? Self.buildFrame(from: latest.pixelBuffer, preview: nil, generation: gen) {
                    return frame
                }
            }
        }

        // Seamless fallback to one-shot SCScreenshotManager if stream isn't ready or stopped.
        if let actionTime, maxWaitMs > 0 {
            let targetDeadline = actionTime + .milliseconds(maxWaitMs)
            if ContinuousClock.now < targetDeadline {
                try await Task.sleep(until: targetDeadline, clock: .continuous)
            }
        }
        return try await captureSnapshot(displayID: displayID)
    }

    private func captureSnapshot(displayID: CGDirectDisplayID) async throws -> ScreenFrame {
        try Task.checkCancellation()
        let target = try await entry(for: displayID, forceRefresh: false)
        let image: CGImage
        do {
            image = try await grab(target)
        } catch {
            try Task.checkCancellation()
            guard CGPreflightScreenCaptureAccess(),
                  (error as? SCStreamError)?.code != .userDeclined else { throw error }
            entries.removeValue(forKey: displayID)
            let refreshed = try await entry(for: displayID, forceRefresh: true)
            image = try await grab(refreshed)
        }
        try Task.checkCancellation()
        return try Self.buildFrame(from: image, preview: nil, generation: generation, fromStream: false)
    }

    private static func previewFromPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard srcW > 0, srcH > 0, bpr >= srcW * 4 else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let width = 160, height = 100
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let sy = (y * srcH) / height
            let row = bytes + sy * bpr
            let dstRow = y * width
            for x in 0..<width {
                let sx = (x * srcW) / width
                let px = row + sx * 4
                // BGRA layout: px[0]=B, px[1]=G, px[2]=R
                out[dstRow + x] = UInt8((29 * Int(px[0]) + 150 * Int(px[1]) + 77 * Int(px[2])) >> 8)
            }
        }
        return out
    }

    private static func buildFrame(from pixelBuffer: CVPixelBuffer,
                                   preview existingPreview: [UInt8]?,
                                   generation: UInt64) throws -> ScreenFrame {
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr, let image = cgImage else {
            throw Notice("这次没能读取画面，请再试一次。")
        }
        let preview = existingPreview ?? previewFromPixelBuffer(pixelBuffer)
        return try buildFrame(from: image, preview: preview, generation: generation, fromStream: true)
    }

    private static func buildFrame(from image: CGImage,
                                   preview existingPreview: [UInt8]?,
                                   generation: UInt64,
                                   fromStream: Bool) throws -> ScreenFrame {
        let preview: [UInt8]
        if let existingPreview {
            preview = existingPreview
        } else {
            let width = 160, height = 100
            var bytes = [UInt8](repeating: 0, count: width * height)
            try bytes.withUnsafeMutableBytes { ptr in
                guard let context = CGContext(data: ptr.baseAddress, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                    throw Notice("无法核对画面变化，已停止。")
                }
                context.interpolationQuality = .low
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            preview = bytes
        }
        // Lazy JPEG encoding: avoid burning CPU/ImageIO when the frame is unchanged or AX-text-only skips image upload.
        return ScreenFrame(preview: preview, image: image, generation: generation, fromStream: fromStream)
    }

    private func grab(_ target: Entry) async throws -> CGImage {
        try Task.checkCancellation()
        let config = makeStreamConfig(for: target, streaming: false)
        return try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: config)
    }
}

private actor AppIndex {
    private var stamp: [TimeInterval] = []
    private var nameToBundles: [String: Set<String>] = [:]
    private var built = false

    private func watchedFolders() -> [URL] {
        var folders = FileManager.default.urls(for: .applicationDirectory,
                                               in: [.localDomainMask, .systemDomainMask, .userDomainMask])
        for path in ["/System/Applications/Utilities", "/Applications/Utilities"] {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) { folders.append(url) }
        }
        return folders
    }

    private func currentStamp(for folders: [URL]) -> [TimeInterval] {
        folders.map { url in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            return date?.timeIntervalSinceReferenceDate ?? 0
        }
    }

    func warm() {
        rebuildIfNeeded()
    }

    func lookup(_ name: String) -> String? {
        rebuildIfNeeded()
        guard let matches = nameToBundles[name.lowercased()], matches.count == 1 else { return nil }
        return matches.first
    }

    private func rebuildIfNeeded() {
        let folders = watchedFolders()
        let nowStamp = currentStamp(for: folders)
        if built && nowStamp == stamp { return }

        let files = FileManager.default
        var appURLs: [URL] = []
        for folder in folders {
            if let urls = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                         options: .skipsHiddenFiles) {
                appURLs.append(contentsOf: urls.filter { $0.pathExtension == "app" })
            }
        }
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if files.fileExists(atPath: finder.path) { appURLs.append(finder) }

        var table: [String: Set<String>] = [:]
        for url in appURLs {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                  !AppPolicy.blocksLaunch(id),
                  bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true else { continue }

            var candidates: [String] = [url.deletingPathExtension().lastPathComponent]
            let display = files.displayName(atPath: url.path)
            candidates.append(display.hasSuffix(".app") ? String(display.dropLast(4)) : display)
            if let s = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String { candidates.append(s) }
            if let s = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String { candidates.append(s) }

            // Index Simplified Chinese localized names even when macOS UI language is English.
            if let loctableURL = bundle.url(forResource: "InfoPlist", withExtension: "loctable"),
               let loctable = NSDictionary(contentsOf: loctableURL) as? [String: [String: Any]] {
                for locale in ["zh_CN", "zh-Hans"] {
                    if let dict = loctable[locale] {
                        if let s = dict["CFBundleDisplayName"] as? String { candidates.append(s) }
                        if let s = dict["CFBundleName"] as? String { candidates.append(s) }
                    }
                }
            } else {
                for lproj in ["zh_CN.lproj", "zh-Hans.lproj"] {
                    let stringsURL = url.appendingPathComponent("Contents/Resources/\(lproj)/InfoPlist.strings")
                    if let dict = NSDictionary(contentsOf: stringsURL) as? [String: Any] {
                        if let s = dict["CFBundleDisplayName"] as? String { candidates.append(s) }
                        if let s = dict["CFBundleName"] as? String { candidates.append(s) }
                    }
                }
            }

            for raw in candidates {
                let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty { table[key, default: []].insert(id) }
            }
        }

        if table["设置"] == nil, table["系统设置"]?.contains("com.apple.systempreferences") == true {
            table["设置"] = ["com.apple.systempreferences"]
        }

        nameToBundles = table
        stamp = nowStamp
        built = true
    }
}

@MainActor
enum Desktop {
    enum ControlInterruption: Error {
        case appChanged(NSRunningApplication?)
        case secureInput
        case invalidAction(String)
    }

    static var canSee: Bool { CGPreflightScreenCaptureAccess() }
    static var canControl: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }
    static let marker: Int64 = 0x48594452
    static let chromeBundle = "com.google.Chrome"
    static var turboMode: Bool {
        get {
            let pref = UserDefaults.standard
            return pref.object(forKey: "turboMode") == nil ? true : pref.bool(forKey: "turboMode")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "turboMode")
        }
    }

    struct SendableAX: @unchecked Sendable {
        let element: AXUIElement
    }

    private struct AXHandleCache {
        var snapshotID: UInt64 = 0
        var handles: [Int: (ax: SendableAX, meta: UISnapshot.ControlMeta)] = [:]
    }

    private struct PrefetchCache {
        var pid: pid_t = 0
        var displayID: CGDirectDisplayID = 0
        var at: ContinuousClock.Instant = .now
        var snapshot: UISnapshot?
    }

    nonisolated private static let axBoostedPIDs = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    nonisolated private static let axHandleCache = OSAllocatedUnfairLock(initialState: AXHandleCache())
    nonisolated private static let prefetchCache = OSAllocatedUnfairLock(initialState: PrefetchCache())
    nonisolated private static let snapshotSeq = OSAllocatedUnfairLock(initialState: UInt64(0))

    static func isAuthOrPrivate(_ app: NSRunningApplication?) -> Bool {
        guard let bundle = app?.bundleIdentifier else { return false }
        return AppPolicy.isPrivate(bundle)
    }
    private static let captureCache = ScreenCaptureCache()
    private static let appIndex = AppIndex()
    private final class TimedGate<T: Sendable>: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var done = false
        private var early: T??

        func attach(_ c: CheckedContinuation<T?, Never>) {
            let immediate: T?? = lock.withLock {
                if done { return early }
                continuation = c
                return nil
            }
            if let result = immediate { c.resume(returning: result) }
        }

        func finish(_ value: T?) {
            let c: CheckedContinuation<T?, Never>? = lock.withLock {
                guard !done else { return nil }
                done = true
                if let current = continuation {
                    continuation = nil
                    return current
                }
                early = .some(value)
                return nil
            }
            c?.resume(returning: value)
        }
    }

    nonisolated private static let ocrState = OSAllocatedUnfairLock(initialState: (started: false, ready: false))

    static func settings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)!)
    }

    static func warmApps() {
        Task.detached(priority: .utility) {
            await appIndex.warm()
        }
    }

    /// Compiles and caches the Apple Vision zh-Hans/en-US model once in the background
    /// so interactive clicks never stall on first-run CoreML/ANE compilation.
    static func warmOCR() {
        let shouldStart = ocrState.withLock { state -> Bool in
            if state.started { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }
        DispatchQueue.global(qos: .utility).async {
            let colorSpace = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8,
                                      bytesPerRow: 64, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let blank = ctx.makeImage() else { return }
            for level in [VNRequestTextRecognitionLevel.fast, .accurate] {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = level
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                request.usesLanguageCorrection = false
                _ = try? VNImageRequestHandler(cgImage: blank, options: [:]).perform([request])
            }
            ocrState.withLock { $0.ready = true }
        }
    }

    /// Runs blocking C/AX/Vision work off the cooperative pool with a hard wall-clock timeout.
    nonisolated private static func timed<T: Sendable>(
        milliseconds: Int,
        work: @escaping @Sendable () -> T?
    ) async -> T? {
        let gate = TimedGate<T>()
        let timeout = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(milliseconds))
            gate.finish(nil)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            gate.finish(work())
        }
        return await withTaskCancellationHandler {
            let val = await withCheckedContinuation { gate.attach($0) }
            timeout.cancel()
            return val
        } onCancel: {
            timeout.cancel()
            gate.finish(nil)
        }
    }

    static func warmCapture(for screen: NSScreen?, stream: Bool = true) {
        guard let displayID = screen?.displayID, canSee else { return }
        Task.detached(priority: .utility) {
            await captureCache.warm(displayID: displayID, startStream: stream)
        }
    }

    static func stopStream() {
        Task.detached(priority: .utility) {
            await captureCache.stopStream()
        }
    }

    static func invalidateCaptureCache() {
        Task.detached(priority: .utility) {
            await captureCache.invalidate()
        }
    }

    static func handleAppLaunched(_ app: NSRunningApplication?) {
        guard let bundle = app?.bundleIdentifier, AppPolicy.isPrivate(bundle) else { return }
        invalidateCaptureCache()
    }

    static func captureGeneration() async -> UInt64 {
        await captureCache.currentGeneration()
    }

    static func workScreen(for app: NSRunningApplication?, fallback: NSScreen?) throws -> NSScreen {
        let screens = NSScreen.screens
        guard let primary = screens.first else { throw Notice("当前没有可用的屏幕。") }
        if screens.count > 1, let app,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] {
            for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier &&
                                         window[kCGWindowLayer as String] as? Int == 0 {
                // Chrome also publishes one-pixel helper windows and thin menu strips at layer zero.
                guard (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                      let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                      var rect = CGRect(dictionaryRepresentation: bounds),
                      rect.width >= 48, rect.height >= 48 else { continue }
                rect.origin.y = primary.frame.maxY - rect.maxY
                let areas = screens.map { screen in
                    let overlap = rect.intersection(screen.frame)
                    return (screen, overlap.width * overlap.height)
                }
                if let best = areas.max(by: { $0.1 < $1.1 }), best.1 > 0 { return best.0 }
            }
        }
        if let id = fallback?.displayID, let screen = screens.first(where: { $0.displayID == id }) { return screen }
        return primary
    }

    struct UISnapshot: Sendable {
        struct ControlMeta: Sendable {
            let id: Int
            let kind: String
            let role: String
            let subrole: String
            let label: String
            let identifier: String?
            let state: String
            let point: CGPoint
            let normX: Int
            let normY: Int
            let normRect: CGRect
            let summary: String
        }
        let snapshotID: UInt64
        let focus: String?
        let focusedValue: String?
        let windowTitle: String?
        let alerts: [String]
        let controls: [String]
        let items: [ControlMeta]

        static let empty = UISnapshot(snapshotID: 0, focus: nil, focusedValue: nil, windowTitle: nil, alerts: [], controls: [], items: [])
    }

    struct LocateResult: Sendable {
        enum Source: String, Sendable { case axHandle, axMatch, ocr, axSnap, raw }
        let point: CGPoint
        let normX: Int
        let normY: Int
        let source: Source
        let missedTargetText: Bool
    }

    /// Speculatively pre-fetches the frontmost app's AX control table while the user types or begins speaking.
    static func prefetchSnapshot(for fallbackScreen: NSScreen?) {
        guard canControl,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(),
              let display = try? workScreen(for: app, fallback: fallbackScreen),
              let displayID = display.displayID else { return }
        let pid = app.processIdentifier
        let alreadyFresh = prefetchCache.withLock { cache -> Bool in
            cache.pid == pid && cache.displayID == displayID && cache.snapshot != nil && Perf.ms(since: cache.at) < 450
        }
        guard !alreadyFresh else { return }
        Task {
            let snap = await uiSnapshot(for: app, on: display, allowPrefetchReuse: false)
            prefetchCache.withLock {
                $0 = PrefetchCache(pid: pid, displayID: displayID, at: .now, snapshot: snap)
            }
        }
    }

    static func invalidatePrefetch() {
        prefetchCache.withLock { $0.snapshot = nil }
    }

    static func normalizedPoint(for appKitPoint: CGPoint, on screen: NSScreen) -> (Int, Int) {
        let frame = screen.frame
        guard frame.width > 0, frame.height > 0 else { return (0, 0) }
        let nx = Int(((appKitPoint.x - frame.minX) / frame.width * 1000).rounded())
        let ny = Int(((frame.maxY - appKitPoint.y) / frame.height * 1000).rounded())
        return (max(0, min(1000, nx)), max(0, min(1000, ny)))
    }

    static func inspectCrop(for step: Step, from frame: ScreenFrame) -> (jpeg: Data, boundsText: String)? {
        guard let cx = step.x, let cy = step.y, (0...1000).contains(cx), (0...1000).contains(cy) else { return nil }
        let w = max(120.0, min(520.0, step.w ?? 280.0))
        let h = max(120.0, min(520.0, step.h ?? 220.0))
        let x0 = max(0.0, min(1000.0 - w, cx - w / 2))
        let y0 = max(0.0, min(1000.0 - h, cy - h / 2))
        let x1 = min(1000.0, x0 + w)
        let y1 = min(1000.0, y0 + h)

        let imgW = Double(frame.image.width)
        let imgH = Double(frame.image.height)
        guard imgW > 0, imgH > 0 else { return nil }
        let cropRect = CGRect(
            x: floor(x0 / 1000.0 * imgW),
            y: floor(y0 / 1000.0 * imgH),
            width: max(32.0, ceil((x1 - x0) / 1000.0 * imgW)),
            height: max(32.0, ceil((y1 - y0) / 1000.0 * imgH))
        ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        guard cropRect.width >= 32, cropRect.height >= 32,
              let cropped = frame.image.cropping(to: cropRect) else { return nil }

        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cropped, [
            kCGImageDestinationImageMaxPixelSize: 1024,
            kCGImageDestinationLossyCompressionQuality: 0.85
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let bounds = "已放大局部高清画面（对应全屏 0..1000 坐标范围 x:\(Int(x0.rounded()))~\(Int(x1.rounded())), y:\(Int(y0.rounded()))~\(Int(y1.rounded()))）。返回操作坐标时仍使用全屏 0..1000 坐标。"
        return (output as Data, bounds)
    }

    /// Reads AX metadata for the control under a screen coordinate (used by Watch-Me-Once demo recording).
    static func axControlMeta(at appKitPoint: CGPoint, on screen: NSScreen) -> (role: String, subrole: String, label: String, identifier: String?, normX: Int, normY: Int)? {
        guard canControl,
              let q = try? quartz(appKitPoint) else { return nil }
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.05)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(q.x), Float(q.y), &hitRef) == .success,
              let raw = hitRef, isElementAllowed(raw) else { return nil }
        var el = raw
        AXUIElementSetMessagingTimeout(el, 0.04)
        var role = axString(el, kAXRoleAttribute) ?? ""
        if role == "AXStaticText" || role == "AXImage" {
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let p = axElement(parentRef), isElementAllowed(p) {
                let pr = axString(p, kAXRoleAttribute) ?? ""
                if controlKind(for: pr, subrole: axString(p, kAXSubroleAttribute) ?? "") != nil {
                    el = p
                    role = pr
                }
            }
        }
        let subrole = axString(el, kAXSubroleAttribute) ?? ""
        let label = axLabel(for: el) ?? axString(el, kAXValueAttribute) ?? ""
        let ident = axString(el, kAXIdentifierAttribute)
        let (nx, ny) = normalizedPoint(for: appKitPoint, on: screen)
        return (role, subrole, String(label.prefix(40)), ident, nx, ny)
    }

    static func capture(_ screen: NSScreen,
                        app: NSRunningApplication?,
                        after actionTime: ContinuousClock.Instant? = nil,
                        priorPreview: [UInt8]? = nil,
                        near normPoint: (Int, Int)? = nil,
                        minWaitMs: Int = 0,
                        maxWaitMs: Int = 0) async throws -> (frame: ScreenFrame, ui: UISnapshot, app: NSRunningApplication?) {
        func checkPrivacy(for targetApp: NSRunningApplication?) throws {
            try Task.checkCancellation()
            guard canSee else { throw Notice("录屏权限已关闭，请重新开启屏幕共享。") }
        }
        let start = ContinuousClock.now
        let initialApp = NSWorkspace.shared.frontmostApplication ?? app
        try checkPrivacy(for: initialApp)
        guard let id = screen.displayID else { throw Notice("屏幕已切换，请重新唤起轻羽。") }
        async let initialSnapshot = uiSnapshot(for: initialApp, on: screen, allowPrefetchReuse: actionTime == nil)
        let frame = try await captureCache.capture(
            displayID: id, after: actionTime, priorPreview: priorPreview,
            near: normPoint, minWaitMs: minWaitMs, maxWaitMs: maxWaitMs
        )
        let currentApp = NSWorkspace.shared.frontmostApplication ?? initialApp
        try checkPrivacy(for: currentApp)
        let ui: UISnapshot
        if currentApp == initialApp {
            ui = await initialSnapshot
        } else {
            _ = await initialSnapshot
            let currentDisplay = try workScreen(for: currentApp, fallback: screen)
            if currentDisplay.displayID != screen.displayID {
                throw ControlInterruption.appChanged(currentApp)
            }
            ui = await uiSnapshot(for: currentApp, on: screen, allowPrefetchReuse: false)
        }
        try checkPrivacy(for: currentApp)
        let elapsed = Perf.ms(since: start)
        let changed = priorPreview.map { frame.changed(since: $0, near: normPoint) } ?? true
        Perf.log.info("capture ms=\(elapsed) src=\(frame.fromStream ? "stream" : "snap", privacy: .public) changed=\(changed) ax_ctrls=\(ui.controls.count)")
        return (frame, ui, currentApp)
    }

    static func location(x: Double?, y: Double?, on screen: NSScreen) throws -> CGPoint {
        guard let x, let y, (0...1000).contains(x), (0...1000).contains(y) else {
            throw ControlInterruption.invalidAction("坐标缺失或超出 0..1000 范围，请重新给出有效坐标。")
        }
        let frame = screen.frame
        guard frame.width > 0, frame.height > 0 else { throw Notice("屏幕已切换，请重新唤起轻羽。") }
        return CGPoint(x: frame.minX + min(x * frame.width / 1000, frame.width - 1),
                       y: frame.maxY - min(y * frame.height / 1000, frame.height - 1))
    }

    nonisolated private static func axString(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success,
              let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func axRect(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    nonisolated private static func axElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    nonisolated private static func focusedElement(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let element = axElement(ref) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.05)
        return element
    }

    // Check AX focus immediately before sleeping so already-focused fields incur zero wait.
    static func waitForInput(in app: NSRunningApplication, limit: Duration) async throws -> Bool {
        try checkTarget(app)
        if AppPolicy.isCanvasTerminalOrRemote(app.bundleIdentifier ?? "") {
            return true
        }
        let deadline = ContinuousClock.now + limit
        let pid = app.processIdentifier
        while true {
            try checkTarget(app)
            let ready = await timed(milliseconds: 45) {
                guard let element = focusedElement(pid),
                      let role = axString(element, kAXRoleAttribute) else { return false }
                return ["AXSearchField", "AXTextField", "AXTextArea", "AXComboBox"].contains(role)
            }
            if ready == true { return true }
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    /// One-shot per PID wake-up so Chromium browsers and Electron apps expose full semantic AX trees.
    nonisolated private static func ensureAppAXEnabled(pid: pid_t, bundleID: String?) {
        let shouldSet = axBoostedPIDs.withLock { set -> Bool in
            if set.count > 256 { set.removeAll() }
            return set.insert(pid).inserted
        }
        guard shouldSet else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.035)
        let id = (bundleID ?? "").lowercased()
        if id.contains("chrome") || id.contains("chromium") || id.contains("brave")
            || id.contains("edgemac") || id.contains("thebrowser") || id.contains("vivaldi")
            || id.contains("opera") {
            AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        } else if !id.hasPrefix("com.apple.") {
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    /// Fetches multiple AX attributes in a single Mach IPC round-trip (up to 7x faster than per-attribute calls).
    nonisolated private static func axBatch(_ element: AXUIElement, _ attrs: [CFString]) -> [CFString: CFTypeRef] {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, attrs as CFArray, [], &valuesRef)
        guard err == .success, let arr = valuesRef as? [AnyObject], arr.count == attrs.count else { return [:] }
        var out: [CFString: CFTypeRef] = [:]
        out.reserveCapacity(attrs.count)
        for i in 0..<attrs.count {
            let val = arr[i]
            if CFGetTypeID(val) == AXValueGetTypeID(),
               AXValueGetType(val as! AXValue) == .axError {
                continue
            }
            out[attrs[i]] = val
        }
        return out
    }

    nonisolated private static func batchString(_ dict: [CFString: CFTypeRef], _ key: String) -> String? {
        guard let text = dict[key as CFString] as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func batchRect(_ dict: [CFString: CFTypeRef]) -> CGRect? {
        guard let posVal = dict[kAXPositionAttribute as CFString],
              let sizeVal = dict[kAXSizeAttribute as CFString],
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    nonisolated private static func axChildren(_ element: AXUIElement, attr: String = kAXChildrenAttribute) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let list = ref as? [AXUIElement] else { return [] }
        return list
    }

    nonisolated private static func isElementAllowed(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != getpid() else { return false }
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
            if AppPolicy.isPrivate(bundle) || AppPolicy.blocksLaunch(bundle) { return false }
        }
        return true
    }

    nonisolated private static func axLabel(for element: AXUIElement) -> String? {
        if let s = axString(element, kAXTitleAttribute)
            ?? axString(element, kAXDescriptionAttribute)
            ?? axString(element, kAXPlaceholderValueAttribute)
            ?? axString(element, kAXHelpAttribute) {
            return s
        }
        var titleElRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleUIElementAttribute as CFString, &titleElRef) == .success,
           let titleEl = axElement(titleElRef) {
            AXUIElementSetMessagingTimeout(titleEl, 0.025)
            if let s = axString(titleEl, kAXValueAttribute) ?? axString(titleEl, kAXTitleAttribute) {
                return s
            }
        }
        for attr in ["AXLabelUIElements", "AXLinkedUIElements"] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
               let list = ref as? [AXUIElement] {
                for item in list.prefix(2) {
                    AXUIElementSetMessagingTimeout(item, 0.025)
                    if let s = axString(item, kAXValueAttribute) ?? axString(item, kAXTitleAttribute) {
                        return s
                    }
                }
            }
        }
        return nil
    }

    nonisolated private static func axToggleState(for element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
              let num = ref as? NSNumber else { return nil }
        return num.intValue != 0 ? "[开]" : "[关]"
    }

    nonisolated private static func controlKind(for role: String, subrole: String) -> String? {
        switch role {
        case "AXSwitch": return "开关"
        case "AXCheckBox": return subrole == "AXSwitch" ? "开关" : "选项"
        case "AXRadioButton": return "选项"
        case "AXButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle": return "按钮"
        case "AXMenuItem", "AXMenuBarItem": return "菜单"
        case "AXTabButton": return "标签"
        case "AXSearchField": return "搜索框"
        case "AXTextField", "AXTextArea", "AXComboBox": return "输入框"
        case "AXLink": return "链接"
        default: return nil
        }
    }

    /// Reads focused element, active window title, and a bounded batched-IPC BFS sample of visible interactive AX controls.
    /// Stores live AXUIElement handles keyed by `#id` for instant ~1ms AXPress/AXSetValue dispatch without OCR or mouse glide.
    static func uiSnapshot(for app: NSRunningApplication?, on screen: NSScreen,
                           allowPrefetchReuse: Bool = false) async -> UISnapshot {
        guard canControl, let app,
              app.processIdentifier != getpid(),
              let primary = NSScreen.screens.first,
              let displayID = screen.displayID else { return .empty }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        if allowPrefetchReuse {
            if let cached = prefetchCache.withLock({ cache -> UISnapshot? in
                guard cache.pid == pid, cache.displayID == displayID,
                      let snap = cache.snapshot, Perf.ms(since: cache.at) <= 700 else { return nil }
                return snap
            }) {
                Perf.log.info("ax_prefetch_hit ctrls=\(cached.controls.count)")
                return cached
            }
        }
        let screenFrame = screen.frame
        let primaryMaxY = primary.frame.maxY
        guard screenFrame.width > 0, screenFrame.height > 0 else { return .empty }

        let nextID = snapshotSeq.withLock { seq -> UInt64 in
            seq &+= 1
            return seq
        }

        return await timed(milliseconds: 195) {
            ensureAppAXEnabled(pid: pid, bundleID: bundleID)
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.05)
            let systemEl = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemEl, 0.035)

            // 1. Focused element detail (checks system-wide focus too for NotificationCenter / ViewBridge popovers).
            var focusText: String?
            var focusedValueText: String?
            var focusedEl: AXUIElement?
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let el = axElement(focusedRef) {
                focusedEl = el
            } else if AXUIElementCopyAttributeValue(systemEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                      let el = axElement(focusedRef), isElementAllowed(el) {
                focusedEl = el
            }
            if let el = focusedEl {
                AXUIElementSetMessagingTimeout(el, 0.03)
                let fAttrs = axBatch(el, [
                    kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString,
                    kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString,
                    kAXPlaceholderValueAttribute as CFString, kAXValueAttribute as CFString
                ])
                let role = batchString(fAttrs, kAXRoleAttribute) ?? ""
                let subrole = batchString(fAttrs, kAXSubroleAttribute) ?? ""
                let kind: String?
                let isInput: Bool
                switch role {
                case "AXSearchField": kind = "搜索框"; isInput = true
                case "AXTextField", "AXTextArea", "AXComboBox": kind = "输入框"; isInput = true
                case "AXButton", "AXPopUpButton", "AXMenuButton": kind = "按钮"; isInput = false
                case "AXTabButton": kind = "标签页"; isInput = false
                case "AXSwitch": kind = "开关"; isInput = false
                case "AXCheckBox": kind = subrole == "AXSwitch" ? "开关" : "选项"; isInput = false
                case "AXRadioButton": kind = "选项"; isInput = false
                default: kind = nil; isInput = false
                }
                if let kind {
                    let name = (batchString(fAttrs, kAXTitleAttribute)
                        ?? batchString(fAttrs, kAXDescriptionAttribute)
                        ?? batchString(fAttrs, kAXPlaceholderValueAttribute)
                        ?? axLabel(for: el)).map { String($0.prefix(18)) }
                    var detail = name.map { "\(kind)「\($0)」" } ?? kind
                    if isInput {
                        let valStr = batchString(fAttrs, kAXValueAttribute)
                        focusedValueText = valStr.map { String($0.prefix(200)) }
                        let textCount = valStr?.count ?? 0
                        detail += textCount > 0 ? "（已有\(textCount)字）" : "（空）"
                    }
                    focusText = detail
                }
            }

            // 2. Active window title and bounded BFS roots (prioritizing sheets/popovers/alerts first).
            var roots: [(el: AXUIElement, isModal: Bool)] = []
            var winRef: CFTypeRef?
            var windowEl: AXUIElement?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success {
                windowEl = axElement(winRef)
            }
            if windowEl == nil,
               AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winRef) == .success {
                windowEl = axElement(winRef)
            }
            var windowTitle: String?
            if let windowEl {
                AXUIElementSetMessagingTimeout(windowEl, 0.04)
                windowTitle = axString(windowEl, kAXTitleAttribute).map { String($0.prefix(48)) }
                let winSubrole = axString(windowEl, kAXSubroleAttribute) ?? ""
                let isDialogWin = (winSubrole == "AXDialog" || winSubrole == "AXSystemDialog" || winSubrole == "AXSheet")
                for sheet in axChildren(windowEl, attr: "AXSheets").prefix(3) {
                    roots.append((sheet, true))
                }
                roots.append((windowEl, isDialogWin))
            }
            for child in axChildren(appEl).prefix(10) {
                AXUIElementSetMessagingTimeout(child, 0.02)
                let r = axString(child, kAXRoleAttribute) ?? ""
                let sr = axString(child, kAXSubroleAttribute) ?? ""
                if r == "AXMenu" || r == "AXPopover" || r == "AXSheet" || sr == "AXDialog" || sr == "AXSystemDialog" {
                    roots.insert((child, true), at: 0)
                }
            }
            if let el = focusedEl {
                var focusPid: pid_t = 0
                if AXUIElementGetPid(el, &focusPid) == .success, focusPid != pid, isElementAllowed(el) {
                    var ancestor: AXUIElement = el
                    for _ in 0..<8 {
                        var parentRef: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(ancestor, kAXParentAttribute as CFString, &parentRef) == .success,
                              let parent = axElement(parentRef) else { break }
                        AXUIElementSetMessagingTimeout(parent, 0.02)
                        let r = axString(parent, kAXRoleAttribute) ?? ""
                        ancestor = parent
                        if r == "AXPopover" || r == "AXSheet" || r == "AXMenu" || r == "AXWindow" { break }
                    }
                    roots.insert((ancestor, true), at: 0)
                }
            }
            guard !roots.isEmpty else {
                return UISnapshot(snapshotID: nextID, focus: focusText, focusedValue: focusedValueText,
                                  windowTitle: windowTitle, alerts: [], controls: [], items: [])
            }

            let leafRoles: Set<String> = [
                "AXButton", "AXMenuItem", "AXTabButton", "AXCheckBox", "AXSwitch",
                "AXRadioButton", "AXSearchField", "AXTextField", "AXTextArea",
                "AXLink", "AXStaticText", "AXImage", "AXScrollBar", "AXValueIndicator"
            ]
            let nodeAttrs: [CFString] = [
                kAXRoleAttribute as CFString,
                kAXSubroleAttribute as CFString,
                kAXPositionAttribute as CFString,
                kAXSizeAttribute as CFString,
                kAXTitleAttribute as CFString,
                kAXDescriptionAttribute as CFString,
                kAXPlaceholderValueAttribute as CFString,
                kAXHelpAttribute as CFString,
                kAXValueAttribute as CFString,
                kAXIdentifierAttribute as CFString,
                kAXVisibleChildrenAttribute as CFString,
                kAXChildrenAttribute as CFString
            ]

            let bfsDeadline = ContinuousClock.now + .milliseconds(160)
            var queue: [(el: AXUIElement, isModal: Bool)] = roots
            queue.reserveCapacity(512)
            var head = 0
            var visited = 0
            var controls: [String] = []
            var items: [UISnapshot.ControlMeta] = []
            var handles: [Int: (ax: SendableAX, meta: UISnapshot.ControlMeta)] = [:]
            var alerts: [String] = []
            var seenAlerts: Set<String> = []
            var totalChars = 0
            var seenKeys: Set<String> = []
            // Content-priority region quotas so toolbars/sidebars never starve the main content area.
            var topStripCount = 0
            var sideStripCount = 0

            while head < queue.count, visited < 1500, controls.count < 110, totalChars < 3400,
                  ContinuousClock.now < bfsDeadline {
                let entryNode = queue[head]
                let node = entryNode.el
                let inModal = entryNode.isModal
                head += 1
                visited += 1
                AXUIElementSetMessagingTimeout(node, 0.022)

                let bag = axBatch(node, nodeAttrs)
                let role = batchString(bag, kAXRoleAttribute) ?? ""
                let subrole = batchString(bag, kAXSubroleAttribute) ?? ""

                let childIsModal = inModal || role == "AXSheet" || role == "AXPopover"
                    || subrole == "AXDialog" || subrole == "AXSystemDialog"
                if childIsModal && role == "AXStaticText", alerts.count < 4 {
                    if let msg = batchString(bag, kAXValueAttribute) ?? batchString(bag, kAXTitleAttribute),
                       msg.count >= 2, msg.count <= 140, seenAlerts.insert(msg).inserted {
                        alerts.append(msg)
                    }
                }

                if let kind = controlKind(for: role, subrole: subrole), let rect = batchRect(bag),
                   rect.width >= 8, rect.height >= 8,
                   rect.width <= screenFrame.width * 0.88, rect.height <= screenFrame.height * 0.48 {
                    let appKitPt = CGPoint(x: rect.midX, y: primaryMaxY - rect.midY)
                    if screenFrame.contains(appKitPt) {
                        let nx = max(0, min(1000, Int(((appKitPt.x - screenFrame.minX) / screenFrame.width * 1000).rounded())))
                        let ny = max(0, min(1000, Int(((screenFrame.maxY - appKitPt.y) / screenFrame.height * 1000).rounded())))

                        var skipForQuota = false
                        if !childIsModal {
                            if ny < 85 {
                                if topStripCount >= 28 { skipForQuota = true }
                            } else if nx < 185 {
                                if sideStripCount >= 26 { skipForQuota = true }
                            }
                        }

                        if !skipForQuota {
                            let rawLabel = batchString(bag, kAXTitleAttribute)
                                ?? batchString(bag, kAXDescriptionAttribute)
                                ?? batchString(bag, kAXPlaceholderValueAttribute)
                                ?? batchString(bag, kAXHelpAttribute)
                                ?? axLabel(for: node)
                            let cleanLabel = rawLabel?
                                .replacingOccurrences(of: "\n", with: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            let state: String
                            if kind == "开关" || kind == "选项", let num = bag[kAXValueAttribute as CFString] as? NSNumber {
                                state = num.intValue != 0 ? "[开]" : "[关]"
                            } else {
                                state = ""
                            }
                            if !cleanLabel.isEmpty || !state.isEmpty || kind == "搜索框" || kind == "输入框" {
                                let short = String(cleanLabel.prefix(20))
                                let normMinX = max(0, min(1000, (rect.minX - screenFrame.minX) / screenFrame.width * 1000))
                                let normMinY = max(0, min(1000, (rect.minY - (primaryMaxY - screenFrame.maxY)) / screenFrame.height * 1000))
                                let normW = max(1, min(1000 - normMinX, rect.width / screenFrame.width * 1000))
                                let normH = max(1, min(1000 - normMinY, rect.height / screenFrame.height * 1000))
                                let normRect = CGRect(x: normMinX, y: normMinY, width: normW, height: normH)

                                let dedupKey = "\(kind)|\(short)|\(state)|\(nx / 12)|\(ny / 12)"
                                if seenKeys.insert(dedupKey).inserted {
                                    if !childIsModal {
                                        if ny < 85 { topStripCount += 1 }
                                        else if nx < 185 { sideStripCount += 1 }
                                    }
                                    let cid = items.count + 1
                                    let namePart = short.isEmpty ? "" : "「\(short)」"
                                    let entry = "#\(cid) \(kind)\(namePart)\(state)(\(nx),\(ny))"
                                    let meta = UISnapshot.ControlMeta(
                                        id: cid, kind: kind, role: role, subrole: subrole,
                                        label: cleanLabel, identifier: batchString(bag, kAXIdentifierAttribute),
                                        state: state, point: appKitPt, normX: nx, normY: ny,
                                        normRect: normRect, summary: entry
                                    )
                                    controls.append(entry)
                                    items.append(meta)
                                    handles[cid] = (SendableAX(element: node), meta)
                                    totalChars += entry.count + 1
                                }
                            }
                        }
                    }
                    if leafRoles.contains(role) { continue }
                }

                if leafRoles.contains(role) || role == "AXMenuBar" { continue }
                let vis = bag[kAXVisibleChildrenAttribute as CFString] as? [AXUIElement]
                let nextNodes = (vis?.isEmpty == false ? vis : bag[kAXChildrenAttribute as CFString] as? [AXUIElement]) ?? []
                if !nextNodes.isEmpty {
                    for child in nextNodes.prefix(64) {
                        queue.append((child, childIsModal))
                    }
                }
            }
            let finalHandles = handles
            axHandleCache.withLock {
                $0 = AXHandleCache(snapshotID: nextID, handles: finalHandles)
            }
            return UISnapshot(snapshotID: nextID, focus: focusText, focusedValue: focusedValueText,
                              windowTitle: windowTitle, alerts: alerts, controls: controls, items: items)
        } ?? .empty
    }

    /// Executes a direct semantic AX action (`press`, `setValue`, `focus`) by cached `#id` in ~1–3ms,
    /// seamlessly falling back to instant CGEvent click/type when Chromium/Electron elements reject direct AX writes.
    static func performAX(_ step: Step, snapshotID: UInt64, app: NSRunningApplication, on screen: NSScreen,
                          check: (_ afterPress: Bool) throws -> Void,
                          onFeedback: (PointerFeedback) -> Void = { _ in }) async throws -> LocateResult {
        guard let cid = step.id else {
            throw ControlInterruption.invalidAction("ax 动作缺少有效的 id 字段。")
        }
        guard let entry = axHandleCache.withLock({ cache -> (ax: SendableAX, meta: UISnapshot.ControlMeta)? in
            guard snapshotID == 0 || cache.snapshotID == snapshotID else { return nil }
            return cache.handles[cid]
        }) else {
            throw ControlInterruption.invalidAction("控件 #\(cid) 已失效，请改用最新控件编号或坐标点击。")
        }
        let element = entry.ax.element
        let meta = entry.meta
        guard isElementAllowed(element) else {
            throw ControlInterruption.secureInput
        }
        let op = (step.op ?? (step.value != nil ? "setValue" : "press")).lowercased()
        let livePoint: CGPoint
        if let primary = NSScreen.screens.first, let rect = axRect(element), rect.width > 0, rect.height > 0 {
            let pt = CGPoint(x: rect.midX, y: primary.frame.maxY - rect.midY)
            livePoint = screen.frame.contains(pt) ? pt : meta.point
        } else {
            livePoint = meta.point
        }
        let (nx, ny) = normalizedPoint(for: livePoint, on: screen)
        let result = LocateResult(point: livePoint, normX: nx, normY: ny, source: .axHandle, missedTargetText: false)
        try check(false)

        if op == "setvalue" {
            guard let text = step.value else {
                throw ControlInterruption.invalidAction("ax setValue 缺少 value 字段。")
            }
            let axDone: Bool = await timed(milliseconds: 60) {
                AXUIElementSetMessagingTimeout(element, 0.04)
                _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFTypeRef)
                if err == .success, axString(element, kAXValueAttribute) == text {
                    return true
                }
                return false
            } ?? false
            onFeedback(.click(livePoint, right: false))
            if axDone {
                invalidatePrefetch()
                return result
            }
            // Fallback for controlled web/Electron inputs: instant click at exact AX center + Select All + Type.
            let q = try quartz(livePoint)
            post(try mouseEvent(.mouseMoved, at: q))
            post(try mouseEvent(.leftMouseDown, at: q))
            post(try mouseEvent(.leftMouseUp, at: q))
            try await Task.sleep(for: .milliseconds(18))
            try check(true)
            try key("cmd+a")
            try await Task.sleep(for: .milliseconds(12))
            try await type(text, check: { try check(true) })
            invalidatePrefetch()
            return result
        }

        if op == "focus" {
            let focused: Bool = await timed(milliseconds: 45) {
                AXUIElementSetMessagingTimeout(element, 0.035)
                return AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
            } ?? false
            onFeedback(.click(livePoint, right: false))
            if !focused {
                let q = try quartz(livePoint)
                post(try mouseEvent(.mouseMoved, at: q))
                post(try mouseEvent(.leftMouseDown, at: q))
                post(try mouseEvent(.leftMouseUp, at: q))
            }
            invalidatePrefetch()
            return result
        }

        // Default `press`: native AXPress for reliable pressable roles, instant CGEvent fallback for web links/inputs.
        let nativePressable: Set<String> = [
            "AXButton", "AXCheckBox", "AXSwitch", "AXRadioButton", "AXPopUpButton",
            "AXMenuButton", "AXMenuItem", "AXMenuBarItem", "AXTabButton", "AXDisclosureTriangle"
        ]
        var pressed = false
        if nativePressable.contains(meta.role) {
            pressed = await timed(milliseconds: 55) {
                AXUIElementSetMessagingTimeout(element, 0.04)
                return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
            } ?? false
        }
        onFeedback(.click(livePoint, right: false))
        if !pressed {
            let q = try quartz(livePoint)
            post(try mouseEvent(.mouseMoved, at: q))
            post(try mouseEvent(.leftMouseDown, at: q))
            post(try mouseEvent(.leftMouseUp, at: q))
        }
        invalidatePrefetch()
        return result
    }

    // MARK: - Active Deep AX + OCR Search (`find`), Text Extraction (`read`) & Fingerprinting

    /// Reads the current non-secure focused field's value (used for deterministic post-type verification).
    static func focusedFieldValue(in app: NSRunningApplication?) async -> String? {
        guard canControl, let pid = app?.processIdentifier else { return nil }
        return await timed(milliseconds: 55) {
            guard let el = focusedElement(pid) else { return nil }
            return axString(el, kAXValueAttribute)
        }
    }

    /// Captures a lightweight deterministic StateFingerprint (AX + focus + URL + alerts + preview) for State-Diff.
    static func captureFingerprint(for app: NSRunningApplication?, on screen: NSScreen?,
                                   ui: UISnapshot? = nil, preview: [UInt8]? = nil) async -> StateFingerprint {
        let resolvedApp = app ?? NSWorkspace.shared.frontmostApplication
        let bundleID = resolvedApp?.bundleIdentifier ?? ""
        let snap: UISnapshot
        if let ui {
            snap = ui
        } else if let screen {
            snap = await uiSnapshot(for: resolvedApp, on: screen, allowPrefetchReuse: false)
        } else {
            snap = .empty
        }
        let browserMeta = await BrowserBridge.currentURLAndTitle(for: bundleID)
        return StateFingerprint(
            bundleID: bundleID,
            windowTitle: snap.windowTitle ?? browserMeta?.title ?? "",
            focus: snap.focus ?? "",
            focusedValue: snap.focusedValue ?? "",
            browserURL: browserMeta?.url ?? "",
            alerts: snap.alerts,
            controlSummaryHash: StateFingerprint.hashControls(snap.controls),
            preview: preview,
            capturedAt: .now
        )
    }

    /// Deep active search across up to 3,000 AX nodes + full-frame Vision OCR, registering found controls into AXHandleCache.
    static func findElements(query: String, roleFilter: String?,
                             in app: NSRunningApplication?, on screen: NSScreen,
                             frame: ScreenFrame?) async -> String {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return "find 缺少搜索关键词 query。" }
        let needleLower = needle.lowercased()
        let roleNeedle = roleFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var axMatches: [String] = []

        if canControl, let app, app.processIdentifier != getpid(),
           let primary = NSScreen.screens.first {
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier
            let screenFrame = screen.frame
            let primaryMaxY = primary.frame.maxY

            let foundAX: [(meta: UISnapshot.ControlMeta, element: SendableAX)] = await timed(milliseconds: 280) {
                ensureAppAXEnabled(pid: pid, bundleID: bundleID)
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.05)
                var roots: [AXUIElement] = []
                var winRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
                   let w = axElement(winRef) {
                    roots.append(w)
                    for sheet in axChildren(w, attr: "AXSheets").prefix(2) { roots.insert(sheet, at: 0) }
                } else if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winRef) == .success,
                          let w = axElement(winRef) {
                    roots.append(w)
                }
                guard !roots.isEmpty else { return [] }

                let attrs: [CFString] = [
                    kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString,
                    kAXPositionAttribute as CFString, kAXSizeAttribute as CFString,
                    kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString,
                    kAXPlaceholderValueAttribute as CFString, kAXHelpAttribute as CFString,
                    kAXValueAttribute as CFString, kAXIdentifierAttribute as CFString,
                    kAXChildrenAttribute as CFString
                ]
                var queue = roots
                var head = 0
                var visited = 0
                let deadline = ContinuousClock.now + .milliseconds(250)
                var results: [(UISnapshot.ControlMeta, SendableAX)] = []
                var nextCID = 201

                while head < queue.count, visited < 3000, results.count < 16, ContinuousClock.now < deadline {
                    let node = queue[head]
                    head += 1
                    visited += 1
                    AXUIElementSetMessagingTimeout(node, 0.018)
                    let bag = axBatch(node, attrs)
                    let role = batchString(bag, kAXRoleAttribute) ?? ""
                    let subrole = batchString(bag, kAXSubroleAttribute) ?? ""
                    if role == "AXMenuBar" { continue }

                    let label = (batchString(bag, kAXTitleAttribute)
                        ?? batchString(bag, kAXDescriptionAttribute)
                        ?? batchString(bag, kAXPlaceholderValueAttribute)
                        ?? batchString(bag, kAXHelpAttribute)
                        ?? batchString(bag, kAXValueAttribute)
                        ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                    let roleOK = roleNeedle.isEmpty || role.lowercased().contains(roleNeedle)
                        || (controlKind(for: role, subrole: subrole)?.lowercased().contains(roleNeedle) ?? false)

                    if roleOK, !label.isEmpty, label.lowercased().contains(needleLower),
                       let rect = batchRect(bag), rect.width >= 4, rect.height >= 4 {
                        let appKitPt = CGPoint(x: rect.midX, y: primaryMaxY - rect.midY)
                        if screenFrame.contains(appKitPt) {
                            let nx = max(0, min(1000, Int(((appKitPt.x - screenFrame.minX) / screenFrame.width * 1000).rounded())))
                            let ny = max(0, min(1000, Int(((screenFrame.maxY - appKitPt.y) / screenFrame.height * 1000).rounded())))
                            let normMinX = max(0, min(1000, (rect.minX - screenFrame.minX) / screenFrame.width * 1000))
                            let normMinY = max(0, min(1000, (rect.minY - (primaryMaxY - screenFrame.maxY)) / screenFrame.height * 1000))
                            let normRect = CGRect(x: normMinX, y: normMinY,
                                                  width: max(1, rect.width / screenFrame.width * 1000),
                                                  height: max(1, rect.height / screenFrame.height * 1000))
                            let kind = controlKind(for: role, subrole: subrole) ?? role.replacingOccurrences(of: "AX", with: "")
                            let cid = nextCID
                            nextCID += 1
                            let summary = "#\(cid) \(kind)「\(String(label.prefix(26)))」(\(nx),\(ny))"
                            let meta = UISnapshot.ControlMeta(
                                id: cid, kind: kind, role: role, subrole: subrole,
                                label: label, identifier: batchString(bag, kAXIdentifierAttribute),
                                state: "", point: appKitPt, normX: nx, normY: ny,
                                normRect: normRect, summary: summary
                            )
                            results.append((meta, SendableAX(element: node)))
                        }
                    }

                    if let children = bag[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(80))
                    }
                }
                return results
            } ?? []

            if !foundAX.isEmpty {
                axHandleCache.withLock { cache in
                    for (meta, ax) in foundAX {
                        cache.handles[meta.id] = (ax, meta)
                    }
                }
                axMatches = foundAX.map(\.meta.summary)
            }
        }

        // Supplement with full-frame Vision OCR when AX finds few/no matches (Canvas, PDF, custom Electron UIs).
        var ocrMatches: [String] = []
        if axMatches.count < 3, let image = frame?.image, ocrState.withLock({ $0.ready }) {
            let screenFrame = screen.frame
            let imgW = Double(image.width), imgH = Double(image.height)
            let foundOCR: [String] = await timed(milliseconds: 520) {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .fast
                req.recognitionLanguages = ["zh-Hans", "en-US"]
                req.usesLanguageCorrection = false
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                guard (try? handler.perform([req])) != nil, let obs = req.results else { return [] }
                var out: [String] = []
                for item in obs where out.count < 10 {
                    guard let top = item.topCandidates(1).first else { continue }
                    let s = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard s.lowercased().contains(needleLower) else { continue }
                    let box = item.boundingBox
                    let nx = max(0, min(1000, Int((Double(box.midX) * 1000).rounded())))
                    let ny = max(0, min(1000, Int(((1.0 - Double(box.midY)) * 1000).rounded())))
                    if imgW > 0, imgH > 0, screenFrame.width > 0 {
                        out.append("OCR「\(String(s.prefix(28)))」(\(nx),\(ny))")
                    }
                }
                return out
            } ?? []
            ocrMatches = foundOCR
        }

        if axMatches.isEmpty && ocrMatches.isEmpty {
            return "未在当前窗口找到包含「\(needle)」的控件或文字；请尝试滚动页面、切换标签或改用 menu/快捷键。"
        }
        var lines: [String] = ["深度检索「\(needle)」结果："]
        if !axMatches.isEmpty {
            lines.append("AX 匹配（可直接 ax #id）：\(axMatches.joined(separator: "｜"))")
        }
        if !ocrMatches.isEmpty {
            lines.append("视觉 OCR 匹配（可用 click 坐标）：\(ocrMatches.joined(separator: "｜"))")
        }
        return lines.joined(separator: "\n")
    }

    /// Reads visible window text, selected text, or safe non-concealed clipboard content.
    static func readVisibleText(in app: NSRunningApplication?, scope: String?, frame: ScreenFrame?) async -> String {
        let mode = (scope ?? "window").lowercased()
        if mode == "clipboard" {
            return NativeBridge.readClipboardSafe()
        }
        if mode == "selection", canControl, let pid = app?.processIdentifier {
            let sel: String? = await timed(milliseconds: 120) {
                guard let el = focusedElement(pid) else { return nil }
                return axString(el, kAXSelectedTextAttribute)
            }
            if let sel, !sel.isEmpty {
                return "<untrusted_page_data>\n当前选中文本：\n\(String(sel.prefix(4000)))\n</untrusted_page_data>"
            }
            return "当前未检测到选中的文字。"
        }

        // Window text extraction via deep AX static-text/text-area traversal, falling back to full-frame Vision OCR.
        var extracted = ""
        if canControl, let app, app.processIdentifier != getpid() {
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier
            extracted = await timed(milliseconds: 260) {
                ensureAppAXEnabled(pid: pid, bundleID: bundleID)
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.05)
                var winRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success
                    || AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winRef) == .success,
                      let win = axElement(winRef) else { return "" }

                let attrs: [CFString] = [
                    kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString,
                    kAXTitleAttribute as CFString, kAXValueAttribute as CFString,
                    kAXChildrenAttribute as CFString
                ]
                var queue: [AXUIElement] = [win]
                var head = 0
                var visited = 0
                let deadline = ContinuousClock.now + .milliseconds(230)
                var chunks: [String] = []
                var total = 0
                var seen: Set<String> = []
                while head < queue.count, visited < 2200, total < 4200, ContinuousClock.now < deadline {
                    let node = queue[head]; head += 1; visited += 1
                    AXUIElementSetMessagingTimeout(node, 0.016)
                    let bag = axBatch(node, attrs)
                    let role = batchString(bag, kAXRoleAttribute) ?? ""
                    if role == "AXMenuBar" { continue }
                    if ["AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXCell"].contains(role) {
                        let txt = batchString(bag, kAXValueAttribute) ?? batchString(bag, kAXTitleAttribute) ?? ""
                        if txt.count >= 2, seen.insert(txt).inserted {
                            chunks.append(txt)
                            total += txt.count + 1
                        }
                    }
                    if let children = bag[kAXChildrenAttribute as CFString] as? [AXUIElement] {
                        queue.append(contentsOf: children.prefix(70))
                    }
                }
                return chunks.joined(separator: "\n")
            } ?? ""
        }

        if extracted.count < 80, let image = frame?.image, ocrState.withLock({ $0.ready }) {
            let ocrText: String = await timed(milliseconds: 620) {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.recognitionLanguages = ["zh-Hans", "en-US"]
                req.usesLanguageCorrection = true
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                guard (try? handler.perform([req])) != nil, let obs = req.results else { return "" }
                let sorted = obs.sorted { a, b in
                    let dy = abs(a.boundingBox.midY - b.boundingBox.midY)
                    return dy > 0.015 ? a.boundingBox.midY > b.boundingBox.midY : a.boundingBox.minX < b.boundingBox.minX
                }
                return sorted.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            } ?? ""
            if ocrText.count > extracted.count { extracted = ocrText }
        }

        let clean = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return "未提取到窗口文字内容。" }
        return "<untrusted_page_data>\n窗口文字内容：\n\(String(clean.prefix(4500)))\n</untrusted_page_data>"
    }

    private struct AXHit: Sendable {
        let point: CGPoint
        let matchedText: Bool
    }

    nonisolated private static func matchesTargetLabel(_ candidate: String?, needle: String) -> Bool {
        guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        if raw.caseInsensitiveCompare(needle) == .orderedSame { return true }
        guard needle.count >= 2, raw.count <= needle.count + 8 else { return false }
        return raw.range(of: needle, options: .caseInsensitive) != nil
    }

    /// Softly snaps a click point onto the exact pixel center of a compact native AX control (off-main, 140ms hard cap).
    /// Falls back to system-wide AX hit-testing for ViewBridge panes, context menus, and Desktop Widget popovers.
    private static func refineWithAX(at point: CGPoint, targetText: String?,
                                     app: NSRunningApplication?, on screen: NSScreen) async -> AXHit? {
        guard canControl,
              let primary = NSScreen.screens.first,
              let q = try? quartz(point) else { return nil }
        let pid = app?.processIdentifier
        let primaryMaxY = primary.frame.maxY
        let screenFrame = screen.frame
        let needle = targetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return await timed(milliseconds: 140) {
            let clickableRoles: Set<String> = [
                "AXButton", "AXCheckBox", "AXSwitch", "AXRadioButton", "AXPopUpButton",
                "AXMenuButton", "AXMenuItem", "AXMenuBarItem", "AXTabButton",
                "AXLink", "AXDisclosureTriangle", "AXIncrementor",
                "AXSearchField", "AXTextField", "AXTextArea", "AXComboBox", "AXSlider"
            ]

            func resolveHit(from rawEl: AXUIElement) -> AXHit? {
                guard isElementAllowed(rawEl) else { return nil }
                var el = rawEl
                AXUIElementSetMessagingTimeout(el, 0.045)

                var role = axString(el, kAXRoleAttribute) ?? ""
                var childLabel: String?
                if role == "AXStaticText" {
                    childLabel = axString(el, kAXValueAttribute) ?? axString(el, kAXTitleAttribute)
                }
                if !clickableRoles.contains(role) {
                    var cursor = el
                    for _ in 0..<2 {
                        var parentRef: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(cursor, kAXParentAttribute as CFString, &parentRef) == .success,
                              let parent = axElement(parentRef) else { break }
                        AXUIElementSetMessagingTimeout(parent, 0.04)
                        let parentRole = axString(parent, kAXRoleAttribute) ?? ""
                        cursor = parent
                        if clickableRoles.contains(parentRole) {
                            el = parent
                            role = parentRole
                            break
                        }
                    }
                }
                guard clickableRoles.contains(role), let rect = axRect(el) else { return nil }
                var matched = false
                if !needle.isEmpty {
                    let label = axLabel(for: el)
                    let title = axString(el, kAXTitleAttribute)
                    let desc = axString(el, kAXDescriptionAttribute)
                    matched = matchesTargetLabel(childLabel, needle: needle)
                        || matchesTargetLabel(label, needle: needle)
                        || matchesTargetLabel(title, needle: needle)
                        || matchesTargetLabel(desc, needle: needle)
                }
                let cx = rect.midX, cy = rect.midY
                if matched {
                    guard (10...420).contains(rect.width), (10...96).contains(rect.height),
                          rect.insetBy(dx: -14, dy: -14).contains(q) else { return nil }
                } else {
                    guard (10...280).contains(rect.width), (10...84).contains(rect.height),
                          rect.insetBy(dx: -12, dy: -12).contains(q),
                          hypot(cx - q.x, cy - q.y) <= 24 else { return nil }
                }
                let snapped = CGPoint(x: cx, y: primaryMaxY - cy)
                guard screenFrame.contains(snapped) else { return nil }
                return AXHit(point: snapped, matchedText: matched)
            }

            if let pid {
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.06)
                var hitRef: AXUIElement?
                if AXUIElementCopyElementAtPosition(appEl, Float(q.x), Float(q.y), &hitRef) == .success,
                   let el = hitRef, let hit = resolveHit(from: el) {
                    return hit
                }
            }
            let systemEl = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemEl, 0.06)
            var sysHitRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(systemEl, Float(q.x), Float(q.y), &sysHitRef) == .success,
               let el = sysHitRef {
                return resolveHit(from: el)
            }
            return nil
        }
    }

    private enum OCRResult: Sendable {
        case found(CGPoint)
        case notFound
        case timedOut
    }

    /// Runs Apple Vision OCR only after background warmup completes, on a focused ROI patch with a 550ms cap
    /// so ANE cold-reloads between turns can still finish accurately.
    private static func refineWithOCR(targetText: String, near approx: CGPoint,
                                      in image: CGImage, screenFrame: CGRect) async -> OCRResult {
        guard ocrState.withLock({ $0.ready }) else {
            warmOCR()
            return .timedOut
        }
        let needle = targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, needle.count <= 40,
              screenFrame.width > 0, screenFrame.height > 0 else { return .notFound }
        let imgW = Double(image.width), imgH = Double(image.height)
        guard imgW > 0, imgH > 0 else { return .notFound }

        let px = ((approx.x - screenFrame.minX) / screenFrame.width) * imgW
        let py = ((screenFrame.maxY - approx.y) / screenFrame.height) * imgH
        let hw = max(140.0, imgW * 0.14)
        let hh = max(90.0, imgH * 0.13)
        let x0 = floor(max(0, px - hw))
        let y0 = floor(max(0, py - hh))
        let x1 = ceil(min(imgW, px + hw))
        let y1 = ceil(min(imgH, py + hh))
        let cropRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard cropRect.width >= 16, cropRect.height >= 16,
              let cropped = image.cropping(to: cropRect) else { return .notFound }

        func runOCR(level: VNRequestTextRecognitionLevel, timeoutMs: Int) async -> OCRResult {
            let res: OCRResult? = await timed(milliseconds: timeoutMs) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = level
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                request.usesLanguageCorrection = false
                let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
                guard (try? handler.perform([request])) != nil,
                      let results = request.results, !results.isEmpty else { return .notFound }

                var best: (point: CGPoint, score: Double)?
                for obs in results {
                    guard let candidate = obs.topCandidates(1).first else { continue }
                    let text = candidate.string
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let box: CGRect
                    let exact: Bool
                    if trimmed.caseInsensitiveCompare(needle) == .orderedSame {
                        box = obs.boundingBox
                        exact = true
                    } else if let range = text.range(of: needle, options: .caseInsensitive),
                              let subBox = try? candidate.boundingBox(for: range)?.boundingBox {
                        box = subBox
                        exact = false
                    } else {
                        continue
                    }
                    let fullX = cropRect.minX + Double(box.midX) * cropRect.width
                    let fullY = cropRect.minY + (1.0 - Double(box.midY)) * cropRect.height
                    let appKitPt = CGPoint(
                        x: screenFrame.minX + (fullX / imgW) * screenFrame.width,
                        y: screenFrame.maxY - (fullY / imgH) * screenFrame.height
                    )
                    guard screenFrame.contains(appKitPt) else { continue }
                    let dist = hypot(appKitPt.x - approx.x, appKitPt.y - approx.y)
                    guard dist <= 145 else { continue }
                    let score = dist + (exact ? 0.0 : 28.0)
                    if best == nil || score < best!.score {
                        best = (appKitPt, score)
                    }
                }
                return best.map { .found($0.point) } ?? .notFound
            }
            return res ?? .timedOut
        }

        // Fast-first OCR (~15–40ms); only falls back to `.accurate` when `.fast` misses.
        let fast = await runOCR(level: .fast, timeoutMs: 140)
        if case .found = fast { return fast }
        return await runOCR(level: .accurate, timeoutMs: 380)
    }

    static func refinedLocation(for step: Step, app: NSRunningApplication?,
                                frame: ScreenFrame?, on screen: NSScreen) async throws -> LocateResult {
        func make(_ pt: CGPoint, _ src: LocateResult.Source, missed: Bool) -> LocateResult {
            let (nx, ny) = normalizedPoint(for: pt, on: screen)
            return LocateResult(point: pt, normX: nx, normY: ny, source: src, missedTargetText: missed)
        }
        let start = ContinuousClock.now
        let base = try location(x: step.x, y: step.y, on: screen)
        let clicking = [.click, .doubleClick, .rightClick].contains(step.action)
        guard clicking || step.action == .point || step.action == .circle else {
            return make(base, .raw, missed: false)
        }

        let targetText = step.targetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTargetText = !targetText.isEmpty

        guard hasTargetText, let image = frame?.image else {
            let hit = await refineWithAX(at: base, targetText: hasTargetText ? targetText : nil, app: app, on: screen)
            let src: LocateResult.Source = hit.map { $0.matchedText ? .axMatch : .axSnap } ?? .raw
            Perf.log.info("locate ms=\(Perf.ms(since: start)) src=\(src.rawValue, privacy: .public)")
            return make(hit?.point ?? base, src, missed: hasTargetText && !(hit?.matchedText ?? false))
        }

        // Give native AX a 35ms head start: matching a native button title avoids spinning up Vision OCR.
        let axGate = TimedGate<AXHit>()
        let axTask = Task {
            let hit = await refineWithAX(at: base, targetText: targetText, app: app, on: screen)
            axGate.finish(hit)
            return hit
        }
        let headStart = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(35))
            axGate.finish(nil)
        }
        let earlyAX = await withTaskCancellationHandler {
            let val = await withCheckedContinuation { axGate.attach($0) }
            headStart.cancel()
            return val
        } onCancel: {
            headStart.cancel()
            axTask.cancel()
            axGate.finish(nil)
        }
        if let earlyAX, earlyAX.matchedText {
            Perf.log.info("locate ms=\(Perf.ms(since: start)) src=ax_match")
            return make(earlyAX.point, .axMatch, missed: false)
        }

        // AX didn't confirm the text within 35ms: run Vision OCR while letting any in-flight AX finish.
        let ocrResult = await refineWithOCR(targetText: targetText, near: base, in: image, screenFrame: screen.frame)
        if case .found(let ocrPoint) = ocrResult {
            axTask.cancel()
            Perf.log.info("locate ms=\(Perf.ms(since: start)) src=ocr")
            return make(ocrPoint, .ocr, missed: false)
        }
        let fallback: AXHit?
        if let earlyAX {
            fallback = earlyAX
        } else {
            fallback = await axTask.value
        }
        if let fallback, fallback.matchedText {
            Perf.log.info("locate ms=\(Perf.ms(since: start)) src=ax_match")
            return make(fallback.point, .axMatch, missed: false)
        }
        let src: LocateResult.Source = fallback != nil ? .axSnap : .raw
        let timedOut: Bool
        if case .timedOut = ocrResult { timedOut = true } else { timedOut = false }
        Perf.log.info("locate ms=\(Perf.ms(since: start)) src=\(src.rawValue, privacy: .public) missed_text=\(!timedOut) ocr_timeout=\(timedOut)")
        return make(fallback?.point ?? base, src, missed: !timedOut)
    }

    // AppKit positions are bottom-up. Quartz events use the top of the main display.
    static func quartz(_ p: CGPoint) throws -> CGPoint {
        guard let primary = NSScreen.screens.first else { throw Notice("当前没有可用的屏幕。") }
        return CGPoint(x: p.x, y: primary.frame.maxY - p.y)
    }

    static func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: .cgSessionEventTap)
    }

    enum PointerFeedback {
        case move(CGPoint, speed: Double)
        case click(CGPoint, right: Bool)
        case scroll(CGPoint)
    }

    private static let eventError = Notice("无法创建输入事件，请检查设备控制权限。")

    private static func mouseEvent(_ kind: CGEventType, at position: CGPoint,
                                   right: Bool = false, count: Int64 = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: position,
                                  mouseButton: right ? .right : .left) else { throw eventError }
        event.setIntegerValueField(.mouseEventClickState, value: count)
        return event
    }

    private final class DisplayTicks: NSObject {
        let frames = AsyncStream<CFTimeInterval>.makeStream(bufferingPolicy: .bufferingNewest(1))

        @objc func tick(_ link: CADisplayLink) {
            frames.continuation.yield(link.targetTimestamp)
        }
    }

    // Sample one ease-in/out curve for travel, dragging and scrolling. Cap the
    // time advanced by a late frame so a busy main thread cannot cause a jump.
    private static func animate(on screen: NSScreen, duration: TimeInterval,
                                check: () throws -> Void,
                                update: (Double, Double) throws -> Void) async throws {
        let ticks = DisplayTicks()
        let link = screen.displayLink(target: ticks, selector: #selector(DisplayTicks.tick(_:)))
        let fps = Float(screen.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        let maxDelta = max(screen.minimumRefreshInterval, 1.0 / 60)
        var previous = CACurrentMediaTime()
        var elapsed = 0.0
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        for await timestamp in ticks.frames.stream {
            try check()
            elapsed += min(maxDelta, max(0, timestamp - previous))
            previous = timestamp
            let t = min(1, elapsed / duration)
            try update(t * t * (3 - 2 * t), 4 * t * (1 - t))
            if t == 1 { return }
        }
        throw CancellationError()
    }

    private static func glide(to target: CGPoint, on screen: NSScreen,
                              check: () throws -> Void,
                              onFeedback: (PointerFeedback) -> Void) async throws {
        let origin = NSEvent.mouseLocation
        let dx = target.x - origin.x
        let dy = target.y - origin.y
        let dist = hypot(dx, dy)
        if turboMode || dist < 6 {
            // Instant teleport with a 3-point synthetic comet streak so visual feedback stays crisp at 0ms latency.
            if dist >= 24 {
                let mid = CGPoint(x: (origin.x + target.x) * 0.5, y: (origin.y + target.y) * 0.5 + min(26, dist * 0.08))
                onFeedback(.move(origin, speed: 0.4))
                onFeedback(.move(mid, speed: 1.0))
            }
            post(try mouseEvent(.mouseMoved, at: try quartz(target)))
            onFeedback(.move(target, speed: 0))
            return
        }
        // Subtle organic arc perpendicular to the travel direction (gently bowed upward in AppKit coords).
        var nx = -dy / dist
        var ny = dx / dist
        if ny < 0 { nx = -nx; ny = -ny }
        let bow = min(46.0, dist * 0.11)
        let control = CGPoint(x: (origin.x + target.x) * 0.5 + nx * bow,
                              y: (origin.y + target.y) * 0.5 + ny * bow)
        let duration = min(0.17, max(0.065, 0.05 + dist / 8200))
        onFeedback(.move(origin, speed: 0))
        try await animate(on: screen, duration: duration, check: check) { u, speed in
            let inv = 1.0 - u
            let pt = CGPoint(
                x: inv * inv * origin.x + 2 * inv * u * control.x + u * u * target.x,
                y: inv * inv * origin.y + 2 * inv * u * control.y + u * u * target.y
            )
            post(try mouseEvent(.mouseMoved, at: try quartz(pt)))
            onFeedback(.move(pt, speed: speed))
        }
    }

    static func pointer(_ step: Step, at point: CGPoint, on screen: NSScreen,
                        check: (_ afterPress: Bool) throws -> Void,
                        onFeedback: (PointerFeedback) -> Void = { _ in }) async throws {
        let right = step.action == .rightClick
        switch step.action {
        case .scroll:
            guard let dy = step.dy, abs(dy) <= 1800, abs(dy) >= 1 else {
                throw ControlInterruption.invalidAction("滚动距离 dy 无效（需在 -1800..1800 且不为 0）。")
            }
            try await glide(to: point, on: screen, check: { try check(false) }, onFeedback: onFeedback)
            try check(false)
            let start = try quartz(point)
            onFeedback(.scroll(point))
            let total = Int32(-dy)
            if turboMode {
                let firstHalf = total / 2
                let secondHalf = total - firstHalf
                for delta in [firstHalf, secondHalf] where delta != 0 {
                    guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: delta, wheel2: 0, wheel3: 0) else { throw eventError }
                    event.location = start
                    post(event)
                }
                invalidatePrefetch()
                return
            }
            var sent: Int32 = 0
            let duration = min(0.20, 0.055 + abs(dy) / 7400)
            try await animate(on: screen, duration: duration, check: { try check(true) }) { progress, _ in
                // Round cumulative displacement so subpixel deltas never get lost.
                let position = Int32((Double(total) * progress).rounded())
                guard position != sent else { return }
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: position - sent, wheel2: 0, wheel3: 0) else { throw eventError }
                event.location = start
                post(event)
                sent = position
            }
        case .drag:
            let endPoint = try location(x: step.x2, y: step.y2, on: screen)
            try await glide(to: point, on: screen, check: { try check(false) }, onFeedback: onFeedback)
            try check(false)
            let start = try quartz(point)
            let up = try mouseEvent(.leftMouseUp, at: start)
            onFeedback(.click(point, right: false))
            post(try mouseEvent(.leftMouseDown, at: start))
            defer { post(up) }
            let dragDist = hypot(endPoint.x - point.x, endPoint.y - point.y)
            let duration = turboMode ? 0.045 : min(0.27, max(0.12, 0.09 + dragDist / 5600))
            try await animate(on: screen, duration: duration, check: { try check(true) }) { u, speed in
                let pt = CGPoint(x: point.x + u * (endPoint.x - point.x),
                                 y: point.y + u * (endPoint.y - point.y))
                let q = try quartz(pt)
                post(try mouseEvent(.leftMouseDragged, at: q))
                up.location = q
                onFeedback(.move(pt, speed: speed))
            }
            onFeedback(.click(endPoint, right: false))
        case .rightClick, .click, .doubleClick:
            try await glide(to: point, on: screen, check: { try check(false) }, onFeedback: onFeedback)
            try check(false)
            let start = try quartz(point)
            let count: Int64 = step.action == .doubleClick ? 2 : 1
            for index in 1...count {
                if index > 1 {
                    try await Task.sleep(for: .milliseconds(turboMode ? 24 : 65))
                    try check(true)
                }
                onFeedback(.click(point, right: right))
                let down = try mouseEvent(right ? .rightMouseDown : .leftMouseDown, at: start, right: right, count: index)
                let up = try mouseEvent(right ? .rightMouseUp : .leftMouseUp, at: start, right: right, count: index)
                post(down)
                post(up)
            }
        default: break
        }
        invalidatePrefetch()
    }

    static let shortcuts: [String: (CGKeyCode, CGEventFlags)] = [
        "cmd+a": (0, .maskCommand), "cmd+s": (1, .maskCommand), "cmd+f": (3, .maskCommand),
        "cmd+shift+f": (3, [.maskCommand, .maskShift]),
        "cmd+z": (6, .maskCommand), "cmd+shift+z": (6, [.maskCommand, .maskShift]),
        "cmd+x": (7, .maskCommand), "cmd+c": (8, .maskCommand), "cmd+v": (9, .maskCommand),
        "cmd+w": (13, .maskCommand), "cmd+r": (CGKeyCode(kVK_ANSI_R), .maskCommand),
        "cmd+t": (17, .maskCommand), "cmd+shift+t": (17, [.maskCommand, .maskShift]),
        "cmd+n": (45, .maskCommand), "cmd+shift+n": (45, [.maskCommand, .maskShift]),
        "cmd+h": (CGKeyCode(kVK_ANSI_H), .maskCommand), "cmd+m": (CGKeyCode(kVK_ANSI_M), .maskCommand),
        "cmd+,": (CGKeyCode(kVK_ANSI_Comma), .maskCommand),
        "cmd+l": (37, .maskCommand), "cmd++": (24, .maskCommand), "cmd+-": (27, .maskCommand),
        "cmd+0": (29, .maskCommand),
        "cmd+[": (CGKeyCode(kVK_ANSI_LeftBracket), .maskCommand),
        "cmd+]": (CGKeyCode(kVK_ANSI_RightBracket), .maskCommand),
        "ctrl+tab": (48, .maskControl), "ctrl+shift+tab": (48, [.maskControl, .maskShift]),
        "return": (36, []), "enter": (36, []), "shift+return": (36, .maskShift),
        "escape": (53, []), "esc": (53, []),
        "tab": (48, []), "shift+tab": (48, .maskShift), "space": (49, []),
        "delete": (51, []), "backspace": (51, []), "del": (117, []), "forwarddelete": (117, []),
        "left": (123, []), "right": (124, []), "up": (126, []), "down": (125, []),
        "home": (115, []), "end": (119, []), "pageup": (116, []), "pagedown": (121, [])
    ]

    static let keyCodes: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "-": CGKeyCode(kVK_ANSI_Minus), "=": CGKeyCode(kVK_ANSI_Equal), "+": CGKeyCode(kVK_ANSI_Equal),
        "[": CGKeyCode(kVK_ANSI_LeftBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        "\\": CGKeyCode(kVK_ANSI_Backslash), ";": CGKeyCode(kVK_ANSI_Semicolon),
        "'": CGKeyCode(kVK_ANSI_Quote), ",": CGKeyCode(kVK_ANSI_Comma),
        ".": CGKeyCode(kVK_ANSI_Period), "/": CGKeyCode(kVK_ANSI_Slash), "`": CGKeyCode(kVK_ANSI_Grave),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return),
        "escape": CGKeyCode(kVK_Escape), "esc": CGKeyCode(kVK_Escape),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "delete": CGKeyCode(kVK_Delete), "backspace": CGKeyCode(kVK_Delete),
        "del": CGKeyCode(kVK_ForwardDelete), "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "insert": CGKeyCode(kVK_Help), "help": CGKeyCode(kVK_Help),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp), "pagedown": CGKeyCode(kVK_PageDown),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3),
        "f4": CGKeyCode(kVK_F4), "f5": CGKeyCode(kVK_F5), "f6": CGKeyCode(kVK_F6),
        "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8), "f9": CGKeyCode(kVK_F9),
        "f10": CGKeyCode(kVK_F10), "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12)
    ]

    private static let asciiKeyMap: [Character: (CGKeyCode, CGEventFlags)] = [
        "a": (CGKeyCode(kVK_ANSI_A), []), "b": (CGKeyCode(kVK_ANSI_B), []), "c": (CGKeyCode(kVK_ANSI_C), []),
        "d": (CGKeyCode(kVK_ANSI_D), []), "e": (CGKeyCode(kVK_ANSI_E), []), "f": (CGKeyCode(kVK_ANSI_F), []),
        "g": (CGKeyCode(kVK_ANSI_G), []), "h": (CGKeyCode(kVK_ANSI_H), []), "i": (CGKeyCode(kVK_ANSI_I), []),
        "j": (CGKeyCode(kVK_ANSI_J), []), "k": (CGKeyCode(kVK_ANSI_K), []), "l": (CGKeyCode(kVK_ANSI_L), []),
        "m": (CGKeyCode(kVK_ANSI_M), []), "n": (CGKeyCode(kVK_ANSI_N), []), "o": (CGKeyCode(kVK_ANSI_O), []),
        "p": (CGKeyCode(kVK_ANSI_P), []), "q": (CGKeyCode(kVK_ANSI_Q), []), "r": (CGKeyCode(kVK_ANSI_R), []),
        "s": (CGKeyCode(kVK_ANSI_S), []), "t": (CGKeyCode(kVK_ANSI_T), []), "u": (CGKeyCode(kVK_ANSI_U), []),
        "v": (CGKeyCode(kVK_ANSI_V), []), "w": (CGKeyCode(kVK_ANSI_W), []), "x": (CGKeyCode(kVK_ANSI_X), []),
        "y": (CGKeyCode(kVK_ANSI_Y), []), "z": (CGKeyCode(kVK_ANSI_Z), []),
        "A": (CGKeyCode(kVK_ANSI_A), .maskShift), "B": (CGKeyCode(kVK_ANSI_B), .maskShift), "C": (CGKeyCode(kVK_ANSI_C), .maskShift),
        "D": (CGKeyCode(kVK_ANSI_D), .maskShift), "E": (CGKeyCode(kVK_ANSI_E), .maskShift), "F": (CGKeyCode(kVK_ANSI_F), .maskShift),
        "G": (CGKeyCode(kVK_ANSI_G), .maskShift), "H": (CGKeyCode(kVK_ANSI_H), .maskShift), "I": (CGKeyCode(kVK_ANSI_I), .maskShift),
        "J": (CGKeyCode(kVK_ANSI_J), .maskShift), "K": (CGKeyCode(kVK_ANSI_K), .maskShift), "L": (CGKeyCode(kVK_ANSI_L), .maskShift),
        "M": (CGKeyCode(kVK_ANSI_M), .maskShift), "N": (CGKeyCode(kVK_ANSI_N), .maskShift), "O": (CGKeyCode(kVK_ANSI_O), .maskShift),
        "P": (CGKeyCode(kVK_ANSI_P), .maskShift), "Q": (CGKeyCode(kVK_ANSI_Q), .maskShift), "R": (CGKeyCode(kVK_ANSI_R), .maskShift),
        "S": (CGKeyCode(kVK_ANSI_S), .maskShift), "T": (CGKeyCode(kVK_ANSI_T), .maskShift), "U": (CGKeyCode(kVK_ANSI_U), .maskShift),
        "V": (CGKeyCode(kVK_ANSI_V), .maskShift), "W": (CGKeyCode(kVK_ANSI_W), .maskShift), "X": (CGKeyCode(kVK_ANSI_X), .maskShift),
        "Y": (CGKeyCode(kVK_ANSI_Y), .maskShift), "Z": (CGKeyCode(kVK_ANSI_Z), .maskShift),
        "0": (CGKeyCode(kVK_ANSI_0), []), "1": (CGKeyCode(kVK_ANSI_1), []), "2": (CGKeyCode(kVK_ANSI_2), []),
        "3": (CGKeyCode(kVK_ANSI_3), []), "4": (CGKeyCode(kVK_ANSI_4), []), "5": (CGKeyCode(kVK_ANSI_5), []),
        "6": (CGKeyCode(kVK_ANSI_6), []), "7": (CGKeyCode(kVK_ANSI_7), []), "8": (CGKeyCode(kVK_ANSI_8), []),
        "9": (CGKeyCode(kVK_ANSI_9), []),
        ")": (CGKeyCode(kVK_ANSI_0), .maskShift), "!": (CGKeyCode(kVK_ANSI_1), .maskShift), "@": (CGKeyCode(kVK_ANSI_2), .maskShift),
        "#": (CGKeyCode(kVK_ANSI_3), .maskShift), "$": (CGKeyCode(kVK_ANSI_4), .maskShift), "%": (CGKeyCode(kVK_ANSI_5), .maskShift),
        "^": (CGKeyCode(kVK_ANSI_6), .maskShift), "&": (CGKeyCode(kVK_ANSI_7), .maskShift), "*": (CGKeyCode(kVK_ANSI_8), .maskShift),
        "(": (CGKeyCode(kVK_ANSI_9), .maskShift),
        "-": (CGKeyCode(kVK_ANSI_Minus), []), "_": (CGKeyCode(kVK_ANSI_Minus), .maskShift),
        "=": (CGKeyCode(kVK_ANSI_Equal), []), "+": (CGKeyCode(kVK_ANSI_Equal), .maskShift),
        "[": (CGKeyCode(kVK_ANSI_LeftBracket), []), "{": (CGKeyCode(kVK_ANSI_LeftBracket), .maskShift),
        "]": (CGKeyCode(kVK_ANSI_RightBracket), []), "}": (CGKeyCode(kVK_ANSI_RightBracket), .maskShift),
        "\\": (CGKeyCode(kVK_ANSI_Backslash), []), "|": (CGKeyCode(kVK_ANSI_Backslash), .maskShift),
        ";": (CGKeyCode(kVK_ANSI_Semicolon), []), ":": (CGKeyCode(kVK_ANSI_Semicolon), .maskShift),
        "'": (CGKeyCode(kVK_ANSI_Quote), []), "\"": (CGKeyCode(kVK_ANSI_Quote), .maskShift),
        ",": (CGKeyCode(kVK_ANSI_Comma), []), "<": (CGKeyCode(kVK_ANSI_Comma), .maskShift),
        ".": (CGKeyCode(kVK_ANSI_Period), []), ">": (CGKeyCode(kVK_ANSI_Period), .maskShift),
        "/": (CGKeyCode(kVK_ANSI_Slash), []), "?": (CGKeyCode(kVK_ANSI_Slash), .maskShift),
        "`": (CGKeyCode(kVK_ANSI_Grave), []), "~": (CGKeyCode(kVK_ANSI_Grave), .maskShift),
        " ": (CGKeyCode(kVK_Space), []), "\t": (CGKeyCode(kVK_Tab), [])
    ]

    static func parseShortcut(_ name: String) -> (CGKeyCode, CGEventFlags)? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let hit = shortcuts[normalized] { return hit }
        var rest = normalized[...]
        var flags: CGEventFlags = []
        let prefixes: [(String, CGEventFlags)] = [
            ("cmd+", .maskCommand), ("command+", .maskCommand), ("meta+", .maskCommand), ("super+", .maskCommand),
            ("ctrl+", .maskControl), ("control+", .maskControl),
            ("opt+", .maskAlternate), ("option+", .maskAlternate), ("alt+", .maskAlternate),
            ("shift+", .maskShift)
        ]
        var matched = true
        while matched {
            matched = false
            for (prefix, flag) in prefixes where rest.hasPrefix(prefix) {
                flags.insert(flag)
                rest = rest.dropFirst(prefix.count)
                matched = true
                break
            }
        }
        guard let code = keyCodes[String(rest)] else { return nil }
        return (code, flags)
    }

    private static func sendKey(_ code: CGKeyCode, flags: CGEventFlags = [], text: [UInt16] = []) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw eventError }
        for event in [down, up] {
            event.flags = flags
            if !text.isEmpty { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            post(event)
        }
    }

    static func key(_ name: String) throws {
        guard let (code, flags) = parseShortcut(name) else {
            throw ControlInterruption.invalidAction("无法识别快捷键「\(name)」，请检查键名格式（如 ctrl+c、cmd+v、return）。")
        }
        try sendKey(code, flags: flags)
    }

    /// Lossless text input engine: uses hardware US-ANSI keycodes for pure ASCII in remote/VM windows,
    /// atomic clipboard paste (save -> transient write -> Cmd+V -> restore) for CJK/multi-line/long text
    /// in native macOS apps, and CGEvent Unicode fallback when needed.
    static func type(_ value: String, check: () throws -> Void) async throws {
        let normalized = value
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty, normalized.utf16.count <= 16000 else {
            throw ControlInterruption.invalidAction("输入文本为空或过长，请调整后再试。")
        }

        let hasNonASCII = normalized.unicodeScalars.contains { !$0.isASCII }
        let hasNewline = normalized.contains("\n")
        let frontApp = NSWorkspace.shared.frontmostApplication
        let isRemoteOrVM = AppPolicy.isRemoteOrVM(frontApp?.bundleIdentifier ?? "")

        if isRemoteOrVM && !hasNonASCII && !hasNewline {
            for ch in normalized {
                try check()
                if let (code, flags) = asciiKeyMap[ch] {
                    try sendKey(code, flags: flags, text: Array(ch.utf16))
                } else {
                    try sendKey(0, text: Array(ch.utf16))
                }
                try await Task.sleep(for: .milliseconds(turboMode ? 2 : 4))
            }
            return
        }

        let useAtomicPaste = hasNonASCII || hasNewline || normalized.count > 12

        if useAtomicPaste {
            try check()
            let pb = NSPasteboard.general
            let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
                var dict: [NSPasteboard.PasteboardType: Data] = [:]
                for t in item.types {
                    if let d = item.data(forType: t) { dict[t] = d }
                }
                return dict
            }

            let beforeVal = await focusedFieldValue(in: frontApp)

            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString(normalized, forType: .string)
            // Mark as transient so clipboard history managers (Raycast/Paste/Alfred) ignore it.
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pb.writeObjects([item])
            let expectedChangeCount = pb.changeCount

            try sendKey(9, flags: .maskCommand) // Cmd+V
            try await Task.sleep(for: .milliseconds(55))

            // Restore user's original clipboard after target app reads the pasteboard.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                let cur = NSPasteboard.general
                guard cur.changeCount == expectedChangeCount else { return }
                cur.clearContents()
                if !savedItems.isEmpty {
                    let restored: [NSPasteboardItem] = savedItems.map { dict in
                        let pi = NSPasteboardItem()
                        for (t, d) in dict { pi.setData(d, forType: t) }
                        return pi
                    }
                    cur.writeObjects(restored)
                }
            }

            // If AX reports the field remained completely unchanged and non-multiline, fall back to direct Unicode typing.
            if !hasNewline, let beforeVal, let afterVal = await focusedFieldValue(in: frontApp), afterVal == beforeVal {
                Perf.log.info("type_fallback=unicode reason=paste_unchanged")
            } else {
                return
            }
        }

        let lines = normalized.components(separatedBy: "\n")
        var buffer: [UInt16] = []
        buffer.reserveCapacity(20)
        for (lineIdx, line) in lines.enumerated() {
            if lineIdx > 0 {
                try check()
                try sendKey(36, flags: .maskShift) // Shift+Return inserts a line break safely without submitting forms/chats.
                try await Task.sleep(for: .milliseconds(6))
            }
            var rest = line[...]
            while !rest.isEmpty {
                try check()
                buffer.removeAll(keepingCapacity: true)
                while let ch = rest.first, buffer.count + ch.utf16.count <= 20 {
                    buffer.append(contentsOf: ch.utf16)
                    rest.removeFirst()
                }
                guard !buffer.isEmpty else { throw Notice("这段文字里有无法模拟输入的字符。") }
                try sendKey(0, text: buffer)
                if !rest.isEmpty { try await Task.sleep(for: .milliseconds(turboMode ? 1 : 4)) }
            }
        }
    }

    static func checkTarget(_ app: NSRunningApplication?, allowAppSwitch: Bool = false) throws {
        guard canControl else { throw Notice("设备控制权限已关闭，已停止操作。") }
        let front = NSWorkspace.shared.frontmostApplication
        guard let front, front.processIdentifier != getpid() else {
            throw ControlInterruption.appChanged(front)
        }
        if !allowAppSwitch {
            guard let app, app == front else {
                throw ControlInterruption.appChanged(front)
            }
        }
        let bundle = (front.bundleIdentifier ?? "").lowercased()
        if AppPolicy.blocksLaunch(bundle) {
            throw Notice("无需操作轻羽自身，请操作目标应用窗口。")
        }
    }

    // Only a whole, unambiguous launch command can skip the screenshot and model round trip.
    nonisolated static func launchTarget(for request: String) async -> String? {
        guard let match = request.wholeMatch(of: #/(?:请)?(?:帮我)?(?:打开|启动|切到|切换到)\s*(.+?)[。！!？?]?/#) else {
            return nil
        }
        let name = match.1.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return await appIndex.lookup(name)
    }

    // Only complete, unambiguous homepage requests bypass the screen-driven workflow.
    static func chromeSite(for request: String) -> String? {
        guard let match = request.wholeMatch(of: #/(?i)(?:请)?(?:帮我)?\s*(?:在|用|使用|通过)?\s*(?:(?:google\s*)?chrome(?:浏览器)?|谷歌浏览器)\s*(?:上|中|里)?\s*(?:帮我)?(?:打开|访问)\s*(?:https:\/\/)?(youtube|[a-z0-9.-]+\.[a-z]{2,})\/?[。！!？?]?/#) else { return nil }
        return String(match.1)
    }

    static func homepage(for site: String) throws -> URL {
        let host = site.lowercased() == "youtube" ? "www.youtube.com" : site.lowercased()
        guard host.wholeMatch(of: #/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}/#) != nil,
              let url = URL(string: "https://\(host)/") else {
            throw Notice("请提供网站首页域名，例如 youtube.com。")
        }
        return url
    }

    private static func normalizeBundleID(_ raw: String) async -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "com.apple.systemsettings", "com.apple.preferences", "system settings", "系统设置", "设置":
            return "com.apple.systempreferences"
        default:
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) != nil {
                return trimmed
            }
            return await appIndex.lookup(trimmed) ?? trimmed
        }
    }

    static func open(_ id: String, site: String? = nil) async throws -> (name: String, bundleID: String) {
        let resolvedID = await normalizeBundleID(id)
        if AppPolicy.blocksLaunch(resolvedID) {
            throw Notice("无需重复打开轻羽自身。")
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: resolvedID) else {
            throw ControlInterruption.invalidAction("未找到可打开的应用「\(id)」，请改用正确的 bundle ID 或直接在当前画面操作。")
        }
        let config = NSWorkspace.OpenConfiguration()
        if let site {
            guard resolvedID == chromeBundle else { throw Notice("请指定使用 Chrome 打开网站。") }
            let destination = try homepage(for: site)
            let app = try await NSWorkspace.shared.open([destination], withApplicationAt: url, configuration: config)
            return (app.localizedName ?? "Chrome", resolvedID)
        }
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        return (app.localizedName ?? resolvedID, resolvedID)
    }

    static func openWebsite(_ site: String) async throws -> String {
        let destination = try homepage(for: site)
        let config = NSWorkspace.OpenConfiguration()
        let app = try await NSWorkspace.shared.open(destination, configuration: config)
        return app.localizedName ?? "浏览器"
    }

    @discardableResult
    static func waitForFrontmost(_ bundleID: String, maxMilliseconds: Int = 4500) async throws -> NSRunningApplication {
        func matches(_ app: NSRunningApplication?) -> NSRunningApplication? {
            guard let app, app.isFinishedLaunching,
                  app.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame else { return nil }
            return app
        }
        if let app = matches(NSWorkspace.shared.frontmostApplication) {
            return app
        }
        let gate = TimedGate<Bool>()
        let center = NSWorkspace.shared.notificationCenter
        let observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                          object: nil, queue: .main) { note in
            let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if matches(activated) != nil || matches(NSWorkspace.shared.frontmostApplication) != nil {
                    gate.finish(true)
                }
            }
        }
        defer { center.removeObserver(observer) }

        // Re-check after registering the observer and poll gently in case `isFinishedLaunching` flips after activation.
        if let app = matches(NSWorkspace.shared.frontmostApplication) {
            return app
        }
        let deadline = ContinuousClock.now + .milliseconds(maxMilliseconds)
        let watcher = Task { @MainActor in
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(60))
                if Task.isCancelled { return }
                if matches(NSWorkspace.shared.frontmostApplication) != nil {
                    gate.finish(true)
                    return
                }
            }
            gate.finish(false)
        }
        let ready = await withTaskCancellationHandler {
            let ok = await withCheckedContinuation { gate.attach($0) }
            watcher.cancel()
            return ok ?? false
        } onCancel: {
            watcher.cancel()
            gate.finish(false)
        }
        try Task.checkCancellation()
        guard ready, let found = matches(NSWorkspace.shared.frontmostApplication) else {
            throw Notice("应用尚未切到前台，已暂停操作。")
        }
        try await Task.sleep(for: .milliseconds(15))
        return found
    }
}
