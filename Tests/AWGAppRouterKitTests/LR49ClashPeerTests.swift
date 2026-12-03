import XCTest
import Darwin
@testable import AWGAppRouterKit

/// LR-49: секрет clash_api не уезжает чужому слушателю порта.
/// Pure — сравнение фактов; FFI-скан —Integration-тест на СОБСТВЕННЫХ
/// fd-ках процесса (создали listener → ядро обязано показать его нам).
final class LR49ClashPeerTests: XCTestCase {
    private func fact(_ port: UInt16, tcp: Bool = true, listen: Bool = true) -> ClashPeer.SocketFact {
        .init(isTCP: tcp, isListening: listen, localPortBigEndian: port.bigEndian)
    }

    func testListeningTCPPortAccepted() {
        XCTAssertTrue(ClashPeer.ownsListener([fact(39080)], port: 39080))
    }

    func testWrongPortRejected() {
        XCTAssertFalse(ClashPeer.ownsListener([fact(1234)], port: 39080),
                       "слушает не тот порт — атака через другой bind")
    }

    func testEstablishedConnectionIsNotListener() {
        XCTAssertFalse(ClashPeer.ownsListener([fact(39080, listen: false)], port: 39080),
                       "соединённый сокет на том же порту — не доказательство владения LISTEN")
    }

    func testUDPNotCounted() {
        XCTAssertFalse(ClashPeer.ownsListener([fact(39080, tcp: false)], port: 39080))
    }

    func testEmptyFactsFailClosed() {
        XCTAssertFalse(ClashPeer.ownsListener([], port: 39080))
    }

    // MARK: - FFI-предпосылки (не принимаем на веру)

    /// LOCAL_PEERPID на TCP — мёртв (EPROTONOSUPPORT): этот путь закрыт,
    /// скан fd-ов box — единственный честный. Тест фиксирует ЗНАНИЕ, а не
    /// надежду: если когда-нибудь заработает — скан можно упростить.
    func testLocalPeerPidUnsupportedOnTCP() throws {
        let lfd = socket(AF_INET, SOCK_STREAM, 0)
        guard lfd >= 0 else { return XCTFail("socket") }
        defer { close(lfd) }
        var la = sockaddr_in()
        la.sin_family = sa_family_t(AF_INET)
        la.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &la.sin_addr)
        let br = withUnsafePointer(to: &la) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard br == 0, listen(lfd, 1) == 0 else { return XCTFail("bind/listen: \(errno)") }
        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(lfd, $0, &blen) }
        }
        let cfd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(cfd) }
        let cr = withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(cfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard cr == 0 else { return XCTFail("connect: \(errno)") }
        var pid = pid_t(-1)
        var len = socklen_t(MemoryLayout<pid_t>.size)
        let gr = getsockopt(cfd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len)
        XCTAssertNotEqual(gr, 0, "LOCAL_PEERPID на TCP вдруг заработал — пересмотреть гейт")
    }

    /// Интеграция: наш скан обязан найти наш же свежий listener.
    func testProcScanFindsOwnListener() throws {
        let lfd = socket(AF_INET, SOCK_STREAM, 0)
        guard lfd >= 0 else { return XCTFail("socket") }
        defer { close(lfd) }
        var la = sockaddr_in()
        la.sin_family = sa_family_t(AF_INET)
        la.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &la.sin_addr)
        let br = withUnsafePointer(to: &la) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard br == 0, listen(lfd, 1) == 0 else { return XCTFail("bind/listen: \(errno)") }
        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(lfd, $0, &blen) }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        // G-5 (ревью партии 1): UDP-сокет на ТОМ ЖЕ номере порта — грубая
        // память union pri_udp под видом tcpssi полей; прод-фильтр по
        // soi_type обязан его отсечь (иначе ownsListener на UDP-мусоре)
        let ufd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(ufd) }
        var ua = sockaddr_in()
        ua.sin_family = sa_family_t(AF_INET)
        ua.sin_port = bound.sin_port
        inet_pton(AF_INET, "127.0.0.1", &ua.sin_addr)
        _ = withUnsafePointer(to: &ua) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(ufd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let facts = Self.scanOwnSocketFacts()
        XCTAssertFalse(facts.isEmpty, "proc_pidinfo не отдал ни одного сокета своего процесса")
        XCTAssertTrue(facts.allSatisfy { $0.isTCP }, "зеркало прод-скана: не-TCP в факты не входит")
        XCTAssertTrue(ClashPeer.ownsListener(facts, port: port),
                      "ядро показало наши fd, но не узнало наш LISTEN :\(port)")
        XCTAssertFalse(ClashPeer.ownsListener(facts, port: port == 55_555 ? 1 : 55_555),
                       "проверка обязана различать порты")
    }

    /// точная копия обвязки супервизора (свой процесс): фильтр soi_type ДО
    /// чтения union pri_tcp (G-5) — как в boxHoldsClashListener
    private static func scanOwnSocketFacts() -> [ClashPeer.SocketFact] {
        var res: [ClashPeer.SocketFact] = []
        let n = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard n > 0 else { return res }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: max(1, Int(n) / stride))
        let m = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &fds, n)
        guard m > 0 else { return res }
        for i in 0..<max(1, Int(m) / stride) {
            guard fds[i].proc_fdtype == Int32(PROX_FDTYPE_SOCKET) else { continue }
            var si = socket_fdinfo()
            let r = proc_pidfdinfo(getpid(), fds[i].proc_fd, PROC_PIDFDSOCKETINFO,
                                   &si, Int32(MemoryLayout<socket_fdinfo>.size))
            // ДО union — только SOCK_STREAM (прод так же; у UDP свои поля)
            guard r > 0, si.psi.soi_type == Int32(SOCK_STREAM) else { continue }
            res.append(.init(isTCP: true,
                             isListening: si.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN),
                             localPortBigEndian: UInt16(truncatingIfNeeded: si.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)))
        }
        return res
    }
}
