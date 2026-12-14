import AppKit
import SwiftUI

@main
@MainActor
struct ZapretApp: App {
    @NSApplicationDelegateAdaptor(ZapretDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window(appName, id: "main") {
            MainView(model: model)
                .onAppear { delegate.hideAtLogin() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.refreshLogin()
                    model.refreshServices()
                }
        }
        .defaultSize(width: 1090, height: 745)
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra(appName, systemImage: "waveform.path") {
            MenuContents(model: model)
        }
    }
}

@MainActor
final class ZapretDelegate: NSObject, NSApplicationDelegate {
    private var hidWindow = false
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await AppModel.shared.bootstrap() }
    }

    func hideAtLogin() {
        guard AppModel.shared.trayLaunch, !hidWindow else { return }
        hidWindow = true
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.accessory)
            for window in NSApp.windows where window.canBecomeKey { window.orderOut(nil) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if AppModel.shared.relaunching { return .terminateNow }
        if quitting { return .terminateLater }
        quitting = true
        Task {
            do {
                try await AppModel.shared.quit()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                quitting = false
                AppModel.shared.status = error.localizedDescription
                let alert = NSAlert(error: error)
                alert.runModal()
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
}

private struct MenuContents: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: AppModel

    var body: some View {
        Button("Открыть \(appName)") {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button(model.active == nil ? "Включить" : "Выключить") {
            model.toggleConnection()
        }
        .disabled(!model.canAct)
        Button("Тест лучшего") { model.test(full: false) }
            .disabled(!model.canAct)
        if model.telegramRunning { Button("Подключить TG WS в Telegram") { model.openTelegram() } }
        if !model.preferences.hideUpdateNotices && !model.notices.isEmpty {
            Divider()
            ForEach(model.notices) { notice in
                Button(notice.title) {
                    model.page = notice.product == .telegram ? .telegram : .settings
                    NSApp.setActivationPolicy(.regular)
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        Divider()
        Button("Выйти") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
