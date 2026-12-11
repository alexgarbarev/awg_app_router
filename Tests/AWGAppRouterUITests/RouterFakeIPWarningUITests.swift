import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Фича 1 (решение хостки 11.12): ворнинг «роутер раздаёт fake-IP» рядом с
/// переключателем «Остальной трафик» — только когда детектор сработал, а
/// галочка перехвата выключена. Плюс галочка в Настройках (идентификатор,
/// цель/действие — по образцу settings-verbose).
final class RouterFakeIPWarningUITests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private func makeWindow() -> (NSWindow, MainViewController) {
        _ = NSApplication.shared
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 985, height: 778))
        win.contentView?.layoutSubtreeIfNeeded()
        return (win, vc)
    }

    func testWarningVisibilityMatrix() {
        let (win, vc) = makeWindow()
        defer { win.close() }
        func snap(_ g: Int, fake: Bool, intercept: Bool) -> DaemonState {
            DaemonState(generation: g, bootID: "test", boxRunning: true, tunUp: true,
                        globalChoice: "direct", globalActual: "direct",
                        dnsIntercept: intercept, routerFakeIP: fake,
                        routerFakeIPDetail: fake ? "github.com: 198.18.0.7 → 140.82.112.4" : "")
        }
        // ложная тревога выключена чисто
        vc.applyStatus(snap(1, fake: false, intercept: false))
        XCTAssertFalse(vc.routerFakeRowProbe.visible, "детектор молчит — ворнинга нет")
        // детектор сработал, галочка выключена — показываем
        vc.applyStatus(snap(2, fake: true, intercept: false))
        XCTAssertTrue(vc.routerFakeRowProbe.visible, "fake-IP + галочка выкл — ворнинг обязан быть")
        XCTAssertTrue(vc.routerFakeRowProbe.text.contains("fake-IP"), vc.routerFakeRowProbe.text)
        XCTAssertTrue(vc.routerFakeRowProbe.text.contains("Настройк"),
                      "текст обязан отправлять в Настройки, а не пугать абстракцией")
        XCTAssertEqual(vc.routerFakeRowProbe.tooltip,
                       "Проверка: github.com: 198.18.0.7 → 140.82.112.4")
        // галочка уже включена — предупреждение больше не нужно
        vc.applyStatus(snap(3, fake: true, intercept: true))
        XCTAssertFalse(vc.routerFakeRowProbe.visible, "перехват включён — рекомендация лишняя")
        // демон offline (nil-снимок) — не выдумываем состояние
        vc.applyStatus(nil)
        XCTAssertFalse(vc.routerFakeRowProbe.visible)
    }

    /// смена ТОЛЬКО флагов детектора/галочки обязана перекрашивать ряд —
    /// сигнатура перерисовки globalRow не была слепой к ним
    func testRedrawOnFlagChangeOnly() {
        let (win, vc) = makeWindow()
        defer { win.close() }
        let base = DaemonState(generation: 1, bootID: "test", boxRunning: true,
                               tunUp: true, globalChoice: "direct", globalActual: "direct")
        vc.applyStatus(base)
        XCTAssertFalse(vc.routerFakeRowProbe.visible)
        vc.applyStatus(DaemonState(generation: 2, bootID: "test", boxRunning: true,
                                   tunUp: true, globalChoice: "direct", globalActual: "direct",
                                   routerFakeIP: true, routerFakeIPDetail: "github.com: 198.18.0.7"))
        XCTAssertTrue(vc.routerFakeRowProbe.visible,
                      "fingerprint/сигнатура не заметили перемену — ворнинг залип скрытым")
    }

    func testKitHintLogic() {
        // чистая таблица истинности — без AppKit
        XCTAssertNil(GlobalHint.routerFakeIPWarning(dnsIntercept: false, routerFakeIP: false))
        XCTAssertNil(GlobalHint.routerFakeIPWarning(dnsIntercept: true, routerFakeIP: true))
        XCTAssertNotNil(GlobalHint.routerFakeIPWarning(dnsIntercept: false, routerFakeIP: true))
    }

    /// V21-02/03 (ревью 11.12): смена только детали вердикта обязана доходить
    /// до GUI и перекрашивать тултип (сигнатура перерисовки ряда не слепа к detail)
    func testTooltipRefreshOnDetailOnlyChange() {
        let (win, vc) = makeWindow()
        defer { win.close() }
        func snap(_ g: Int, _ d: String) -> DaemonState {
            DaemonState(generation: g, bootID: "test", boxRunning: true, tunUp: true,
                        globalChoice: "direct", globalActual: "direct",
                        routerFakeIP: true, routerFakeIPDetail: d)
        }
        vc.applyStatus(snap(1, "github.com: 198.18.0.7"))
        XCTAssertEqual(vc.routerFakeRowProbe.tooltip, "Проверка: github.com: 198.18.0.7")
        vc.applyStatus(snap(2, "cloudflare.com: 198.19.0.4"))
        XCTAssertEqual(vc.routerFakeRowProbe.tooltip, "Проверка: cloudflare.com: 198.19.0.4",
                       "сигнатура ряда не видит detail — тултип протух")
    }

    func testSettingsCheckboxWired() {
        _ = NSApplication.shared
        SettingsWindow.shared.build()
        let content = SettingsWindow.shared.window.contentView!
        let check = content.descendantMarked("settings-dns-intercept") as? NSButton
        XCTAssertNotNil(check, "галка перехвата DNS не собрана")
        XCTAssertEqual(check?.title,
                       "Перехватывать системный DNS (fake-IP для приложений getaddrinfo)")
        XCTAssertNotNil(check?.action, "галка без обработчика — декорация")
    }
}
