import XCTest
@testable import AWGAppRouterKit

/// LR-44: здоровье строки приложения для индикатора в таблице. Чистое ядро:
/// разрешённый путь (взгляд ядра, proc_pidpath) передаёт вызывающий — Kit без
/// FS, матрица проверяется словами. Ловля считается ТЕМ ЖЕ wildcard-regex,
/// что уходит в ядро — индикатор не может расходиться с конфигом.
final class LR44RowHealthTests: XCTestCase {

    private func cli(_ pattern: String? = nil) -> AppRule {
        AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                includeChildren: false, isCLI: true, pattern: pattern)
    }

    func testAutoCliPlainBinaryOk() {
        // не симлинк: ядро видит /…/bin/claude, авто «*/claude» ловит
        XCTAssertEqual(cli().matchHealth(resolvedPath: "/Users/u/.local/bin/claude"), .autoOk)
    }

    func testAutoCliSymlinkSlips() {
        // кейс LR-43: симлинк → versions/<версия>, basename стал версией
        XCTAssertEqual(cli().matchHealth(resolvedPath: "/Users/u/.local/share/claude/versions/2.1.335"),
                       .autoSlips(resolved: "/Users/u/.local/share/claude/versions/2.1.335"))
    }

    func testAutoCliSymlinkSameBasenameOk() {
        // симлинк сам по себе не приговор: если финальный компонент тот же,
        // авто ловит — дергать пользователя предупреждением нельзя
        XCTAssertEqual(cli().matchHealth(resolvedPath: "/opt/tools/claude"), .autoOk)
    }

    func testBundleEntryOkUnderBundleRoot() {
        let b = AppRule(name: "Safari",
                        path: "/Applications/Safari.app/Contents/MacOS/Safari",
                        bundlePath: "/Applications/Safari.app")
        XCTAssertEqual(b.matchHealth(resolvedPath:
                        "/Applications/Safari.app/Contents/MacOS/Safari"), .autoOk)
    }

    func testBundleEntrySlipsWhenBinaryEscapedBundle() {
        let b = AppRule(name: "Evil", path: "/Applications/Evil.app/Contents/MacOS/Evil",
                        bundlePath: "/Applications/Evil.app")
        XCTAssertEqual(b.matchHealth(resolvedPath: "/private/tmp/evil-real"),
                       .autoSlips(resolved: "/private/tmp/evil-real"))
    }

    func testManualMaskAlwaysCustom() {
        // отредактированная запись — синий индикатор, не предупреждение,
        // даже если маска про текущий path «не в тему» (смысл ручного
        // условия — пользователь знает лучше, процесс может жить где угодно)
        XCTAssertEqual(cli("*/versions/*").matchHealth(resolvedPath: "/x/y/2.1.335"),
                       .custom(mask: "*/versions/*"))
    }

    func testExactPathEntrySlipsThroughSymlink() {
        // не CLI, без бандла: авто = точный путь; симлинк → мимо
        let e = AppRule(name: "tool", path: "/usr/local/bin/tool", includeChildren: false)
        XCTAssertEqual(e.matchHealth(resolvedPath: "/opt/tool/tool.bin"),
                       .autoSlips(resolved: "/opt/tool/tool.bin"))
        XCTAssertEqual(e.matchHealth(resolvedPath: "/usr/local/bin/tool"), .autoOk)
    }

    // MARK: - G-8 (ревью 1.3.0): литеральные `*`/`?` в путях — не wildcard'ы

    func testLiteralStarInBundleIsNotWildcard() {
        // APFS легально допускает «*» в имени. autoMask разворачивается в
        // wildcard-regex ШИРЕ истинного условия ядра (regexEscaped), поэтому
        // здоровье авто-строки считается autoMatches, а не round-trip'ом маски
        let b = AppRule(name: "MyApp",
                        path: "/Applications/My*App.app/Contents/MacOS/MyApp",
                        bundlePath: "/Applications/My*App.app")
        XCTAssertEqual(b.matchHealth(resolvedPath:
                        "/Applications/My*App.app/Contents/MacOS/child"), .autoOk)
        XCTAssertEqual(b.matchHealth(resolvedPath:
                        "/Applications/MyZApp.app/Contents/MacOS/child"),
                       .autoSlips(resolved: "/Applications/MyZApp.app/Contents/MacOS/child"),
                       "звёздочка в имени бандла не обязана матчить произвольный символ")
    }

    func testLiteralStarInCLINameIsNotWildcard() {
        let c = AppRule(name: "to*ol", path: "/usr/bin/to*ol",
                        includeChildren: false, isCLI: true)
        XCTAssertEqual(c.matchHealth(resolvedPath: "/opt/to*ol"), .autoOk)
        XCTAssertEqual(c.matchHealth(resolvedPath: "/opt/toZol"),
                       .autoSlips(resolved: "/opt/toZol"),
                       "процесс toZol — не to*ol")
    }
}
