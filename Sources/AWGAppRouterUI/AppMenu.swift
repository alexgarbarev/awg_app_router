import AppKit

/// Единое главное меню приложения (LR-11, живой ревью 1.1.4: «cmd+a не
/// выделяет, v c z не работают» — key equivalents в AppKit живут ТОЛЬКО в
/// NSApp.mainMenu; без меню текстовые поля всего приложения слепы к буферу
/// обмена, а «Настройки» unreachable из модальных окон).
///
/// Хост (AppDelegate) устанавливает единственный экземпляр:
/// `NSApp.mainMenu = AppMenu.main(extras:)` — трей-меню как второго
/// комплекта пунктов не существует (урок LR-13: два меню с дублирующимися
/// key equivalents конфликтуют за first responder и ломают Tab; один
/// источник правды исключает расхождение status/enabled между меню).
///
/// Пункты nil-target: активны ровно когда responder chain умеет селектор
/// (поле в фокусе — Clipboard жив; нет — пункт сам гаснет). Селекторы
/// менюшного слоя хоста (строкой, чтобы UI-слой не знал о приложении):
/// showWindow / connectToggled / showDiagnosticsWindow / showSettingsWindow.
public enum AppMenu {
    public struct Extra {
        public let title: String
        public let action: Selector
        public let keyEquivalent: String
        /// nil = «живёт по responder chain»; non-nil = всегда активно и дёргает
        /// указанный объект (так живут статус-строка с динамическим title)
        public let target: AnyObject?

        public init(title: String, action: Selector, keyEquivalent: String = "",
             target: AnyObject? = nil) {
            self.title = title
            self.action = action
            self.keyEquivalent = keyEquivalent
            self.target = target
        }

        public static var separator: Extra {
            Extra(title: "", action: Selector(("placeholderNone:")))
        }
    }

    /// statusItem — информационная строка (title обновляет делегат валидации),
    /// connectItem — переключатель с динамическим заголовком
    public struct Dynamic {
        public let statusItem: NSMenuItem
        public let connectItem: NSMenuItem
    }

    private static var dynamic: Dynamic?

    /// Подменю «Управление» — тот же экземпляр, который трей показывает через
    /// statusItem.menu (один комплект пунктов, LR-13). Ищем по identifier, а
    /// не «последнее подменю» — позиционная эвристика ломается при добавлении
    /// нового верхнего уровня.
    public static let controlID = NSUserInterfaceItemIdentifier("awg.control")
    private static var control: NSMenu?
    public static var controlMenu: NSMenu? { control }

    /// Стандартный комплект «Управления» (треевских) пунктов. ЦЕЛЬНЫЕ цели —
    /// не косметика (LR-16, скрин пользователя + repro в probe): в ФОНОВОМ
    /// процессе (нет key window, меню-бар не наш) nil-target валидация не
    /// дотягивается до делегата — весь трей сереет и клики не доставляются,
    /// ровно когда трей и нужен. С явной целью пункт активен всегда.
    /// «Выйти» здесь же: до LR-13 он жил в трее, при унификации меню я его
    /// потерял — для accessory-режима это тупик без выхода.
    public static func controlExtras(host: AnyObject) -> [Extra] {
        [
            Extra(title: NSLocalizedString("Показать", comment: ""), action: Selector(("showWindow")),
                  keyEquivalent: "s", target: host),
            Extra(title: NSLocalizedString("Подключиться", comment: ""), action: Selector(("connectToggled")), target: host),
            Extra(title: NSLocalizedString("Диагностика…", comment: ""), action: Selector(("showDiagnosticsWindow:")), target: host),
            .separator,
            Extra(title: NSLocalizedString("Выйти", comment: ""), action: #selector(NSApplication.terminate(_:)),
                  keyEquivalent: "q", target: NSApplication.shared),
        ]
    }

    /// Хост-делегат обновляет заголовки динамических пунктов перед открытием
    public protocol Validating: NSObjectProtocol {
        func appMenuWillOpen(_ dynamic: Dynamic)
    }
    private static weak var validator: Validating?

    @discardableResult
    public static func main(extras: [Extra] = [], host: Validating? = nil) -> NSMenu {
        let main = NSMenu()

        // App-меню: первый пункт macOS всегда показывает жирным именем процесса
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu(title: NSLocalizedString("AWG App Router", comment: ""))
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: NSLocalizedString("О программе", comment: ""),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: NSLocalizedString("Настройки…", comment: ""),
                        action: Selector(("showSettingsWindow:")), keyEquivalent: ",")
        appMenu.addItem(withTitle: NSLocalizedString("Скрыть", comment: ""),
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: NSLocalizedString("Выйти", comment: ""),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // Edit-меню: без него Clipboard-горячих клавиш не существует вовсе
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: NSLocalizedString("Правка", comment: ""))
        editItem.submenu = edit
        edit.addItem(withTitle: NSLocalizedString("Отменить", comment: ""), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: NSLocalizedString("Повторить", comment: ""), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: NSLocalizedString("Вырезать", comment: ""), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: NSLocalizedString("Копировать", comment: ""), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: NSLocalizedString("Вставить", comment: ""), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: NSLocalizedString("Удалить", comment: ""), action: Selector(("delete:")), keyEquivalent: "")
        edit.addItem(withTitle: NSLocalizedString("Выделить всё", comment: ""), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // Управление (бывшее трей-меню): те же пункты, единственный экземпляр
        let ctrlItem = NSMenuItem()
        main.addItem(ctrlItem)
        let ctrl = NSMenu(title: NSLocalizedString("Управление", comment: ""))
        ctrl.identifier = AppMenu.controlID
        ctrlItem.submenu = ctrl
        var status: NSMenuItem?
        var connect: NSMenuItem?
        for x in extras {
            if x.action == Selector(("placeholderNone:")) && x.title.isEmpty {
                ctrl.addItem(.separator())
                continue
            }
            let it = NSMenuItem(title: x.title, action: x.action, keyEquivalent: x.keyEquivalent)
            it.target = x.target
            if x.action == Selector(("updateAppMenuStatus:")) { status = it }
            if x.action == Selector(("connectToggled")) { connect = it }
            ctrl.addItem(it)
        }
        ctrl.delegate = Shared.shared
        control = ctrl

        dynamic = Dynamic(statusItem: status ?? NSMenuItem(), connectItem: connect ?? NSMenuItem())
        validator = host
        return main
    }

    /// делегат живёт в singleton: NSMenu держит delegate слабо, а mainMenu
    /// собирается один раз за жизнь процесса
    private final class Shared: NSObject, NSMenuDelegate {
        static let shared = Shared()
        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let d = dynamic else { return }
            validator?.appMenuWillOpen(d)
        }
    }
}
