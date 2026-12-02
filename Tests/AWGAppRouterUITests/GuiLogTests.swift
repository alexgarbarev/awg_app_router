import XCTest
import AppKit
@testable import AWGAppRouterUI

/// LR-14 (живой ревью 1.1.5): контроль показал — на macOS 26 NSLog процесса
/// НЕ попадает в unified log (эксперимент MARKER: stderr есть, `log show` —
/// пусто), т.е. «gui (unified)» в Диагностике был фантомом и про клики
/// молчал физически. Канал — собственный файл journal: формат строки обязан
/// совпадать с timestampFilter Диагностики («yyyy-MM-dd HH:mm:ss …»).
final class GuiLogTests: XCTestCase {
    private var tmp: String!

    override func setUpWithError() throws {
        tmp = NSTemporaryDirectory() + "guilog-\(UUID().uuidString).log"
        GuiLog.pathOverride = tmp
        // LR-40: journal/trace живут под флагом диагностики — форматные тесты
        // пишут, когда он включён (молчание по умолчанию проверяет отдельный тест)
        UserDefaults.standard.set(true, forKey: GuiLog.diagKey)
    }
    override func tearDown() {
        GuiLog.pathOverride = nil
        UserDefaults.standard.removeObject(forKey: GuiLog.diagKey)
        try? FileManager.default.removeItem(atPath: tmp)
    }

    /// LR-40 (запрос 02.12: «не хочу заполнять чужой диск»): по умолчанию
    /// journal и XPC-трасса НЕ пишутся вообще — ни байта в файл
    func testJournalAndTraceMuteWithoutDiagnostics() throws {
        UserDefaults.standard.removeObject(forKey: GuiLog.diagKey)
        GuiLog.line("клик down win=Новый список hit=FirstMouseTextView")
        GuiLog.trace("xpc → status[heartbeat]")
        GuiLog.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp),
                       "файл журнала не должен даже создаваться в тихом режиме")
    }

    /// но сбойные строки (XPC ✗, отказ handshake) — единственный канал
    /// диагностики для пользователя — пишутся всегда
    func testAlwaysLinesSurviveQuietMode() throws {
        UserDefaults.standard.removeObject(forKey: GuiLog.diagKey)
        GuiLog.always("xpc ✗ status: демон не ответил (offline)")
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(raw.contains("xpc ✗ status: демон не ответил (offline)"), raw)
    }

    func testLineWritesTimestampedLineAndLogsNSLog() throws {
        GuiLog.line("клик down win=Новый список hit=FirstMouseTextView")
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        let head = String(raw.prefix(19))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        XCTAssertNotNil(fmt.date(from: head), "префикс строки — таймстамп для timestampFilter, got \(head)")
        XCTAssertTrue(raw.contains("клик down win=Новый список hit=FirstMouseTextView"), raw)
    }

    func testRotationKeepsJournalBounded() throws {
        // ~600 КБ мусора до верхней границы ротации
        let junk = String(repeating: "x", count: 200)
        var blob = ""
        while blob.utf8.count < 600 * 1024 { blob += junk + "\n" }
        try blob.write(toFile: tmp, atomically: true, encoding: .utf8)
        GuiLog.line("последняя")
        GuiLog.flush()
        let size = (try Data(contentsOf: URL(fileURLWithPath: tmp))).count
        XCTAssertLessThan(size, 512 * 1024, "после записи за верхним порогом журнал ужат")
        let tail = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(tail.hasSuffix("последняя\n"), "новая строка сохранена при ротации")
    }

    /// LR-34: XPC-трассировка требует порядка событий внутри секунды — у
    /// trace-строк префикс «yyyy-MM-dd HH:mm:ss.SSS»; первые 19 символов
    /// остаются читаемыми фильтром Диагностики (timestampFilter)
    func testTraceLineCarriesMillisecondsAndKeepsFilterPrefix() throws {
        GuiLog.trace("xpc → status")
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        let head = String(raw.prefix(23))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        XCTAssertNotNil(fmt.date(from: head), "префикс с мс, got \(head)")
        XCTAssertNotNil(Int(head.suffix(3)), "дробная часть — миллисекунды, got \(head)")
        XCTAssertTrue(raw.contains("xpc → status"), raw)
    }

    func testClickLineCarriesWindowHitAndResponder() throws {        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                           styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "Новый список"
        let v = FirstMouseTextView(frame: NSRect(x: 10, y: 10, width: 100, height: 40))
        win.contentView?.addSubview(v)
        win.makeFirstResponder(v)
        let ev = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                                                  location: NSPoint(x: 30, y: 30),
                                                  modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1))
        let s = GuiLog.clickLine(ev, kind: "down", win: win)
        XCTAssertTrue(s.contains("win=Новый список"), s)
        XCTAssertTrue(s.contains("hit=FirstMouseTextView"), s)
        XCTAssertTrue(s.contains("responder=FirstMouseTextView"), s)
        XCTAssertTrue(s.contains("key="), s)
    }
}
