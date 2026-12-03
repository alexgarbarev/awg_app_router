import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-44: индикатор здоровья в колонке имени. Чистая статика — глиф/цвет/
/// тултип по записи и разрешённому пути; таблица лишь рисует результат.
final class AppMatchBadgeTests: XCTestCase {

    private func cli(pattern: String? = nil, enabled: Bool = true) -> AppRule {
        AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                includeChildren: false, isCLI: true,
                serverID: "", processTree: false, enabled: enabled, pattern: pattern)
    }

    func testSlipsRowGetsOrangeWarning() {
        let b = MainViewController.appMatchBadge(
            for: cli(), resolved: "/Users/u/.local/share/claude/versions/2.1.335")
        XCTAssertEqual(b?.glyph, "⚠")
        XCTAssertEqual(b?.color, .systemOrange)
        // тултип обязан назвать путь ядра и дать готовую маску — чтобы
        // пользователь понял, что печатать, без чтения документации
        XCTAssertTrue(b?.tip.contains("versions/2.1.335") == true, b?.tip ?? "")
        XCTAssertTrue(b?.tip.hasSuffix("/*") == true
            || b?.tip.contains("versions/*") == true, "нет подсказки маски:\n\(b?.tip ?? "")")
    }

    func testManualRowGetsBlueCustomNotWarning() {
        let b = MainViewController.appMatchBadge(
            for: cli(pattern: "/Users/u/.local/share/claude/*"), resolved: "/x/2.1.335")
        XCTAssertEqual(b?.glyph, "✎")
        XCTAssertEqual(b?.color, .systemBlue)
        XCTAssertTrue(b?.tip.contains("/Users/u/.local/share/claude/*") == true)
    }

    func testHealthyAutoRowHasNoBadge() {
        XCTAssertNil(MainViewController.appMatchBadge(for: cli(),
                    resolved: "/Users/u/.local/bin/claude"))
    }

    func testDisabledRowStaysQuiet() {
        // правила нет в конфиге — говорить про «промах» не о чем
        XCTAssertNil(MainViewController.appMatchBadge(
            for: cli(enabled: false), resolved: "/x/versions/2.1.335"))
    }

    func testMissingBinaryNotCondemned() {
        // путь не существует на диске → resolvingSymlinksInPath вернёт его же,
        // авто-маска «*/tool» совпадает со строкой — не пугаем до запуска
        let r = AppRule(name: "tool", path: "/nonexistent/dir/tool",
                        includeChildren: false, isCLI: true)
        XCTAssertNil(MainViewController.appMatchBadge(for: r,
                    resolved: "/nonexistent/dir/tool"))
    }
}
