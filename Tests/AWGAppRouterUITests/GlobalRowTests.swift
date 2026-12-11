import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Изоляция HOME: тесты НЕ должны трогать реальный state.json пользователя.
/// setenv("HOME") здесь — только для legacy-путей через NSHomeDirectory;
/// критичен именно Paths.appSupportOverride: FileManager.urls(for:
/// .applicationSupportDirectory) на HOME не смотрит (инцидент 30.11).
enum TestSandbox {
    static func isolate() {
        let home = NSTemporaryDirectory() + "awgapprouter-tests-\(getuid())"
        try? FileManager.default.createDirectory(
            atPath: home + "/Library/Application Support", withIntermediateDirectories: true)
        setenv("HOME", home, 1)
        Paths.appSupportOverride = URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/AWGAppRouter", isDirectory: true)
        // песочница HOME не спасает от XPC по Mach-имени — объявляем демон
        // «не установленным» (LR-23: тесты не должны трогать боевой демон)
        setenv("AWG_NO_DAEMON", "1", 1)
    }

    /// пустой store перед классом: классы XCTest идут в алфавитном порядке
    /// и синглтон Store переносит остатки фикстур между классами — golden
    /// без сброса ловил фантомные расхождения (30.11)
    static func resetStore() {
        let store = Store.shared
        for s in store.servers { store.removeServer(id: s.id) }
        for i in stride(from: store.apps.count - 1, through: 0, by: -1) {
            store.removeApp(at: i)
        }
    }
}

/// Регрессии ручного теста 30.11 (вторая итерация):
/// №1 — подписи «сервер не отвечает» залипали при зелёном снимке: дедуп
///      перерисовки не учитывал фазу сервера (снимок сменился — строка нет);
/// №2 — после block→включили сервер экран «перекосило» (коллапс ширины).
final class GlobalRowTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private let confText = """
    [Interface]
    PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
    Address = 10.66.0.2/32
    DNS = 172.29.172.254
    MTU = 1420

    [Peer]
    PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
    PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
    Endpoint = 192.0.2.10:31101
    PersistentKeepalive = 25
    """

    private func makeWindowOnServersTab() -> (NSWindow, MainViewController) {
        _ = NSApplication.shared
        // свежий мир: два сервера (Альфа включён, Бета выключен), выбор — Бета
        let store = Store.shared
        for s in store.servers { store.removeServer(id: s.id) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("conf-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (n, host) in [("Альфа", "192.0.2.10"), ("Бета", "vpn-b.example.net")] {
            let url = dir.appendingPathComponent("\(n).conf")
            try! confText.replacingOccurrences(of: "192.0.2.10", with: host)
                .write(to: url, atomically: true, encoding: .utf8)
            _ = try! store.importServer(from: url)   // enabled=false — тюрьма
        }
        store.setServerEnabled("srv-1", true)
        store.setGlobalChoice("srv-2")

        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 985, height: 778))
        func findSegment(_ v: NSView) -> NSSegmentedControl? {
            if let s = v as? NSSegmentedControl { return s }
            for sub in v.subviews { if let s = findSegment(sub) { return s } }
            return nil
        }
        win.contentView?.layoutSubtreeIfNeeded()
        let seg = findSegment(win.contentView!)!
        // по label: порядок вкладок менялся (LR-22), «Туннели» — последний
        seg.selectedSegment = (0..<seg.segmentCount).first { seg.label(forSegment: $0) == "Туннели" } ?? -1
        _ = seg.target!.perform(seg.action!)
        win.contentView?.layoutSubtreeIfNeeded()
        return (win, vc)
    }

    /// инварианты ширины на вкладке серверов (тот же класс, что у geometry)
    private func assertLayoutSound(_ win: NSWindow, _ tag: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        guard let content = win.contentView,
              let outer = content.subviews.first as? NSStackView else {
            return XCTFail("\(tag): нет outer stack", file: file, line: line)
        }
        let b = content.bounds
        for v in outer.arrangedSubviews where !v.isHidden {
            let r = v.convert(v.bounds, to: content)
            if ProcessInfo.processInfo.environment["GEOM_DEBUG"] == "1" {
                print("GEOM \(tag): \(type(of: v)) x=\(r.minX) w=\(r.width)")
            }
            XCTAssertEqual(r.minX, 12, accuracy: 1.5,
                           "\(tag): \(type(of: v)) съехала по X → minX=\(r.minX) (коллапс?)",
                           file: file, line: line)
            XCTAssertEqual(r.width, b.width - 24, accuracy: 1.5,
                           "\(tag): \(type(of: v)) не на всю ширину → w=\(r.width) vs \(b.width - 24)",
                           file: file, line: line)
        }
    }

    func testHintTracksPhaseWithoutStalenessAndWithoutCollapse() {
        let (win, vc) = makeWindowOnServersTab()
        defer { win.close() }

        func snap(_ g: Int, phase2: ServerPhase, enabled2: Bool, actual: String) -> DaemonState {
            DaemonState(generation: g, bootID: "test", boxRunning: true, tunUp: true,
                        servers: [
                            ServerState(id: "srv-1", name: "Альфа", enabled: true, phase: .up),
                            ServerState(id: "srv-2", name: "Бета", enabled: enabled2, phase: phase2),
                        ],
                        globalChoice: "srv-2", globalActual: actual)
        }

        // шаг 1: Бета выключен → ожидаем красное «заблокирован»
        vc.applyStatus(snap(1, phase2: .off, enabled2: false, actual: "block"))
        win.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(vc.globalRowProbe.hint.contains("заблокирован"), vc.globalRowProbe.hint)
        assertLayoutSound(win, "block")

        // шаг 2: Бета включили, но ещё не live («туннель поднимается»)
        vc.applyStatus(snap(2, phase2: .down, enabled2: true, actual: ""))
        win.contentView?.layoutSubtreeIfNeeded()
        assertLayoutSound(win, "rising")

        // шаг 3: Бета dead (phase down, actual уже адрес) — ОРАНЖЕВОЕ «не отвечает»
        vc.applyStatus(snap(3, phase2: .down, enabled2: true, actual: "srv-2"))
        win.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(vc.globalRowProbe.hint.contains("не отвечает"), vc.globalRowProbe.hint)
        assertLayoutSound(win, "dead")

        // шаг 4 (баг №1): СМЕНИЛАСЬ ТОЛЬКО ФАЗА down→up — подпись обязана
        // перекраситься в нейтральную; раньше дедуп по sig её «съедал»
        vc.applyStatus(snap(4, phase2: .up, enabled2: true, actual: "srv-2"))
        win.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(vc.globalRowProbe.hint.contains("DNS через сервер"),
                      "рассинхрон: снимок зелёный, а строка — «\(vc.globalRowProbe.hint)»")
        assertLayoutSound(win, "live")   // баг №2: после перестройки строки геометрия цела
        XCTAssertEqual(vc.globalRowProbe.popupTitle, "Через «Бета»")
    }
}
