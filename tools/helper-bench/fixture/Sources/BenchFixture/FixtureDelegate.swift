import AppKit
import BenchFixtureCore
import SwiftUI

/// Publishes the model's changes to SwiftUI.
final class FixtureStore: ObservableObject {
    let model: FixtureModel
    @Published var scene: FixtureScene

    init(model: FixtureModel, scene: FixtureScene) {
        self.model = model
        self.scene = scene
        model.reset(scene)
        model.onChange = { [weak self] in DispatchQueue.main.async { self?.objectWillChange.send() } }
    }

    func reset(_ scene: FixtureScene) {
        self.scene = scene
        model.reset(scene)
    }
}

final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private let store: FixtureStore
    private var window: NSWindow?

    init(folder: URL, scene: FixtureScene) {
        store = FixtureStore(model: FixtureModel(stateDirectory: folder), scene: scene)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name(FixtureNotifications.dismissSheet), object: nil, queue: .main) { [store] _ in
            store.model.userDismissSheet()
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560), styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Bench Fixture"
        window.contentView = NSHostingView(rootView: FixtureView(store: store))
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Bench Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        let done = NSMenuItem(title: "Mark Done", action: #selector(markDone), keyEquivalent: "")
        done.target = self
        edit.addItem(done)
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func markDone() { store.model.markDone() }
}
