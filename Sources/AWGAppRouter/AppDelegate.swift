import AppKit
import AWGAppRouterUI
import AWGAppRouterKit

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var window: NSWindow!
    private let mainVC = MainViewController()
    /// template-иконки трея (GIMP → tray-import-new.swift → PNG 24×18/@2x/@3x):
    /// две «дороги»: верхняя ветка — приложения (⊖/✕), нижняя линия — остальной
    /// трафик (сплошная=direct, ⊖=через сервер, разрыв с ✕=не работает)
    private var trayImgs: [String: NSImage] = [:]

    private func trayImage(_ name: String) -> NSImage {
        if let c = trayImgs[name] { return c }
        let img: NSImage
        // loose PNG из Resources (NSImage(named:) тут не работает — каталога нет;
        // @2x/@3x резолвим вручную, size ставим в пунктах)
        let pts = NSSize(width: 24, height: 18)
        img = NSImage()
        var added = false
        for suffix in ["", "@2x", "@3x"] {
            guard let u = Bundle.main.url(forResource: name + suffix, withExtension: "png"),
                  let d = try? Data(contentsOf: u), let r = NSBitmapImageRep(data: d) else { continue }
            r.size = pts
            img.addRepresentation(r)
            added = true
        }
        if !added {
            let fallback = NSImage(systemSymbolName: "network", accessibilityDescription: "AWG App Router")
                ?? NSImage(named: NSImage.networkName)!
            fallback.size = pts
            trayImgs[name] = fallback
            return fallback
        }
        img.isTemplate = true   // меню-бар перекрасит сам под светлую/тёмную тему
        img.size = pts
        trayImgs[name] = img
        return img
    }

    private var miStatus: NSMenuItem!
    private var miConnect: NSMenuItem!

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)   // отдельное окно + иконка в доке
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        mainVC.onStatusUpdate = { [weak self] text, connected in
            self?.miStatus?.title = text
            self?.miConnect?.title = connected ? "Отключиться" : "Подключиться"
            self?.refreshIndicator()
        }

        window = NSWindow(contentViewController: mainVC)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = "AWG App Router"
        window.setContentSize(NSSize(width: 640, height: 520))
        window.minSize = NSSize(width: 560, height: 440)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        buildStatusItem()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// закрыть окно ≠ выйти: защищённость живёт в демоне;
    /// иконка из Dock тоже уходит (accessory) — остаться в трей, не мозолить
    /// глаза; «Показать» из трея вернёт и окно, и иконку (.regular)
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed() -> Bool { false }

    // MARK: - трей

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = trayImage("tray-off")   // до первого статуса — «выкл»
        }

        let menu = NSMenu()
        menu.delegate = self
        miStatus = NSMenuItem(title: "…", action: nil, keyEquivalent: "")
        miStatus.isEnabled = false
        menu.addItem(miStatus)
        menu.addItem(.separator())
        let show = NSMenuItem(title: "Показать", action: #selector(showWindow), keyEquivalent: "s")
        show.target = self
        menu.addItem(show)
        miConnect = NSMenuItem(title: "Подключиться", action: #selector(connectToggled), keyEquivalent: "")
        miConnect.target = self
        menu.addItem(miConnect)
        let settings = NSMenuItem(title: "Настройки…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let diag = NSMenuItem(title: "Диагностика…", action: #selector(showDiagnostics), keyEquivalent: "")
        diag.target = self
        menu.addItem(diag)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Выход", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    /// статус актуален на момент открытия меню
    func menuNeedsUpdate(_ menu: NSMenu) {
        mainVC.refreshStatus()
    }

    @objc private func showWindow() {
        // accessory-режим не пускает окно в Cmd-Tab и не даёт иконку в Dock —
        // вернуть .regular ДО показа, чтобы окноилось как обычное приложение
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func connectToggled() {
        if mainVC.trayConnected {
            mainVC.trayDisconnect()
        } else {
            mainVC.trayConnect()
        }
    }

    @objc private func quit() {
        // защищённость остаётся в демоне — выход из GUI её не снимает
        NSApp.terminate(nil)
    }

    @objc private func showDiagnostics() {
        DiagnosticsWindow.shared.show()
    }

    @objc private func showSettings() {
        SettingsWindow.shared.show()
    }

    /// Иконка рисует РЕЖИМ двух дорог (верх — приложения, низ — остальной
    /// трафик), состояние — из чистой таблицы TrayIcon.pick (Kit, тесты).
    private func refreshIndicator() {
        DaemonClient.shared.status { [weak self] s in
            guard let self else { return }
            let icon = TrayIcon.pick(s).assetName
            // template-иконка: НЕ ставим contentTintColor — тогда меню-бар сам
            // перекрасит её под тему (белая на тёмной, чёрная на светлую).
            // Состояние различается формой, цвет не нужен.
            self.statusItem.button?.image = self.trayImage(icon)
            self.statusItem.button?.contentTintColor = nil
        }
    }
}
