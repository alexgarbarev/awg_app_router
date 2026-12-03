import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-43 «редактируем, что матчит»: диалог двойного клика по приложению.
/// Две двери проверки: чистое ядро editedRule (поля → запись, без окна) и
/// геометрия (тот же класс LR-4, что ListEditorLayoutTests — офф-скрин,
/// autoresizing-маска выключена у всех участников, ничего не за окном).
final class AppMatcherEditorTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private let eps: CGFloat = 1.5

    private func cliRule() -> AppRule {
        AppRule(name: "claude", path: "/Users/alex/.local/bin/claude",
                includeChildren: false, isCLI: true)
    }

    private func buildEditor(_ initial: AppRule) throws -> AppMatcherEditor {
        _ = NSApplication.shared   // NSWindow требует существующего NSApp
        let e = AppMatcherEditor()
        e.build(initial: initial)
        e.window.contentView?.layoutSubtreeIfNeeded()
        return e
    }

    private func field(_ e: AppMatcherEditor, _ id: String) throws -> NSTextField {
        try XCTUnwrap(e.window.contentView?.descendantMarked(id) as? NSTextField)
    }

    // MARK: - префилл (честность: показываем то, что реально матчится)

    func testAutoCliEntryPrefillsAutoMask() throws {
        let e = try buildEditor(cliRule())
        XCTAssertEqual(try field(e, "ame-mask").stringValue, "*/claude")
        XCTAssertEqual(try field(e, "ame-name").stringValue, "claude")
    }

    func testManualEntryPrefillsItsOwnMask() throws {
        let manual = AppRule(name: "claude", path: "/Users/alex/.local/bin/claude",
                             includeChildren: false, isCLI: true,
                             pattern: "/Users/alex/.local/share/claude/versions/*")
        let e = try buildEditor(manual)
        // человек видит СВОЮ маску, а не авто и не скомпилированный regex
        XCTAssertEqual(try field(e, "ame-mask").stringValue,
                       "/Users/alex/.local/share/claude/versions/*")
    }

    // MARK: - editedRule: поля → запись

    func testEditingAutoToDirectoryMakesPatternManual() throws {
        let e = try buildEditor(cliRule())
        try field(e, "ame-mask").stringValue = "/Users/alex/.local/share/claude/versions/*"
        let r = e.editedRule(maskOverride: nil)
        XCTAssertEqual(r.pattern, "/Users/alex/.local/share/claude/versions/*")
        // путь (id строки) диалог не трогает
        XCTAssertEqual(r.path, "/Users/alex/.local/bin/claude")
    }

    func testSavingUneditedAutoMaskStaysAutoNotFakeManual() throws {
        // критично: «сохранил как было» не должен плодить ручную запись,
        // байт-в-байт идентичную авто (иначе конфиг шевелится без причины)
        let e = try buildEditor(cliRule())
        let r = e.editedRule(maskOverride: nil)
        XCTAssertNil(r.pattern, "маска == autoMask ⇒ остаёмся авто")
    }

    func testEmptyMaskFieldFallsBackToAuto() throws {
        let e = try buildEditor(cliRule())
        try field(e, "ame-mask").stringValue = "   "
        XCTAssertNil(e.editedRule(maskOverride: nil).pattern)
    }

    func testAutoButtonOverrideClearsManualPattern() throws {
        let manual = AppRule(name: "claude", path: "/Users/alex/.local/bin/claude",
                             includeChildren: false, isCLI: true, pattern: "*/claude.legacy")
        let e = try buildEditor(manual)
        let r = e.editedRule(maskOverride: "")   // «Как раньше (авто)»
        XCTAssertNil(r.pattern)
    }

    func testEmptyNameKeepsOriginalName() throws {
        let e = try buildEditor(cliRule())
        try field(e, "ame-name").stringValue = "   "
        try field(e, "ame-mask").stringValue = "/opt/tools/*"
        XCTAssertEqual(e.editedRule(maskOverride: nil).name, "claude",
                       "пустое имя не убивает метку (симметрия renameServer)")
    }

    func testRenamedLabelPersistsAndPatternIndependent() throws {
        let e = try buildEditor(cliRule())
        try field(e, "ame-name").stringValue = "Клау"
        try field(e, "ame-mask").stringValue = "/Users/alex/.local/share/claude/*"
        let r = e.editedRule(maskOverride: nil)
        XCTAssertEqual(r.name, "Клау")
        XCTAssertEqual(r.pattern, "/Users/alex/.local/share/claude/*")
    }

    // MARK: - геометрия (LR-4 класс)

    func testAllLayoutParticipantsOptOutOfAutoresizingMask() throws {
        let e = try buildEditor(cliRule())
        let content = try XCTUnwrap(e.window.contentView)
        for v in content.subviews {
            XCTAssertFalse(v.translatesAutoresizingMaskIntoConstraints,
                "\(type(of: v)) в Auto Layout с включённой autoresizing-маской (LR-4)")
        }
    }

    func testNothingClippedAndChainOrdered() throws {
        let e = try buildEditor(cliRule())
        let content = try XCTUnwrap(e.window.contentView)
        func row(_ id: String) throws -> NSView { try XCTUnwrap(content.descendantMarked(id)) }
        let ids = ["ame-name", "ame-mask", "ame-hint", "ame-buttons"]
        let h = content.bounds.height
        // content не flipped: y растёт вверх, «сверху вниз» = убывающий minY;
        // отсчёт — от верхнего края content
        var prevLimit: CGFloat = h
        for id in ids {
            let v = try row(id)
            XCTAssertGreaterThan(v.frame.width, 0, "\(id) схлопнут по ширине")
            XCTAssertGreaterThan(v.frame.height, 0, "\(id) схлопнут по высоте")
            XCTAssertGreaterThanOrEqual(v.frame.minY, -eps, "\(id) вылез за нижний край")
            XCTAssertLessThanOrEqual(v.frame.maxY, h + eps, "\(id) вылез за верхний край")
            XCTAssertLessThanOrEqual(v.frame.maxY, prevLimit + eps, "\(id) не ниже предыдущего")
            prevLimit = v.frame.minY
        }
    }
}
