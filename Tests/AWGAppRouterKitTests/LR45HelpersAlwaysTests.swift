import XCTest
@testable import AWGAppRouterKit

/// LR-45: «Хелперы» убраны из UI как настройка — бандл всегда матчится
/// целиком (Electron/Chromium-хелперы живут в Contents/Frameworks/, их ловит
/// только regex по корню .app). Поле includeChildren остаётся в wire-формате
/// (старые state.json декодируются), но на поведение НЕ влияет: источник
/// правды — matchesChildren (есть бандл → дети матчатся; CLI/голый бинарь →
/// как раньше).
final class LR45HelpersAlwaysTests: XCTestCase {

    private func bundleRule(children: Bool) -> AppRule {
        AppRule(name: "Claude",
                path: "/Applications/Claude.app/Contents/MacOS/Claude",
                bundlePath: "/Applications/Claude.app",
                includeChildren: children)
    }

    func testBundleMatchesHelpersEvenWhenStoredFalse() {
        let rules = bundleRule(children: false).routeRules(outbound: "app-0")
        XCTAssertEqual(rules[0]["process_path_regex"] as? String,
                       "^/Applications/Claude\\.app/.*",
                       "сохранённый false игнорируется: бандл — всегда целиком")
        XCTAssertNil(rules[0]["process_path"], "точный путь только для без-бандла")
    }

    func testBundleWithoutExplicitPathSelfHeals() {
        // запись от старых сборок: bundlePath nil, но путь внутри .app →
        // самолечение даёт бандл → дети тоже матчатся (уже так, фиксируем)
        let r = AppRule(name: "Claude",
                        path: "/Applications/Claude.app/Contents/MacOS/Claude",
                        includeChildren: false)
        XCTAssertTrue(r.matchesChildren)
    }

    func testCLIAndBareBinaryKeepOldShape() {
        let cli = AppRule(name: "curl", path: "/usr/bin/curl",
                          includeChildren: false, isCLI: true)
        XCTAssertFalse(cli.matchesChildren)
        let bare = AppRule(name: "tool", path: "/opt/tool/bin/tool",
                           includeChildren: false)
        XCTAssertFalse(bare.matchesChildren)
        // и конфиг их прежний: голый бинарь — точный process_path
        let rules = bare.routeRules(outbound: "app-0")
        XCTAssertEqual(rules[0]["process_path"] as? String, "/opt/tool/bin/tool")
    }

    func testAutoMaskIgnoresStoredFalse() {
        XCTAssertEqual(bundleRule(children: false).autoMask,
                       "/Applications/Claude.app/*",
                       "префилл диалога — то же условие, что в конфиге")
    }

    func testFieldStillDecodesForWireCompat() throws {
        // старый state.json с false читается без падения; поле остаётся в
        // записи (round-trip не теряет данные), просто ни на что не влияет
        let old = #"[{"name":"a","path":"/Applications/A.app/Contents/MacOS/a","bundlePath":"/Applications/A.app","includeChildren":false}]"#
        let apps = try JSONDecoder().decode([AppRule].self, from: Data(old.utf8))
        XCTAssertEqual(apps[0].includeChildren, false)
        XCTAssertTrue(apps[0].matchesChildren)
    }

    func testChainFollowsBundleAlways() {
        var t = bundleRule(children: false)
        t.processTree = true
        let rules = t.routeRules(outbound: "app-0")
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[1]["process_chain_regex"] as? [String],
                       ["^/Applications/Claude\\.app/.*"])
    }
}
