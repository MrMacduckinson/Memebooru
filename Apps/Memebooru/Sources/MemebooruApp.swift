import SwiftUI
import MemebooruCore

#if os(macOS)
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var library: Library?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        library?.savePendingChanges() == false ? .terminateCancel : .terminateNow
    }
}
#endif

@main
struct MemebooruApp: App {
    @State private var library = Library()
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif

    var body: some Scene {
        WindowGroup(id: "library") {
            RootView()
                .environment(library)
                .task {
                    #if os(macOS)
                    delegate.library = library
                    #endif
                    library.openLastOrDefault()
                }
                .onChange(of: scenePhase) { _, phase in
                    #if os(iOS)
                    if phase == .background { library.savePendingChanges() }
                    #endif
                    // Share Extension may have staged items while we were in the background.
                    if phase == .active { library.reloadStaging(); library.runSearch(reset: true) }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 860)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Files…") { library.presentFileImporter = true }.keyboardShortcut("o")
                Button("Open Collection…") { library.presentCollectionPicker = true }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Changes") { library.savePendingChanges() }
                    .keyboardShortcut("s")
                    .disabled(!library.hasPendingChanges)
            }
            CommandGroup(after: .textEditing) {
                Button("Search Posts") { library.wantSearchFocus = true }.keyboardShortcut("f")
            }
            CommandGroup(after: .sidebar) {
                Button("Zoom In") { library.zoomIn() }.keyboardShortcut("+", modifiers: .command)
                Button("Zoom In") { library.zoomIn() }.keyboardShortcut("=", modifiers: .command)
                Button("Zoom Out") { library.zoomOut() }.keyboardShortcut("-", modifiers: .command)
                Button("Actual Size") { library.zoomReset() }.keyboardShortcut("0", modifiers: .command)
            }
        }
        #endif
    }
}
