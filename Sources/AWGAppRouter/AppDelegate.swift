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
    private var connectTitle = NSLocalizedString("Подключиться", comment: "")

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
            let fallback = NSImage(systemSymbolName: "network", accessibilityDescription: NSLocalizedString("AWG App Router", comment: ""))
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
    private var clickMonitor: Any?
    private var stateObservers: [NSObjectProtocol] = []

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)   // отдельное окно + иконка в доке
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        startJournal()
        // LR-11/LR-13: ЕДИНСТВЕННОЕ меню приложения. Без mainMenu key
        // equivalents (⌘A/⌘C/⌘V/⌘Q/⌘,) не существовали вовсе; второй комплект
        // пунктов в трее конфликтовал с ним за first responder (Tab).
        NSApp.mainMenu = AppMenu.main(extras: [
            AppMenu.Extra(title: NSLocalizedString("…", comment: ""), action: Selector(("updateAppMenuStatus:")),
                          target: self),
            .separator,
        ] + AppMenu.controlExtras(host: self), host: self)

        mainVC.onStatusUpdate = { [weak self] text, connected, snap in
            self?.miStatus = text
            self?.connectTitle = connected ? NSLocalizedString("Отключиться", comment: "") : NSLocalizedString("Подключиться", comment: "")
            // LR-37: снимок приехал вместе с колбэком — прежний refreshIndicator
            // тянул ЕЩЁ ОДИН status() только ради иконки трея (пара XPC на пуш)
            self?.applyTray(snap)
        }

        window = NSWindow(contentViewController: mainVC)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = NSLocalizedString("AWG App Router", comment: "")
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

    // MARK: - журнал кликов (LR-14)

    /// «Поля не кликабельны» нельзя чинить вслепую: нужен след с машины
    /// пользователя. Локальный монитор видит каждый клик, дошедший до
    /// приложения (окно, координаты, hitTest, responder, key/active); тишина
    /// монитора при клике = клик до приложения не дошёл (window-server).
    /// Плюс таймлайн key/active-переходов — по нему видно, в каком state было
    /// окно в момент клика. LR-40 (запрос 02.12): живёт только под флагом
    /// диагностики — без него мониторы вообще не регистрируются (не только
    /// записи: сам разбор события — это CPU на каждом клике/фокусе).
    /// Баннер запуска — всегда: по нему видно, что gui.log пишется.
    private func startJournal() {
        let bundleBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        GuiLog.always("GUI запущен: v\(appReleaseVersion) (\(bundleBuild)) — диагностика "
            + (GuiLog.diagnosticsEnabled ? "ВКЛЮЧЕНА (журнал событий активен)" : "выключена"))
        guard GuiLog.diagnosticsEnabled else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { ev in
            GuiLog.line(GuiLog.clickLine(ev, kind: ev.type == .leftMouseDown ? "down" : "up",
                                         win: ev.window))
            return ev
        }
        for (name, tag) in [(NSWindow.didBecomeKeyNotification, "стал key"),
                            (NSWindow.didResignKeyNotification, "потерял key"),
                            (NSWindow.didBecomeMainNotification, "стал main"),
                            (NSWindow.didResignMainNotification, "потерял main")] {
            stateObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { note in
                guard let w = note.object as? NSWindow else { return }
                GuiLog.line("окно «\(w.title.isEmpty ? "№\(w.windowNumber)" : w.title)» \(tag)"
                    + " (app active=\(NSApp.isActive))")
            })
        }
        for (name, tag) in [(NSApplication.didBecomeActiveNotification, "приложение активно"),
                            (NSApplication.didResignActiveNotification, "приложение фоновое")] {
            stateObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { _ in
                GuiLog.line(tag)
            })
        }
    }

    // MARK: - трей

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = trayImage("tray-off")   // до первого статуса — «выкл»
        }
        // LR-13 (триаж ревью): у кнопки Т О Т ЖЕ экземпляр подменю «Управление»,
        // что живёт в mainMenu, — один комплект пунктов, расходиться нечему.
        // statusItem.menu предпочтительнее action+popUp: открытие на mouseDown,
        // подсветка кнопки и гарантированный menuNeedsUpdate перед показом
        // (динамические заголовки обновятся всегда, без ручного menu.update()).
        statusItem.menu = AppMenu.controlMenu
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
    /// LR-37: иконка трея — из снимка, приехвшего в колбэке (nil = offline →
    /// «выкл»); отдельного XPC-похода за «свежим» больше нет — он и был не
    /// свежее, а просто ВТОРОЙ (fan-out на каждый пуш, живой лог 02.12)
    private func applyTray(_ s: DaemonState?) {
        let icon = TrayIcon.pick(s).assetName
        // template-иконка: НЕ ставим contentTintColor — тогда меню-бар сам
        // перекрасит её под тему (белая на тёмной, чёрная на светлую).
        // Состояние различается формой, цвет не нужен.
        statusItem.button?.image = trayImage(icon)
        statusItem.button?.contentTintColor = nil
    }
}
