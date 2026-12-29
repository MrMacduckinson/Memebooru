import SwiftUI
import AVKit
import MemebooruCore

// MARK: - Animated GIF (autoplays in thumbnails)

struct AnimatedGif: View {
    let url: URL

    var body: some View {
        if url.pathExtension.lowercased() == "mp4" {
            LoopingVideo(url: url).id(url)
        } else {
            GIFImage(url: url)
        }
    }
}

#if os(macOS)
import AppKit

/// NSImageView animates a multi-frame GIF for free. Fills the tile (thumbnails are sized to the gif's
/// aspect, so there is no letterbox).
private struct GIFImage: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> NSImageView {
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.animates = true
        iv.canDrawSubviewsIntoLayer = true
        return iv
    }
    func updateNSView(_ iv: NSImageView, context: Context) {
        guard context.coordinator.source != url else { return }
        context.coordinator.source = url
        iv.image = NSImage(contentsOf: url)
        iv.animates = true
    }
    final class Coordinator { var source: URL? }
    func makeCoordinator() -> Coordinator { Coordinator() }
}
#else
import ImageIO

private struct GIFImage: UIViewRepresentable {
    let url: URL

    final class GIFView: UIImageView { var source: URL? }

    func makeUIView(context: Context) -> GIFView {
        let view = GIFView()
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: GIFView, context: Context) {
        guard view.source != url else { return }
        view.source = url
        view.image = nil
        let status = CGAnimateImageAtURLWithBlock(url as CFURL, nil) { [weak view, url] _, image, stop in
            guard let view, view.source == url else { stop.pointee = true; return }
            view.image = UIImage(cgImage: image)
        }
        if status != 0 { view.image = UIImage(contentsOfFile: url.path) }
    }

    static func dismantleUIView(_ view: GIFView, coordinator: ()) { view.source = nil }
}
#endif

// MARK: - Hover-to-play video preview (YouTube style)

/// Shows the static poster; on hover it plays the video (muted, looping) in place, like a YouTube
/// thumbnail preview. Only the hovered tile ever has a live player. The video is cropped exactly like the
/// poster under it (so nothing shifts when it starts) and loops gaplessly (no seek back to the start).
struct HoverVideo: View {
    /// nil until an uncommon video's playable preview exists: the poster alone is shown.
    let url: URL?

    @State private var hovering = false
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

    var body: some View {
        Color.clear.overlay {
            if let player {
                BarePlayerView(player: player, fill: true).allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onHover { h in
            hovering = h
            if h { start() } else { teardown() }
        }
        .onChange(of: url) {
            teardown()
            if hovering { start() }
        }
        .onDisappear { hovering = false; teardown() }
    }

    private func start() {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        if player == nil {
            let p = AVQueuePlayer()
            p.isMuted = true
            looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(url: url))
            player = p
        }
        player?.play()
    }
    private func teardown() {
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player = nil
    }
}
