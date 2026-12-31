import Foundation
import Testing
import SwiftUI
import AVFoundation
import MemebooruCore
import MemebooruPlatformApple
@testable import Memebooru

/// Counts calls from the media pool.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    var value: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

@MainActor
@Suite(.serialized) struct MediaLoaderTests {
    nonisolated private static func image() -> PlatformImage {
        #if os(macOS)
        NSImage(size: NSSize(width: 2, height: 1))
        #else
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 1)).image { _ in }
        #endif
    }

    @Test func requestsForOneKeyShareOneJob() async {
        let loader = MediaLoader()
        let calls = Counter()
        let tasks = (0..<20).map { _ in
            Task { await loader.image("k") { calls.bump(); Thread.sleep(forTimeInterval: 0.05); return Self.image() } != nil }
        }
        var results: [Bool] = []
        for t in tasks { results.append(await t.value) }
        #expect(results.allSatisfy { $0 } && results.count == 20)
        #expect(calls.value == 1)
        #expect(loader.cached("k") != nil)
        _ = await loader.image("k") { calls.bump(); return nil }      // cached: not made again
        #expect(calls.value == 1)
    }

    @Test func aFailureIsRetriedOnceThenLeftAlone() async {
        let loader = MediaLoader()
        let calls = Counter()
        for _ in 0..<5 { _ = await loader.image("bad") { calls.bump(); return nil } }
        #expect(calls.value == 2)
        loader.forgetAll()                                             // a new collection: try again
        _ = await loader.image("bad") { calls.bump(); return nil }
        #expect(calls.value == 3)
    }

    @Test func resettingWhileADecoderRunsSeparatesSameKeyRequests() async {
        let loader = MediaLoader()
        let started = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let old = Task { @MainActor in
            await loader.image("poster") {
                started.continuation.yield(())
                started.continuation.finish()
                _ = release.wait(timeout: .now() + 5)
                return Self.image()
            } != nil
        }
        for await _ in started.stream { break }
        loader.forgetAll()
        let calls = Counter()
        let result = await loader.image("poster") { calls.bump(); return nil }
        release.signal()
        #expect(result == nil)
        #expect(calls.value == 1)
        #expect(await old.value == false)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            MediaLoader.queue.addBarrierBlock { c.resume() }
        }
        await Task.yield()
        #expect(loader.cached("poster") == nil)
        let retry = await loader.image("poster") { Self.image() }
        #expect(retry != nil)
    }

    @Test func scrolledAwayRequestsLeaveTheQueue() async throws {
        let loader = MediaLoader()
        let gate = DispatchSemaphore(value: 0)
        // Occupy the whole pool.
        let busy = (0..<MediaLoader.queue.maxConcurrentOperationCount).map { i in
            Task { @MainActor in await loader.image("busy\(i)") { gate.wait(); return Self.image() } }
        }
        try await Task.sleep(for: .milliseconds(200))
        let made = Counter()
        let wanted = Task { @MainActor in await loader.image("offscreen") { made.bump(); return Self.image() } }
        try await Task.sleep(for: .milliseconds(100))
        wanted.cancel()                                                // the view went away
        #expect(await wanted.value == nil)
        for _ in busy { gate.signal() }
        for t in busy { _ = await t.value }
        while MediaLoader.queue.operationCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(made.value == 0)
    }

    /// The freeze we had: every shared thread blocked on a frame that needed a shared thread itself.
    /// Many video frames at once must all arrive.
    @Test(.timeLimit(.minutes(1))) func manyVideoFramesAtOnceDontFreeze() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mb-frames-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("v.mp4")
        try await Self.writeTestVideo(to: video)        // AVFoundation: no ffmpeg needed, works on iOS too

        let probe = AppleVideoProbe()
        // Straight from Swift concurrency's own threads, far more than there are of them.
        let n = ProcessInfo.processInfo.activeProcessorCount * 4
        let ok = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<n { group.addTask { (try? probe.frame(video, at: 0.5, maxSide: 64)) != nil } }
            var n = 0
            for await r in group where r { n += 1 }
            return n
        }
        #expect(ok == n)

        // And through the loader, as the screens ask for them.
        let loader = MediaLoader()
        let tasks = (0..<n).map { i in
            Task { await loader.image("v\(i)") { (try? probe.frame(video, at: 0.5, maxSide: 64)).map { _ in Self.image() } } != nil }
        }
        var images = 0
        for t in tasks where await t.value { images += 1 }
        #expect(images == n)
    }

    @Test(arguments: [0, 6, 250, 1001])
    func pausedVideoUsesFirstVisibleFrameAndNeverAnotherFilesPoster(delayMs: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeTestVideo(to: url, delayMs: delayMs)
        let loader = MediaLoader()
        let image = await loader.prepareFirstFrame(url, sha: "clip")
        let frame = try #require(image)
        #expect(loader.firstFrame("clip") != nil)
        let pixel = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        pixel.draw(frame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let gray = try #require(pixel.data).load(as: UInt8.self)
        #expect(gray < 6)   // At 10% the gallery poster is already at 24.
        #expect(loader.firstFrame("other") == nil)
        loader.forgetAll()
        #expect(loader.firstFrame("clip") == nil)
    }

    @Test func videoCropTrimAndUndoKeepTheOriginalAcrossCommit() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        guard f.library.canConvert else { return }
        let url = f.dir.deletingLastPathComponent().appendingPathComponent("source.mp4")
        try await Self.writeTestVideo(to: url)
        let staging = f.staging
        let item = try await MediaLoader.run { Result { try staging.add(file: url, source: "test") } }.get()
        let edit = MediaEdit(crop: PixelRect(x: 10, y: 20, width: 240, height: 160),
                             trim: TimeRange(startMs: 300, endMs: 1400))
        f.library.reloadStaging()
        f.library.applyEdit(.staged(item.id), edit)
        try await f.eventually("crop and trim") { f.library.busy == nil }
        #expect(f.library.errorMessage == nil)
        let draft = try #require(f.library.stagedItems.first)
        #expect(draft.edit == edit)
        #expect(draft.info.width == 240 && draft.info.height == 160)
        #expect(abs((draft.info.durationMs ?? 0) - 1100) <= 100)
        let post = try await MediaLoader.run { Result { try staging.commit(item.id) } }.get()
        let files = f.library.formats(of: post.id)
        #expect(files.primary?.edit == edit && files.original?.sha256 == item.sha256)
        f.library.applyEdit(.meme(post.id), nil)
        try await f.eventually("video undo") { f.library.busy == nil }
        #expect(f.library.errorMessage == nil)
        let restored = try #require(f.library.primaryAsset(of: post.id))
        #expect(restored.width == 320 && restored.height == 240 && restored.edit == nil)
        let actual = try #require(f.library.fileURL(restored))
        #expect(try Data(contentsOf: actual) == Data(contentsOf: url))
    }

    @Test func trimPreviewIgnoresEndOfAnEarlierAudition() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeTestVideo(to: url)
        let preview = TrimPreview()
        defer { preview.stop() }
        preview.play(url, range: TimeRange(startMs: 200, endMs: 400))
        let first = try #require(preview.player.currentItem)
        preview.play(url, range: TimeRange(startMs: 500, endMs: 1400))
        let second = try #require(preview.player.currentItem)
        preview.ended(first)
        #expect(preview.playingRange == TimeRange(startMs: 500, endMs: 1400))
        #expect(preview.playing && preview.player.currentItem === second)
        #expect(preview.playhead == 500)
        #expect(second.forwardPlaybackEndTime == CMTime(value: 1400, timescale: 1000))
        preview.ended(second)
        #expect(preview.playingRange == nil)
        #expect(!preview.playing && preview.player.currentItem == nil && preview.playhead == nil)
    }

    #if os(macOS)
    @MainActor @Test func openingPausedVideoLoadsItsOwnFrameWithoutPrefetch() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let url = f.dir.appendingPathComponent("cold.mp4")
        try await Self.writeTestVideo(to: url, delayMs: 6)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 320, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView = NSHostingView(rootView: MediaPlayer(url: url, frameKey: "cold").environment(f.library))
        window.orderBack(nil)
        try await f.eventually("the viewer to fetch its own poster") { f.library.loader.firstFrame("cold") != nil }
    }

    @Test func coveredPlayerPausesAndOnlyTheVisibleClipResumes() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let first = f.dir.appendingPathComponent("first.mp4"), next = f.dir.appendingPathComponent("next.mp4")
        try await Self.writeTestVideo(to: first)
        try FileManager.default.copyItem(at: first, to: next)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 320, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil); window.contentView = nil }
        let card = { (url: URL, covered: Bool) in
            MediaPlayer(url: url, autoplay: true).disabled(covered).environment(f.library)
        }
        let host = NSHostingView(rootView: card(first, false))
        window.contentView = host
        window.orderBack(nil)
        func player(in view: NSView) -> AVPlayer? {
            if let player = (view.layer as? AVPlayerLayer)?.player { return player }
            for child in view.subviews { if let p = player(in: child) { return p } }
            return nil
        }
        try await f.eventually("first clip to play") { player(in: host)?.rate == 1 }
        let original = try #require(player(in: host))
        host.rootView = card(first, true)  // DetailNavigator leaves the previous card mounted.
        try await f.eventually("covered clip to pause") { original.rate == 0 }
        host.rootView = card(first, false)
        try await f.eventually("the same player to resume") { original.rate == 1 }
        host.rootView = card(next, false)
        try await f.eventually("only the next clip to play") {
            guard let active = player(in: host), active !== original else { return false }
            let url = (active.currentItem?.asset as? AVURLAsset)?.url
            return original.rate == 0 && active.rate == 1 && url?.lastPathComponent == next.lastPathComponent
        }
    }
    #endif

    @MainActor @Test func missingPreviewCanBeRetried() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        guard f.library.canConvert else { return }
        let asset = Asset(memeID: MemeID(), role: .primary, sha256: String(repeating: "a", count: 64),
                          ext: "webm", mime: "video/webm", bytes: 1)
        let preview = try #require(f.library.previewURL(asset))
        f.library.requestPreview(asset)
        try await f.eventually("failed preview") { f.library.failedPreviews.contains(preview) }
        let source = try #require(f.library.fileURL(asset))
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await Self.writeTestVideo(to: source)
        f.library.requestPreview(asset)
        #expect(!f.library.failedPreviews.contains(preview))
        try await f.eventually("retry") { f.library.playableURL(for: asset) == preview }
    }

    /// A 2-second 320×240 H.264 MP4 (20 frames of changing grey).
    nonisolated private static func writeTestVideo(to url: URL, delayMs: Int = 0) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320,
            kCVPixelBufferHeightKey as String: 240])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<20 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            let b = try #require(buffer)
            CVPixelBufferLockBaseAddress(b, [])
            memset(CVPixelBufferGetBaseAddress(b), Int32(i * 12), CVPixelBufferGetDataSize(b))
            CVPixelBufferUnlockBaseAddress(b, [])
            #expect(adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(i * 100 + delayMs), timescale: 1000)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
    }

    @Test func pixelSizeReadsTheHeaderAndTurnsRotatedPhotos() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mb-px-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plain = dir.appendingPathComponent("a.png"), turned = dir.appendingPathComponent("b.jpg")
        try AppFixture.png(width: 300, height: 100).write(to: plain)
        try AppFixture.png(width: 300, height: 100, orientation: 6).write(to: turned)   // a phone photo held upright
        #expect(MediaLoader.pixelSize(plain) == CGSize(width: 300, height: 100))
        #expect(MediaLoader.pixelSize(turned) == CGSize(width: 100, height: 300))
        let notAPicture = dir.appendingPathComponent("c.png")
        try Data("not a picture".utf8).write(to: notAPicture)
        #expect(MediaLoader.pixelSize(notAPicture) == nil)
        #expect(MediaLoader.pixelSize(dir.appendingPathComponent("missing.png")) == nil)
    }
}

