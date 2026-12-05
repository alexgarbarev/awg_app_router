import XCTest
@testable import AWGAppRouterKit

/// LR-43 «маска вместо regex»: пользователь задаёт то, что матчит ядро,
/// wildcard-маской (`*` — любая последовательность, включая `/`; `?` — любой
/// символ). Mask компилируется в анкоренный RE2-regex ПО ПОСТРОЕНИЮ —
/// битый паттерн из диалога в принципе невыразим (битый regex = box не
/// стартует, проверено спайком: exit=1). Ядро матчит РАЗРЕШЁННЫЙ путь
/// бинаря (proc_pidpath, симлинки развёрнуты) — маска описывает его.
final class LR43MatcherMaskTests: XCTestCase {

    // MARK: wildcardToRegex

    func testBundleMaskCompilesToAnchoredRegex() {
        XCTAssertEqual(AWGProfileTools.wildcardToRegex("/Applications/Safari.app/*"),
                       #"^/Applications/Safari\.app/.*$"#)
    }

    func testExactPathBecomesAnchoredLiteral() {
        XCTAssertEqual(AWGProfileTools.wildcardToRegex("/bin/claude"), "^/bin/claude$")
    }

    func testQuestionMarkIsAnySingleChar() {
        XCTAssertEqual(AWGProfileTools.wildcardToRegex("/a?b"), "^/a.b$")
    }

    func testMetacharsAreEscapedLiterally() {
        // точки в путях и версиях — самая частая живность: становятся \.
        XCTAssertEqual(AWGProfileTools.wildcardToRegex("1.2.3/*"), #"^1\.2\.3/.*$"#)
        XCTAssertEqual(AWGProfileTools.wildcardToRegex("a+b(c)[d]{1}|^$.()"),
                       #"^a\+b\(c\)\[d\]\{1\}\|\^\$\.\(\)$"#)
        XCTAssertEqual(AWGProfileTools.wildcardToRegex(#"a\b"#), #"^a\\b$"#)
    }

    func testEmptyMaskAnchorsToNothing() {
        // генератор трактует пустую маску как «авто»; функция лишь не врёт
        XCTAssertEqual(AWGProfileTools.wildcardToRegex(""), "^$")
    }

    func testStarSpansSlashes() throws {
        // отличие от shell-glob: `*` ест и `/` — «всё дерево под каталогом»
        let re = try NSRegularExpression(
            pattern: AWGProfileTools.wildcardToRegex("/Users/u/.local/share/claude/*"))
        let s = "/Users/u/.local/share/claude/versions/2.1.335"
        XCTAssertNotNil(re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)))
    }

    func testDoubleStarIsJustTwoStars() {
        XCTAssertEqual(AWGProfileTools.wildcardToRegex("a**b"), "^a.*.*b$")
    }

    // MARK: AppRule.pattern — генерация правил

    func testManualMaskOverridesAnyEntryType() {
        let r = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                        includeChildren: false, isCLI: true,
                        pattern: "/Users/u/.local/share/claude/versions/*")
        let rules = r.routeRules(outbound: "app-0")
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules[0]["process_path_regex"] as? String,
                       #"^/Users/u/\.local/share/claude/versions/.*$"#)
        XCTAssertNil(rules[0]["process_name"], "ручной паттерн выключает авто-условия")
        XCTAssertNil(rules[0]["process_path"])
        XCTAssertEqual(rules[0]["action"] as? String, "route")
        XCTAssertEqual(rules[0]["outbound"] as? String, "app-0")
    }

    func testManualMaskWithProcessTreeEmitsSameRegexIntoChain() {
        let r = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                        includeChildren: false, isCLI: true, processTree: true,
                        pattern: "/Users/u/.local/share/claude/versions/*")
        let rules = r.routeRules(outbound: "app-3")
        XCTAssertEqual(rules.count, 2)
        // дрейф базового и chain-паттерна исключён: одна и та же строка
        XCTAssertEqual(rules[1]["process_chain_regex"] as? [String],
                       [rules[0]["process_path_regex"] as! String])
    }

    func testManualMaskDnsRulesMirrorRouteConditions() {
        let r = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                        includeChildren: false, isCLI: true, processTree: true,
                        pattern: "*/claude")
        let route = r.routeRules(outbound: "app-1")
        let dns = r.dnsRules(server: "role-app-1")
        XCTAssertEqual(route.count, dns.count)
        for (rr, dr) in zip(route, dns) {
            let strip: ([String: Any]) -> [String: Any] = { d in
                d.filter { !["action", "outbound", "server"].contains($0.key) }
            }
            XCTAssertEqual(Set(strip(rr).keys), Set(strip(dr).keys))
            // G-9 (ревью 1.3.0): chain — массив; каст `as? String` давал nil с
            // обеих сторон, и сравнение превращалось в пустое утверждение
            let value: ([String: Any], String) -> String = { d, k in
                (d[k] as? String) ?? (d[k] as? [String])?.description ?? "\u{0}"
            }
            for k in ["process_path_regex", "process_chain_regex",
                      "process_name", "process_path"] where strip(rr)[k] != nil {
                XCTAssertEqual(value(strip(rr), k), value(strip(dr), k), "зеркало: \(k)")
            }
        }
    }

