import AppKit
import XCTest
@testable import AWGAppRouterUI

/// LR-11 (живой ревью 1.1.4): «cmd+a не выделяет текст в имени». Корень:
/// у приложения вообще НЕ БЫЛО NSApp.mainMenu — key equivalents (⌘A/⌘C/⌘V/
/// ⌘X/⌘Z/⌘Q) живут ТОЛЬКО в меню и маршрутизятся через него; без меню
/// текстовые поля во всём приложении слепы к буферу обмена («вставил список
/// через ⌘V — ничего не произошло»). Структурные инварианты меню — здесь;
/// настоящий ⌘A-сквозь-меню проверяет spike/ui-probe (scripts/ui-probe.sh).
final class AppMenuTests: XCTestCase {
    private func editMenu(_ main: NSMenu) -> NSMenu? {
        main.items.compactMap(\.submenu)
            .first { m in m.items.contains { $0.action == #selector(NSText.selectAll(_:)) } }
    }

    func testMainMenuHasSubmenus() {
        let main = AppMenu.main()
        XCTAssertGreaterThanOrEqual(main.items.count, 2,
            "главное меню обязано включать App и Edit подменю")
        XCTAssertFalse(main.items.compactMap(\.submenu).isEmpty,
            "пункты верхнего уровня обязаны нести подменю")
    }

    func testEditMenuCarriesClipboardKeyEquivalents() {
        let edit = editMenu(AppMenu.main())
        XCTAssertNotNil(edit, "Edit-меню обязано нести selectAll: — иначе ⌘A мертво")
        XCTAssertEqual(edit?.item(withAction: #selector(NSText.selectAll(_:)))?.keyEquivalent.lowercased(), "a")
        for sel: Selector in [#selector(NSText.copy(_:)), #selector(NSText.paste(_:)),
                              #selector(NSText.cut(_:)), Selector(("delete:"))] {
            XCTAssertNotNil(edit?.item(withAction: sel), "Edit-меню обязано нести \(NSStringFromSelector(sel)):")
        }
        let copy = edit?.item(withAction: #selector(NSText.copy(_:)))
        XCTAssertTrue(copy?.keyEquivalentModifierMask.contains(.command) ?? false,
            "key equivalent без .command модификатора не эквивалент")
    }

    func testAppMenuCarriesQuitAndSettings() {
        let all = AppMenu.main().items.compactMap(\.submenu).flatMap(\.items)
        let quit = all.first { $0.action == #selector(NSApplication.terminate(_:)) }
        XCTAssertNotNil(quit, "App-меню обязано нести Quit (⌘Q): бандл без Quit — тупик")
        XCTAssertEqual(quit?.keyEquivalent.lowercased(), "q")
        let settings = all.first { $0.action == Selector(("showSettingsWindow:")) }
        XCTAssertNotNil(settings, "Настройки… должны быть доступны и из меню (⌘,), не только из трея")
    }

    /// nil-target: пункт активен, пока хоть кто-то в responder chain отвечает —
    /// т.е. над полем ввода в модальном диалоге Clipboard-пункты живы
    func testEditItemsRouteThroughResponderChain() {
        for it in editMenu(AppMenu.main())?.items ?? [] {
            XCTAssertNil(it.target,
                "пункты Edit обязаны быть nil-target (responder chain), got \(String(describing: it.target))")
        }
    }

    // MARK:Extras = бывший трей (LR-13: ЕДИНСТВЕННОЕ меню, второго комплекта пунктов нет)

    private func controlMenu(_ main: NSMenu) -> NSMenu? {
        // контракт, на который опирается AppDelegate (statusItem.menu):
        // подменю ищется по identifier, а не «последнее подменю»
        main.items.compactMap(\.submenu).first { $0.identifier == AppMenu.controlID }
    }

    func testExtrasBecomeControlMenuItems() {
        let status = AppMenu.Extra(title: "…", action: Selector(("updateAppMenuStatus:")))
        let connect = AppMenu.Extra(title: "Подключиться", action: Selector(("connectToggled")))
        let main = AppMenu.main(extras: [status, .separator, connect])
        let ctrl = try? XCTUnwrap(controlMenu(main))
        XCTAssertNotNil(ctrl, "extras обязаны собраться в подменю «Управление»")
        XCTAssertTrue(ctrl === AppMenu.controlMenu,
            "трей берёт меню из AppMenu.controlMenu — тест и AppDelegate обязаны видеть один экземпляр")
        XCTAssertNotNil(ctrl?.items.first { $0.action == Selector(("connectToggled")) })
        XCTAssertNotNil(ctrl?.items.first { $0.isSeparatorItem }, ".separator обязан стать разделителем")
    }

    /// динамические заголовки (статус, «Подключиться/Отключиться») обновляются
    /// при открытии меню — колбэк валидации хоста обязан вызываться
    func testDynamicTitlesRefreshOnOpen() {
        final class Host: NSObject, AppMenu.Validating {
            var fired = 0
            func appMenuWillOpen(_ dynamic: AppMenu.Dynamic) {
                fired += 1
                dynamic.statusItem.title = "туннель активен"
                dynamic.connectItem.title = "Отключиться"
            }
        }
        let host = Host()
        let status = AppMenu.Extra(title: "…", action: Selector(("updateAppMenuStatus:")))
        let connect = AppMenu.Extra(title: "Подключиться", action: Selector(("connectToggled")))
        let main = AppMenu.main(extras: [status, connect], host: host)
        let ctrl = controlMenu(main)
        // NSMenu.update() НЕ дёргает menuNeedsUpdate (только updateItem:…);
        // menuNeedsUpdate шлёт трекинг при открытии — зовём делегат напрямую,
        // живой путь открытия проверяет spike/ui-probe
        (ctrl?.delegate as? NSMenuDelegate)?.menuNeedsUpdate?(ctrl!)
        XCTAssertEqual(host.fired, 1, "открытие меню обязано позвать хоста")
        let connectItem = ctrl?.items.first { $0.action == Selector(("connectToggled")) }
        XCTAssertEqual(connectItem?.title, "Отключиться", "заголовок-переключатель обязан обновиться")
    }

    /// LR-16 (скрин пользователя: трей серый в фоне + нет «Выйти»): стандартный
    /// комплект обязан быть с ЯВНЫМИ целями — в фоновом процессе nil-target
    /// не валидируется (repro в spike/ui-probe, фаза LR-16), и обязан включать
    /// «Выйти»: accessory-режим без Quit — тупик
    func testControlExtrasHaveExplicitTargetsAndQuit() throws {
        final class Host {}
        let host = Host()
        let extras = AppMenu.controlExtras(host: host)
        for name in ["showWindow", "connectToggled", "showDiagnosticsWindow:"] {
            let x = try XCTUnwrap(extras.first { $0.action == Selector((name)) },
                                  "комплект обязан нести \(name)")
            XCTAssertTrue(x.target === host,
                "\(name): явная цель на хост обязательна — nil-target в фоновом процессе серый")
        }
        let quit = try XCTUnwrap(
            extras.first { $0.action == #selector(NSApplication.terminate(_:)) },
            "трей обязан нести «Выйти» (регресс LR-13)")
        XCTAssertTrue(quit.target === NSApplication.shared,
            "«Выйти» — явная цель на NSApp")
        XCTAssertEqual(quit.keyEquivalent.lowercased(), "q")
    }

    /// статус-строка и connect — пункты с action, т.е. не «заглушки на nil»;
    /// showWindow/connectToggled/... живут в responder chain приложения
    func testControlSelectorsMatchAppContract() {
        let main = AppMenu.main(extras: [
            AppMenu.Extra(title: "…", action: Selector(("updateAppMenuStatus:"))),
            AppMenu.Extra(title: "Показать", action: Selector(("showWindow")), keyEquivalent: "s"),
            AppMenu.Extra(title: "Подключиться", action: Selector(("connectToggled"))),
            AppMenu.Extra(title: "Диагностика…", action: Selector(("showDiagnosticsWindow:"))),
        ])
        let ctrl = controlMenu(main)
        for name in ["showWindow", "connectToggled", "showDiagnosticsWindow:",
                     "updateAppMenuStatus:"] {
            let sel = Selector((name))
            XCTAssertNotNil(ctrl?.items.first { $0.action == sel },
                "контракт селекторов менюшного слоя нарушен: \(name)")
        }
    }
}

private extension NSMenu {
    func item(withAction action: Selector) -> NSMenuItem? {
        items.first { $0.action == action }
    }
}
