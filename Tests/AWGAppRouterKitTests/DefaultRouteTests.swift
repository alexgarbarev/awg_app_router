import XCTest
@testable import AWGAppRouterKit

/// P-14: разбор route -n get default — шлюз (конфиг ядра) и интерфейс
/// (фолбэк перехвата DNS, отпечаток основной сети).
final class DefaultRouteTests: XCTestCase {

    private let live = """
       route to: default
    destination: default
           mask: default
        gateway: 192.168.1.1
            fib: 0
      interface: en0
          flags: <UP,GATEWAY,DONE,STATIC,PRCLONING>
     recvpipe  sendpipe  ssthresh  rtt,msec    rttvar  hopcount      mtu     expire
           0         0         0         0         0         0      1500         0
    """

    func testLiveOutput() {
        let r = DefaultRoute.parse(live)
        XCTAssertEqual(r.gateway, "192.168.1.1")
        XCTAssertEqual(r.interface, "en0")
    }

    /// Маршрута нет (сеть в переходе) — утилита печатает ошибку в stderr,
    /// stdout пуст: оба поля nil, вызывающий обязан подождать следующего тика
    func testNoDefaultRoute() {
        let r = DefaultRoute.parse("")
        XCTAssertNil(r.gateway)
        XCTAssertNil(r.interface)
        let junk = DefaultRoute.parse("route: writing to routing socket: not in table\n")
        XCTAssertNil(junk.gateway)
        XCTAssertNil(junk.interface)
    }

    /// v6-шлюз содержит двоеточия — разрез только по первому
    func testV6GatewayKeepsColons() {
        let r = DefaultRoute.parse("    gateway: fe80::1%en0\n  interface: en1\n")
        XCTAssertEqual(r.gateway, "fe80::1%en0")
        XCTAssertEqual(r.interface, "en1")
    }

    /// Берётся первая строка ключа; пустое значение не считается ответом
    func testFirstNonEmptyWins() {
        let r = DefaultRoute.parse("gateway:\ngateway: 10.0.0.1\ninterface: \ninterface: en2\n")
        XCTAssertEqual(r.gateway, "10.0.0.1")
        XCTAssertEqual(r.interface, "en2")
    }

    /// Ключ "route to" не путается с "gateway"/"interface"
    func testUnrelatedKeysIgnored() {
        let r = DefaultRoute.parse("   route to: default\ndestination: default\n")
        XCTAssertNil(r.gateway)
        XCTAssertNil(r.interface)
    }
}