#if os(macOS)
@MainActor
@Suite struct SwipeBackTests {
    @Test func onlyHorizontalSwipesInsideTheCurrentPageCanGoBack() throws {
        let frame = NSRect(x: -3000, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let other = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let page = NSView(frame: NSRect(x: 100, y: 0, width: 300, height: 250))
        try #require(window.contentView).addSubview(page)
        let coordinator = SwipeTracker.Coordinator()
        var ends: [Bool] = []
        coordinator.bind(SwipeTracker(page: ObjectIdentifier(page), onChanged: { _ in }, onEnded: { ends.append($0) }))
        func begin(_ target: NSWindow, x: CGFloat = 150, y: CGFloat = 150, dy: CGFloat = 0, precise: Bool = true) -> Bool {
            coordinator.consume(.began, dx: 80, dy: dy, precise: precise, window: target, location: NSPoint(x: x, y: y), in: page)
        }
        #expect(!begin(other))
        #expect(!begin(window, x: 50))   // sidebar
        #expect(!begin(window, y: 270))  // header
        #expect(!begin(window, dy: 90))
        #expect(!begin(window, precise: false))
        #expect(begin(window))
        #expect(coordinator.consume(.cancelled, dx: 0, dy: 0, precise: true, window: window, location: .zero, in: page))
        #expect(ends == [false])
        #expect(begin(window))
        #expect(coordinator.consume(.ended, dx: 0, dy: 0, precise: true, window: window, location: .zero, in: page))
        #expect(ends == [false, true])
    }

    @Test func changingOrClosingThePageDropsThePreviousGesture() throws {
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let page = try #require(window.contentView)
        let coordinator = SwipeTracker.Coordinator()
        var pops = 0
        func show(_ id: ObjectIdentifier?) {
            coordinator.bind(SwipeTracker(page: id, onChanged: { _ in }, onEnded: { if $0 { pops += 1 } }))
        }
        func event(_ phase: NSEvent.Phase, dx: CGFloat = 0, dy: CGFloat = 0) -> Bool {
            coordinator.consume(phase, dx: dx, dy: dy, precise: true, window: window, location: NSPoint(x: 50, y: 50), in: page)
        }
        show(ObjectIdentifier(page))
        #expect(event(.began, dx: 80))
        show(ObjectIdentifier(window))
        #expect(!event(.ended))
        #expect(event(.began, dx: 80))
        show(nil)
        #expect(!event(.began, dx: 80))
        show(ObjectIdentifier(page))
        #expect(!event(.changed, dy: 40))
        #expect(!event(.ended))
        #expect(event(.began, dx: 80))
        #expect(!event(.began, dy: 40))
        #expect(!event(.changed, dy: 40))
        #expect(!event(.ended))
        #expect(pops == 0)
    }
}
#endif

@MainActor
@Suite struct LayoutMathTests {
    @Test func panningTheZoomedCropOutOfTheCanvasHasNoInvertedGrid() {
        #expect(CropEditor.gridLines(origin: -1_000, extent: 120, scale: 10, pixels: 64) == nil)
        #expect(CropEditor.gridLines(origin: 200, extent: 120, scale: 10, pixels: 64) == nil)
        #expect(CropEditor.gridLines(origin: 125, extent: 120, scale: 10, pixels: 64) == nil)
        #expect(CropEditor.gridLines(origin: -18, extent: 120, scale: 10, pixels: 64) == (1...14))
        #expect(CropEditor.gridLines(origin: 0, extent: 120, scale: 10, pixels: 5) == (0...5))
    }

