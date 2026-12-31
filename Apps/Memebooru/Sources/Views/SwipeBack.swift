import SwiftUI

#if os(macOS)
import AppKit

/// A local monitor sees trackpad gestures before the page's ScrollView consumes them.
struct SwipeTracker: NSViewRepresentable {
    var page: ObjectIdentifier?
    var onChanged: (CGFloat) -> Void
    var onEnded: (_ completed: Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.bind(self)
        context.coordinator.install(in: view)
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.bind(self) }
    func makeCoordinator() -> Coordinator { Coordinator() }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }

    @MainActor final class Coordinator {
        private var owner: SwipeTracker?
        private var monitor: Any?
        private var tracking = false
        func bind(_ o: SwipeTracker) {
            if owner?.page != o.page { tracking = false }
            owner = o
        }

        func install(in view: NSView) {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak view] event in
                guard let self, let view else { return event }
                let consumed = self.consume(event.phase, dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                                            precise: event.hasPreciseScrollingDeltas, window: event.window,
                                            location: event.locationInWindow, in: view)
                return consumed ? nil : event
            }
        }
        func remove() {
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            tracking = false
        }

        func consume(_ phase: NSEvent.Phase, dx: CGFloat, dy: CGFloat, precise: Bool,
                     window: NSWindow?, location: NSPoint, in view: NSView) -> Bool {
            guard let owner, owner.page != nil else { return false }
            guard let window, view.window === window, window.attachedSheet == nil else {
                if tracking { tracking = false; owner.onEnded(false) }
                return false
            }
            switch phase {
            case .began:
                // A new gesture may arrive without an end event for the previous one.
                if tracking { tracking = false; owner.onEnded(false) }
                guard precise, dx > 0, dx > abs(dy) * 1.4,
                      view.bounds.intersection(view.visibleRect).contains(view.convert(location, from: nil)) else { return false }
                tracking = true
                owner.onChanged(dx)
            case .changed:
                guard tracking else { return false }
                owner.onChanged(dx)
            case .ended, .cancelled:
                guard tracking else { return false }
                tracking = false
                owner.onEnded(phase == .ended)
            default:
                return false
            }
            return true
        }
    }
}
#else
struct SwipeTracker: View {
    var page: ObjectIdentifier?
    var onChanged: (CGFloat) -> Void
    var onEnded: (_ completed: Bool) -> Void
    var body: some View { Color.clear.allowsHitTesting(false) }
}
#endif
