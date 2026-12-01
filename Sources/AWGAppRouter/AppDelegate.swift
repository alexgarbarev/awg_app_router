import AppKit
import AWGAppRouterUI
import AWGAppRouterKit

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, AppMenu.Validating {
    private var statusItem: NSStatusItem!
    private var window: NSWindow!
    private let mainVC = MainViewController()
    /// template-иконки трея (GIMP → tray-import-new.swift → PNG 24×18/@2x/@3x):
    /// две «дороги»: верхняя ветка — приложения (⊖/✕), нижняя линия — остальной
    /// трафик (сплошная=direct, ⊖=через сервер, разрыв с ✕=не работает)
    private var trayImgs: [String: NSImage] = [:]
    /// динамический заголовок пункта «Подключиться/Отключиться» (меню
    /// подхватывает при открытии через appMenuWillOpen)
    private var connectTitle = "Подключиться"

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

    private var miStatus: String = "…"

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)   // отдельное окно + иконка в доке
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // LR-11/LR-13: ЕДИНСТВЕННОЕ меню приложения. Без mainMenu key
        // equivalents (⌘A/⌘C/⌘V/⌘Q/⌘,) не существовали вовсе; второй комплект
        // пунктов в трее конфликтовал с ним за first responder (Tab).
        NSApp.mainMenu = AppMenu.main(extras: [
            AppMenu.Extra(title: "…", action: Selector(("updateAppMenuStatus:")),
                          target: self),
            .separator,
            AppMenu.Extra(title: "Показать", action: Selector(("showWindow")), keyEquivalent: "s"),
            AppMenu.Extra(title: "Подключиться", action: Selector(("connectToggled"))),
            AppMenu.Extra(title: "Диагностика…", action: Selector(("showDiagnosticsWindow:"))),
        ], host: self)

        mainVC.onStatusUpdate = { [weak self] text, connected in
            self?.miStatus = text
            self?.connectTitle = connected ? "Отключиться" : "Подключиться"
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
        // LR-13: у кнопки НЕТ statusItem.menu — клик открывает главное меню
        // приложения (единый комплект пунктов). Меню на кнопке-статусе
        // конфликтовало бы с mainMenu за key equivalents и first responder.
        statusItem.button?.action = #selector(openMainMenuFromTray)
        statusItem.button?.target = self
    }

    /// клик по трею: показать главное меню под кнопкой — тот же NSMenu, что
    /// в строке меню (один источник правды, динамические пункты обновит
    /// menuNeedsUpdate → appMenuWillOpen)
    @objc private func openMainMenuFromTray() {
        guard let menu = NSApp.mainMenu, let button = statusItem.button else { return }
        // меню «Управление» — третий пункт верхнего уровня
        let ctrl = menu.items.compactMap(\.submenu).last
        guard let ctrl, let event = NSApp.currentEvent else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        menu.update()
        ctrl.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        _ = event
    }

    @objc func showWindow() {
        // accessory-режим не пускает окно в Cmd-Tab и не даёт иконку в Dock —
        // вернуть .regular ДО показа, чтобы окноилось как обычное приложение
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func connectToggled() {
        if mainVC.trayConnected {
            mainVC.trayDisconnect()
        } else {
            mainVC.trayConnect()
        }
    }

    /// статус-строка меню: action существует, чтобы пункт был активен и
    /// не сереет как «мёртвый» (контракт имени задан строкой в AppMenu.Extra)
    @objc func updateAppMenuStatus(_ sender: Any?) {}

    @objc func showDiagnosticsWindow(_ sender: Any?) {
        DiagnosticsWindow.shared.show()
    }

    /// пункт «Настройки…» главного меню (LR-11): nil-target идёт по responder
    /// chain до делегата
    @objc func showSettingsWindow(_ sender: Any?) { showSettings() }

    @objc private func showSettings() {
        SettingsWindow.shared.show()
    }

    /// меню «Управление» открывается: заголовки живых пунктов актуальны
    /// (колбэк из AppMenu по NSMenuDelegate.menuNeedsUpdate)
    func appMenuWillOpen(_ dynamic: AppMenu.Dynamic) {
        dynamic.statusItem.title = miStatus
        dynamic.connectItem.title = connectTitle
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
