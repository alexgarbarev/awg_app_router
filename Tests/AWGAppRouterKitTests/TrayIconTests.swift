import XCTest
@testable import AWGAppRouterKit

/// Иконка трея = состояние двух дорог: верхняя ветка — приложения (⊖ туннель,
/// ✕ сломан/темница), нижняя линия — «остальной трафик» (сплошная = напрямую,
/// ⊖ = через сервер, пунктир с ✕ = сервер выбран, но не работает). Ядро off —
/// одна прямая линия. Диктат 30.11:_health_ видна как «сломанный» слой, не как
/// отдельный режим.
final class TrayIconTests: XCTestCase {
    private func srv(_ id: String, _ phase: ServerPhase, enabled: Bool = true) -> ServerState {
        ServerState(id: id, name: id, enabled: enabled, phase: phase, endpoint: "")
    }
    private let up = ServerState(id: "srv-1", name: "а", enabled: true, phase: .up)
    private let down = ServerState(id: "srv-1", name: "а", enabled: true, phase: .down)
    private let offSrv = ServerState(id: "srv-1", name: "а", enabled: false, phase: .off)

    func testOffAndNoSnapshot() {
        XCTAssertEqual(TrayIcon.pick(nil), .off)
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .off)), .off)
    }

    func testAppLane() {
        let d = DaemonState(mode: .running, tunUp: true, servers: [up])
        XCTAssertEqual(TrayIcon.pick(d).app, .vpn)
        // prison (0 включённых) и мёртвый туннель — сломанная ветка (03)
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true,
                                                 servers: [offSrv])).app, .vpnBroken)
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true,
                                                 servers: [down])).app, .vpnBroken)
        // включён, но ещё только поднимается: туннель существует — не «сломан»
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true,
                                                 servers: [srv("srv-1", .starting)])).app, .vpn)
        // tun лёг — туннеля фактически нет
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: false,
                                                 servers: [up])).app, .vpnBroken)
        // нет серверов вообще, но ядро работает — это темница (защита без
        // туннеля), верхняя ветка ✕, не «прямая дорога»
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true,
                                                 servers: [])).app, .vpnBroken)
    }

    func testDirectLaneKnowsAboutSeal() {
        // K-8 (аудит 05.12): при мёртвом tun демон печатает WAN безусловно
        // (Supervisor seal без учёта globalChoice) — «напрямую» физически
        // невозможно, иконка обязана это показывать, а не здоровую линию
        let sealed = DaemonState(mode: .running, tunUp: false, sealed: true,
                                 servers: [offSrv], globalChoice: "direct")
        XCTAssertEqual(TrayIcon.pick(sealed).global, .vpnBroken,
                       "запечатанный WAN + выбранный direct = дорога мертва")
        let healthy = DaemonState(mode: .running, tunUp: true, servers: [up],
                                  globalChoice: "direct")
        XCTAssertEqual(TrayIcon.pick(healthy).global, .direct)
    }

    func testGlobalLane() {
        let d = DaemonState(mode: .running, tunUp: true, servers: [up])
        XCTAssertEqual(TrayIcon.pick(d).global, .direct)
        // выбран живой сервер → ⊖ (07)
        let g = DaemonState(mode: .running, tunUp: true, servers: [up],
                            globalChoice: "srv-1", globalActual: "srv-1")
        XCTAssertEqual(TrayIcon.pick(g).global, .vpn)
        // выбор не применён / сервер мёртв / seal — сломанная линия (02/05)
        let stale = DaemonState(mode: .running, tunUp: true, servers: [up],
                                globalChoice: "srv-1", globalActual: "direct")
        XCTAssertEqual(TrayIcon.pick(stale).global, .vpnBroken)
        let dead = DaemonState(mode: .running, tunUp: true, servers: [down],
                               globalChoice: "srv-1", globalActual: "srv-1")
        XCTAssertEqual(TrayIcon.pick(dead).global, .vpnBroken)
        let sealed = DaemonState(mode: .running, tunUp: true, sealed: true, servers: [up],
                                 globalChoice: "srv-1", globalActual: "srv-1")
        XCTAssertEqual(TrayIcon.pick(sealed).global, .vpnBroken)
        // выбор = выключенный сервер: молчание предумолено тюрьмой (06)
        let pg = DaemonState(mode: .running, tunUp: true, servers: [offSrv],
                             globalChoice: "srv-1", globalActual: "block")
        XCTAssertEqual(TrayIcon.pick(pg).global, .vpnBroken)
    }

    func testTableMatchesDesignerStates() {
        // 01 прямая линия
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .off)),
                       TrayIconState(app: .direct, global: .direct))
        // 03 direct + VPN broken (тюрьма + direct)
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true,
                                                 servers: [offSrv])),
                       TrayIconState(app: .vpnBroken, global: .direct))
        // 02 VPN + direct (туннель приложений, остальное прямо)
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true, servers: [up])),
                       TrayIconState(app: .vpn, global: .direct))
        // 07 VPN + VPN
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true, servers: [up],
                                                 globalChoice: "srv-1", globalActual: "srv-1")),
                       TrayIconState(app: .vpn, global: .vpn))
        // 04 VPN broken + VPN (туннель приложений мёртв, остальное через живой сервер)
        XCTAssertEqual(TrayIcon.pick(DaemonState(mode: .running, tunUp: true,
                                                 servers: [down, ServerState(id: "srv-2", name: "б",
                                                                             enabled: true, phase: .up)],
                                                 globalChoice: "srv-2", globalActual: "srv-2")),
                       TrayIconState(app: .vpnBroken, global: .vpn))
    }
}
