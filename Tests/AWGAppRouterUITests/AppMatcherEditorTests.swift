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
        AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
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
        let manual = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                             includeChildren: false, isCLI: true,
                             pattern: "/Users/u/.local/share/claude/versions/*")
        let e = try buildEditor(manual)
        // человек видит СВОЮ маску, а не авто и не скомпилированный regex
        XCTAssertEqual(try field(e, "ame-mask").stringValue,
                       "/Users/u/.local/share/claude/versions/*")
    }

    // MARK: - editedRule: поля → запись

    func testEditingAutoToDirectoryMakesPatternManual() throws {
        let e = try buildEditor(cliRule())
        try field(e, "ame-mask").stringValue = "/Users/u/.local/share/claude/versions/*"
        let r = e.editedRule(maskOverride: nil)
        XCTAssertEqual(r.pattern, "/Users/u/.local/share/claude/versions/*")
        // путь (id строки) диалог не трогает
        XCTAssertEqual(r.path, "/Users/u/.local/bin/claude")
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
        let manual = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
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
        try field(e, "ame-mask").stringValue = "/Users/u/.local/share/claude/*"
        let r = e.editedRule(maskOverride: nil)
        XCTAssertEqual(r.name, "Клау")
        XCTAssertEqual(r.pattern, "/Users/u/.local/share/claude/*")
    }

    // MARK: - G-3 (ревью 1.3.0): переименование метки не ломает матчинг

    func testCLIRenameMaterializesOldAutoMask() throws {
        // CLI ядро матчит ИМЕНЕМ процесса; если переименовать «claude»→«Клау»
        // и молча остаться на «авто», ядро перестроится на несуществующий
        // процесс. Диалог обещает «имя — только отображение» — обещание
        // исполняется материализацией старой авто-маски в ручную
        let e = try buildEditor(cliRule())
        try field(e, "ame-name").stringValue = "Клау"
        let r = e.editedRule(maskOverride: nil)   // поле маски не тронуто: «*/claude»
        XCTAssertEqual(r.name, "Клау")
        XCTAssertEqual(r.pattern, "*/claude",
                       "rename CLI: матчинг держится прежней маской")
    }

    func testCLIRenameThenExplicitAutoReallySwitches() throws {
        // но явный «Как раньше (авто)» после rename — честное авто:
        // пользователь сам решил матчить новое имя
        let e = try buildEditor(cliRule())
        try field(e, "ame-name").stringValue = "Клау"
        let r = e.editedRule(maskOverride: "")
        XCTAssertNil(r.pattern)
        XCTAssertEqual(r.name, "Клау")
    }

    func testCLIRenameWithSyncedMaskStaysAuto() throws {
        // пользователь сам синхронизировал маску с новым именем → авто,
        // фиктивная ручная запись не плодится
        let e = try buildEditor(cliRule())
        try field(e, "ame-name").stringValue = "Клау"
        try field(e, "ame-mask").stringValue = "*/Клау"
        XCTAssertNil(e.editedRule(maskOverride: nil).pattern)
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

    // MARK: - readonly-поле реального пути (LR-45: что скопировать в маску)

    private func pathField(_ e: AppMatcherEditor) throws -> NSTextField {
        try XCTUnwrap(e.window.contentView?.descendantMarked("ame-path") as? NSTextField)
    }

    func testResolvedPathFieldShowsRealBinaryForSymlink() throws {
        let dir = try sandboxDir("lr45-path")
        try FileManager.default.createDirectory(atPath: dir + "/versions",
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/versions/2.1.335", contents: Data())
        let link = dir + "/claude"
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link,
                                                   withDestinationPath: "versions/2.1.335")
        let e = try buildEditor(AppRule(name: "claude", path: link,
                                        includeChildren: false, isCLI: true))
        let f = try pathField(e)
        XCTAssertTrue(f.stringValue.hasSuffix("/versions/2.1.335"),
                      "поле обязано показывать путь ядра, а не ссылку: \(f.stringValue)")
        XCTAssertFalse(f.stringValue.hasSuffix("/claude"),
                       "ссылочный путь в поле — вводит в заблуждение")
    }

    func testResolvedPathFieldReadOnlyButSelectable() throws {
        let e = try buildEditor(cliRule())
        let f = try pathField(e)
        XCTAssertFalse(f.isEditable, "реальный путь — не поле ввода")
        XCTAssertTrue(f.isSelectable, "без выделения его не скопировать")
    }

    func testResolvedPathPlainFileShowsItself() throws {
        // не-симлинк: поле = путь записи без мистики (на машине разработчика
        // ~/.local/bin/claude — ссылка, поэтому здесь только песочница)
        let dir = try sandboxDir("lr45-plain2")
        let plain = dir + "/tool"
        FileManager.default.createFile(atPath: plain, contents: Data())
        let e = try buildEditor(AppRule(name: "tool", path: plain,
                                        includeChildren: false, isCLI: true))
        // /var→/private — нормализация разрешающего слоя допустима, имя — наше
        let shown = try pathField(e).stringValue
        XCTAssertTrue(shown.hasSuffix("/tool"), shown)
    }

    func testResolvedPathUnderMaskFieldInChain() throws {
        // геометрия LR-4: поле встроено в цепочку между маской и подсказкой
        let e = try buildEditor(cliRule())
        let content = try XCTUnwrap(e.window.contentView)
        let mask = try XCTUnwrap(content.descendantMarked("ame-mask"))
        let path = try XCTUnwrap(content.descendantMarked("ame-path"))
        let hint = try XCTUnwrap(content.descendantMarked("ame-hint"))
        XCTAssertLessThan(path.frame.minY, mask.frame.minY - 1, "поле не ПОД маской")
        XCTAssertGreaterThan(path.frame.maxY, hint.frame.minY, "поле не НАД подсказкой")
    }

    // MARK: - позиция окна (урок пре-релизного ревью прогона №2, повторил на новом диалоге)

    func testDialogOpensCenteredNotInBottomLeftCorner() throws {
        let e = try buildEditor(cliRule())
        let screen = e.window.screen ?? NSScreen.main!
        XCTAssertGreaterThan(e.window.frame.origin.y, screen.frame.minY + 100,
            "диалог лёг в левый нижний угол — забыт center() (урок ListEditor)")
        XCTAssertLessThan(abs(e.window.frame.midX - screen.frame.midX), 2,
            "диалог не отцентрован по горизонтали")
    }

    // MARK: - живое предупреждение: показывается только когда маска НЕ ловит
    // реальный путь бинаря, и исчезает в момент, когда начинает ловить

    private func sandboxDir(_ name: String) throws -> String {
        let dir = NSTemporaryDirectory() + "awg-\(name)-\(getuid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func hint(_ e: AppMatcherEditor) throws -> String {
        try XCTUnwrap(e.window.contentView?.descendantMarked("ame-hint") as? NSTextField).stringValue
    }

    /// симлинк → versions/2.1.335 (кейс LR-43): префилл «*/claude» мимо — ворнинг
    func testWarningAppearsWhenAutoMaskSlipsSymlink() throws {
        let dir = try sandboxDir("lr46-sym")
        try FileManager.default.createDirectory(atPath: dir + "/versions",
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/versions/2.1.335", contents: Data())
        let link = dir + "/claude"
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link,
                                                   withDestinationPath: "versions/2.1.335")
        let e = try buildEditor(AppRule(name: "claude", path: link,
                                        includeChildren: false, isCLI: true))
        let h = try hint(e)
        XCTAssertTrue(h.contains("⚠"), "промах авто-условия — предупреждение:\n\(h)")
        XCTAssertTrue(h.contains("2.1.335"), "называет реальный путь ядра:\n\(h)")
        XCTAssertTrue(h.contains("/*"), "предлагает готовую маску каталога:\n\(h)")
    }

    func testWarningVanishesWhenTypedMaskCatchesBinary() throws {
        let dir = try sandboxDir("lr46-vanish")
        try FileManager.default.createDirectory(atPath: dir + "/versions",
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/versions/2.1.335", contents: Data())
        let link = dir + "/claude"
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link,
                                                   withDestinationPath: "versions/2.1.335")
        let e = try buildEditor(AppRule(name: "claude", path: link,
                                        includeChildren: false, isCLI: true))
        XCTAssertTrue(try hint(e).contains("⚠"))
        try field(e, "ame-mask").stringValue = "\(dir)/versions/*"
        e.refreshHint()
        let after = try hint(e)
        XCTAssertFalse(after.contains("⚠"), "ловит — предупреждения нет:\n\(after)")
    }

    func testWarningOnManualMaskThatMisses() throws {
        // отредактированная, но опечатанная маска — тоже ворнинг: после
        // сохранения трафик уйдёт «в остальной»
        let dir = try sandboxDir("lr46-manual")
        try FileManager.default.createDirectory(atPath: dir + "/bin",
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/bin/app", contents: Data())
        let link = dir + "/app-link"
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "bin/app")
        let e = try buildEditor(AppRule(name: "app", path: link,
                                        includeChildren: false, isCLI: true,
                                        pattern: dir + "/nope/*"))
        let h0 = try hint(e)
        XCTAssertTrue(h0.contains("⚠"), "ручная маска мимо бинаря:\n\(h0)")
        try field(e, "ame-mask").stringValue = "\(dir)/bin/*"
        e.refreshHint()
        let after = try hint(e)
        XCTAssertFalse(after.contains("⚠"))
    }

    func testSilentWhenMaskCatches() throws {
        // симлинк с тем же basename: «*/tool» ловит разрешённый путь — молчим
        // (предупреждение только под реальным промахом, без «работает!»)
        let dir = try sandboxDir("lr46-same")
        try FileManager.default.createDirectory(atPath: dir + "/opt",
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/opt/tool", contents: Data())
        let link = dir + "/tool"
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "opt/tool")
        let e = try buildEditor(AppRule(name: "tool", path: link,
                                        includeChildren: false, isCLI: true))
        let h = try hint(e)
        XCTAssertFalse(h.contains("⚠"), "зря паниковать нельзя:\n\(h)")
    }

    func testPlainBinarySilentToo() throws {
        let dir = try sandboxDir("lr46-plain")
        let plain = dir + "/tool"
        FileManager.default.createFile(atPath: plain, contents: Data())
        let e = try buildEditor(AppRule(name: "tool", path: plain,
                                        includeChildren: false, isCLI: true))
        let h = try hint(e)
        XCTAssertFalse(h.contains("⚠"), h)
    }

    func testWarningLineIsYellowAttributed() throws {
        // «жёлтым, как ворнинг»: строка красится systemYellow, база серая
        let dir = try sandboxDir("lr46-color")
        try FileManager.default.createDirectory(atPath: dir + "/v", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/v/1.0", contents: Data())
        let link = dir + "/tool"
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "v/1.0")
        let e = try buildEditor(AppRule(name: "tool", path: link,
                                        includeChildren: false, isCLI: true))
        let label = try XCTUnwrap(e.window.contentView?.descendantMarked("ame-hint") as? NSTextField)
        let asv = label.attributedStringValue
        var yellow = false
        asv.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: asv.length)) { c, _, _ in
            if c as? NSColor == .systemYellow { yellow = true }
        }
        XCTAssertTrue(yellow, "строка предупреждения обязана быть жёлтой")
    }
}
