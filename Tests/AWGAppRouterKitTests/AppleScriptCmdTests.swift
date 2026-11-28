import XCTest
import AppKit
@testable import AWGAppRouterKit

/// N-1 (ревью 28.11): cmd с путями, содержащими ' и ", обязан компилироваться
/// как AppleScript (compile() — только парсит, НЕ исполняет, диалога пароля нет).
final class AppleScriptCmdTests: XCTestCase {

    func testShq() {
        XCTAssertEqual(AppleScriptCmd.shq("/tmp/a"), "'/tmp/a'")
        XCTAssertEqual(AppleScriptCmd.shq("/Users/o'brien/x"),
                     #"'/Users/o'\''brien/x'"#)
    }

    func testCompilePaths() throws {
        let paths = [
            "/Applications/AWG App Router.app/Contents/Resources",   // пробел
            "/Users/o'brien/AWG App Router.app",                      // апостроф
            "/Users/evil\"q/App.app",                                 // двойная кавычка
            "/Users/mixed\\back/AWG's \"weird\".app",                 // всё вместе
        ]
        for p in paths {
            let cmd = "codesign --verify --strict \(AppleScriptCmd.shq(p)) || exit 1; "
                + "install -m 0700 \(AppleScriptCmd.shq(p))/install-privileged.sh "
                + "/var/root/x.sh; sh /var/root/x.sh"
            let src = AppleScriptCmd.shellScriptSource(cmd)
            let script = NSAppleScript(source: src)
            var dict: NSDictionary?
            let ok = script?.compileAndReturnError(&dict) ?? false
            XCTAssertTrue(ok, "apple-script не компилирует: \(p) err=\(dict.map { "\($0)" } ?? "")")
        }
    }

    func testRuntimeRoundTrip() throws {
        // asq-строка после компиляции AppleScript должна отдать cmd дословно:
        // проверяем через return echo без привилегий (echo без admin — безопасно)
        let tricky = "/tmp/a b/o'brien\"q\".sh"
        let cmd = "printf '%s' \(AppleScriptCmd.shq(tricky))"
        let src = AppleScriptCmd.shellScriptSource(cmd, admin: false)
        let script = try XCTUnwrap(NSAppleScript(source: src))
        var dict: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&dict))
        let out = script.executeAndReturnError(&dict).stringValue
        XCTAssertEqual(out, tricky)
    }
}
