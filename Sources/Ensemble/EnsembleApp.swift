import AppKit
import SwiftUI

@main
struct EnsembleApp: App {
    @StateObject private var model = AppModel.shared
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            PanelView()
                .environmentObject(model)
        } label: {
            Image(systemName: model.isOn ? "hifispeaker.2.fill" : "hifispeaker.2")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var previewWindow: NSWindow?

    private var diagTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--diagnose") {
            MainActor.assumeIsolated { AppModel.shared.turnOn() }
            diagTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated { print(AppModel.shared.diagnostics()); fflush(stdout) }
            }
        }
        // `--preview` shows the panel in a normal window, for screenshots while developing.
        guard CommandLine.arguments.contains("--preview") else { return }
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Ensemble Preview"
        window.titlebarAppearsTransparent = true
        window.contentView = NSHostingView(rootView: PanelView()
            .environmentObject(AppModel.shared)
            .background(.regularMaterial))
        window.setContentSize(window.contentView!.fittingSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        previewWindow = window
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.turnOff() }
    }
}
