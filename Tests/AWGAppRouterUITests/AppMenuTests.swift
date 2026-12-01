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
}

private extension NSMenu {
    func item(withAction action: Selector) -> NSMenuItem? {
        items.first { $0.action == action }
    }
}