    func testNilPatternKeepsAutoConditionsByteIdentical() {
        // LR-43 не должен сдвинуть ни одного авто-байта (голдены конфига)
        let cli = AppRule(name: "curl", path: "/usr/bin/curl",
                          includeChildren: false, isCLI: true)
        XCTAssertEqual(cli.routeRules(outbound: "app-0")[0]["process_name"] as? String, "curl")
        let app = AppRule(name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari")
        XCTAssertEqual(app.routeRules(outbound: "app-1")[0]["process_path_regex"] as? String,
                       #"^/Applications/Safari\.app/.*"#)
    }

    func testEmptyPatternNormalizesToAuto() {
        let r = AppRule(name: "curl", path: "/usr/bin/curl",
                        includeChildren: false, isCLI: true, pattern: "  ")
        XCTAssertNil(r.pattern, "пустая/пробельная маска = авто")
        XCTAssertEqual(r.routeRules(outbound: "app-0")[0]["process_name"] as? String, "curl")
    }

    func testEmptyBundlePathDecodesToNil() throws {
        // K-5 (аудит 05.12): bundlePath "" как non-nil давал matchesChildren
        // и process_path_regex «^/.*» — правило угоняло ВЕСЬ трафик системы.
        // Пустое значение = nil; самолечение бандла — только по реальному пути
        let json = #"{"name":"Firefox","path":"/opt/firefox/firefox","bundlePath":""}"#
        let r = try JSONDecoder().decode(AppRule.self, from: Data(json.utf8))
        XCTAssertNil(r.bundlePath)
        XCTAssertFalse(r.matchesChildren, "пустой bundlePath + небанловый путь — не «дети бандла»")
        let rules = r.routeRules(outbound: "app-0")
        let dump = String(data: (try? JSONSerialization.data(
            withJSONObject: rules, options: [.sortedKeys])) ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(dump.contains("^/.*"), "запрет all-path regex: \(dump)")
    }

    func testDecodeLegacyStateWithoutPatternKey() throws {
        let legacy = #"{"name":"claude","path":"/usr/bin/claude","includeChildren":false,"isCLI":true}"#
        let r = try JSONDecoder().decode(AppRule.self, from: Data(legacy.utf8))
        XCTAssertNil(r.pattern)
        XCTAssertEqual(r.routeRules(outbound: "app-0")[0]["process_name"] as? String, "claude")
    }

    func testPatternSurvivesCodableRoundTrip() throws {
        let r = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                        includeChildren: false, isCLI: true,
                        pattern: "/Users/u/.local/share/claude/*")
        let back = try JSONDecoder().decode(AppRule.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back, r)
    }

    // MARK: autoMask — честный префилл диалога

    func testAutoMaskPrefillsPerEntryType() {
        let cli = AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                          includeChildren: false, isCLI: true)
        XCTAssertEqual(cli.autoMask, "*/claude")
        let bundle = AppRule(name: "Safari",
                             path: "/Applications/Safari.app/Contents/MacOS/Safari")
        XCTAssertEqual(bundle.autoMask, "/Applications/Safari.app/*")
        let exact = AppRule(name: "tool", path: "/opt/homebrew/bin/tool",
                            includeChildren: false)
        XCTAssertEqual(exact.autoMask, "/opt/homebrew/bin/tool")
    }

    // MARK: PidMatcher — взгляд ядра на ручной паттерн

    private func manualApp(_ mask: String) -> AppMatch {
        AppMatch(path: "/Users/u/.local/bin/claude", bundlePath: nil,
                 includeChildren: false, pattern: mask)
    }

    func testManualMaskMatchesResolvedVersionedBinary() {
        let m = PidMatcher.match(
            [(pid: 1, path: "/Users/u/.local/share/claude/versions/2.1.335")],
            apps: [manualApp("/Users/u/.local/share/claude/versions/*")])
        XCTAssertEqual(m, [1: 0])
    }

    func testManualMaskCoversFutureVersionWithoutUpdateWindow() {
        // ради этого вся механика: апдейт бинаря уже под правилом
        let m = PidMatcher.match(
            [(pid: 7, path: "/Users/u/.local/share/claude/versions/9.9.999")],
            apps: [manualApp("/Users/u/.local/share/claude/versions/*")])
        XCTAssertEqual(m, [7: 0])
    }

    func testManualMaskIgnoresSymlinkPath() {
        // маска про versions не должна ловить сам симлинк (ядро его не видит,
        // а UI не должен рисовать совпадение там, где ядро его не поставит)
        let m = PidMatcher.match(
            [(pid: 2, path: "/Users/u/.local/bin/claude")],
            apps: [manualApp("/Users/u/.local/share/claude/versions/*")])
        XCTAssertEqual(m, [:])
    }

    func testNameLikeMaskMatchesOnlyEndingPaths() {
        // */claude == basename-маска по полному пути (аналог process_name, но
        // по разрешённому пути ядра); дети покрываются ядром chain-правилом,
        // в tally их не было и с авто-записями — семантика та же
        let hit = PidMatcher.match(
            [(pid: 3, path: "/opt/tools/claude")],
            apps: [AppMatch(path: "/opt/tools/claude", bundlePath: nil,
                            includeChildren: false, pattern: "*/claude")])
        XCTAssertEqual(hit, [3: 0])
        let miss = PidMatcher.match(
            [(pid: 4, path: "/usr/bin/python3")],
            apps: [AppMatch(path: "/opt/tools/claude", bundlePath: nil,
                            includeChildren: false, pattern: "*/claude")])
        XCTAssertEqual(miss, [:])
    }

    func testAutoEntriesBeholdAsBefore() {
        // pattern=nil (дефолт аргумента) — старый порт семантики нетронут
        let m = PidMatcher.match(
            [(pid: 5, path: "/Applications/Foo.app/Contents/Frameworks/Helper")],
            apps: [AppMatch(path: "/Applications/Foo.app/Contents/MacOS/Foo",
                            bundlePath: "/Applications/Foo.app", includeChildren: true)])
        XCTAssertEqual(m, [5: 0])
    }
}