    @Test func croppingPreservesPreviousTrimIfDurationCouldNotBeRead() {
        let saved = TimeRange(startMs: 100, endMs: 900)
        let all = TimeRange(startMs: 0, endMs: 1000)
        #expect(CropEditor.trimToKeep(all, duration: 0, previous: saved) == saved)
        #expect(CropEditor.trimToKeep(all, duration: 1000, previous: saved) == nil)
        #expect(CropEditor.trimToKeep(saved, duration: 1000, previous: nil) == saved)
    }

    @Test func trimHandleCanReachTheExactEndAndSkipsZeroWidth() {
        // 100 / (100 / 11) rounds down to 10 on the old path.
        #expect(TrimBar.time(at: 100, width: 100, duration: 11) == 11)
        #expect(TrimBar.time(at: -1, width: 100, duration: 29) == 0)
        #expect(TrimBar.time(at: 50, width: 100, duration: 1001) == 500)
        #expect(TrimBar.time(at: 1, width: 0, duration: 1001) == nil)
    }

    @Test func fittingKeepsTheShapeInsideTheBox() {
        let box = CGSize(width: 200, height: 150)
        #expect(StagedArt.fit(2, in: box) == CGSize(width: 200, height: 100))       // wide: full width
        #expect(StagedArt.fit(0.5, in: box) == CGSize(width: 75, height: 150))      // tall: full height
        #expect(StagedArt.fit(4.0 / 3.0, in: box) == box)
        #expect(StagedArt.fit(0.01, in: box).width >= 30)                          // a sliver stays visible
        #expect(StagedArt.fit(100, in: box).height >= 1)
    }

