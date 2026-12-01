import XCTest
@testable import AWGAppRouterKit

/// LR-27 шаг6: совпадение процессов из libproc-переписи с правилами приложений.
/// Чистый порт семантики appPidMap (ps -axo pid,comm): app.path — точное
/// совпадение пути исполняемого; includeChildren — любой процесс ВНУТРИ
/// bundlePath (префикс с слэшем — не «Safari” под SafariX»). Матчинг переехал
/// в Kit, потому что именно он был единственным смыслом в спавне `ps`.
final class PidMatcherTests: XCTestCase {
    private func app(_ path: String, bundle: String?, children: Bool) -> AppMatch {
        AppMatch(path: path, bundlePath: bundle, includeChildren: children)
    }

    func testExactPathMatch() {
        let apps = [app("/Applications/Firefox.app/Contents/MacOS/firefox",
                        bundle: "/Applications/Firefox.app", children: true)]
        let hits = PidMatcher.match([(11, "/Applications/Firefox.app/Contents/MacOS/firefox"),
                                     (12, "/sbin/launchd")], apps: apps)
        XCTAssertEqual(hits, [11: 0])
    }

    func testChildrenPrefixRequiresSlash() {
        // /Applications/Safari не должен «съесть» /Applications/SafariX/bin
        let apps = [app("/Applications/Safari.app/Contents/MacOS/Safari",
                        bundle: "/Applications/Safari.app", children: true)]
        let hits = PidMatcher.match([(21, "/Applications/Safari.app/Contents/Helpers/xpc"),
                                     (22, "/Applications/SafariX/bin/helper")], apps: apps)
        XCTAssertEqual(hits, [21: 0])
    }

    func testChildrenOffMeansOnlyExactPath() {
        let apps = [app("/Applications/App.app/Contents/MacOS/App",
                        bundle: "/Applications/App.app", children: false)]
        let hits = PidMatcher.match([(31, "/Applications/App.app/Contents/Helpers/xpc"),
                                     (32, "/Applications/App.app/Contents/MacOS/App")], apps: apps)
        XCTAssertEqual(hits, [32: 0], "без includeChildren дочерние не считаем")
    }

    func testLastRuleWinsOriginalQuirkPreserved() {
        // оригинальный цикл присваивает на КАЖДОМ совпадении → последнее
        // выигрывает; кворку 3+ года, поведение при порте менять нельзя
        let apps = [app("/x/a", bundle: "/bundle", children: true),
                    app("/x/b", bundle: "/bundle", children: true)]
        let hits = PidMatcher.match([(41, "/bundle/Contents/MacOS/helper")], apps: apps)
        XCTAssertEqual(hits, [41: 1])
    }

    func testNoBundlePathChildrenDoesNothing() {
        let apps = [app("/x/a", bundle: nil, children: true)]
        let hits = PidMatcher.match([(51, "/x/other")], apps: apps)
        XCTAssertTrue(hits.isEmpty)
    }
}