    @Test func aspectFitBoxReportsTheHeightItDraws() {
        // Width-bound: height follows the width.
        #expect(AspectFitBox.size(width: 600, aspect: 2, maxHeight: 400) == CGSize(width: 600, height: 300))
        // Height-bound: capped, never taller than allowed.
        #expect(AspectFitBox.size(width: 600, aspect: 0.5, maxHeight: 400).height == 400)
        // No width offered: the natural size at the cap.
        #expect(AspectFitBox.size(width: nil, aspect: 0.5, maxHeight: 400) == CGSize(width: 200, height: 400))
        // Whole points, so rows under it don't sit on half pixels.
        #expect(AspectFitBox.size(width: 333, aspect: 1.7, maxHeight: 999).height == (333 / 1.7).rounded())
    }

    @Test func whatThePlayerOpensAsIs() {
        #expect(Library.avPlayable(ext: "mp4", codecs: nil))
        #expect(Library.avPlayable(ext: "MOV", codecs: nil))
        #expect(!Library.avPlayable(ext: "webm", codecs: nil))
        #expect(!Library.avPlayable(ext: "mkv", codecs: nil))
        #expect(Library.avPlayable(ext: "mp4", codecs: "mov,mp4/h264/aac"))
        #expect(!Library.avPlayable(ext: "mp4", codecs: "mov,mp4/vp9/opus"))       // VP9 in MP4: needs a preview
        #expect(Library.avPlayable(ext: "m4a", codecs: "mov,mp4/-/aac"))
    }
}
