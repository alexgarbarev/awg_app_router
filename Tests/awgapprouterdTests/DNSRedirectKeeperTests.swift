import XCTest
@testable import awgapprouterd

/// F-2 (ревью PR #1): неудачное снятие перехвата DNS обязано повторяться.
/// Вызовы pfctl подменены швами `DNSRedirectKeeper` — тест не трогает систему.
final class DNSRedirectKeeperTests: XCTestCase {
    private let scutil = """
    DNS configuration

    resolver #1
      nameserver[0] : 192.168.1.1
      if_index : 13 (en8)
      flags    : Request A records
    """

    private let rule = "pass out quick on en8 route-to (utun4 10.8.1.13) "
        + "proto { udp, tcp } from any to 192.168.1.1 port 53 user _mdnsresponder"

    override func setUp() {
        super.setUp()
        // чистое состояние keeper'а: applied пуст, pf «ничего не знает»
        DNSRedirectKeeper.setRedirect = { _ in false }
        DNSRedirectKeeper.clearRedirect = { true }
        DNSRedirectKeeper.redirectActive = { _ in false }
        DNSRedirectKeeper.dropStale = { .none }
        DNSRedirectKeeper.adoptAndClear()
    }

    override func tearDown() {
        DNSRedirectKeeper.setRedirect = { PFFirewall.setDNSRedirect($0) }
        DNSRedirectKeeper.clearRedirect = { PFFirewall.clearDNSRedirect() }
        DNSRedirectKeeper.redirectActive = { PFFirewall.isDNSRedirectActive(tun: $0) }
        DNSRedirectKeeper.dropStale = { PFFirewall.dropStaleDNSRedirect() }
        super.tearDown()
    }

    /// Ядро F-2: отказ pf оставляет правила в активном ruleset, поэтому keeper
    /// не забывает их и повторяет снятие следующим вызовом.
    func testFailedClearIsRetriedUntilPfAccepts() {
        var loaded: String?
        var clearAttempts = 0
        DNSRedirectKeeper.setRedirect = { loaded = $0; return true }
        DNSRedirectKeeper.redirectActive = { _ in loaded != nil }
        DNSRedirectKeeper.clearRedirect = {
            clearAttempts += 1
            guard clearAttempts > 1 else { return false }   // первый откат pf отклонён
            loaded = nil
            return true
        }

        XCTAssertTrue(DNSRedirectKeeper.sync(active: true, force: true, tunName: "utun4",
                                             tunAddress: "10.8.1.13", scutil: { self.scutil }))
        XCTAssertEqual(loaded, rule)

        // первый откат не удался: правила остались в pf, состояние keeper'а не
        // забыто, сброс системного DNS-кэша не запрошен
        XCTAssertFalse(DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                              tunAddress: nil, scutil: { "" }))
        XCTAssertEqual(clearAttempts, 1)
        XCTAssertEqual(loaded, rule)
        XCTAssertTrue(DNSRedirectKeeper.removalPending)

        // следующий тик повторяет снятие
        XCTAssertTrue(DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                             tunAddress: nil, scutil: { "" }))
        XCTAssertEqual(clearAttempts, 2)
        XCTAssertNil(loaded)
        XCTAssertFalse(DNSRedirectKeeper.removalPending)

        // снято — повторов больше нет (и pfctl не спавнится)
        XCTAssertFalse(DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                              tunAddress: nil, scutil: { "" }))
        XCTAssertEqual(clearAttempts, 2)
    }

    /// applied после неудачного снятия остаётся: те же правила при живом tun
    /// перезагружать не нужно (в pf они есть), иначе тик мигал бы каждую минуту.
    func testFailedClearKeepsRulesForReEnabledProtection() {
        var loaded: String?
        var reloads = 0
        DNSRedirectKeeper.setRedirect = { loaded = $0; reloads += 1; return true }
        DNSRedirectKeeper.redirectActive = { _ in loaded != nil }
        DNSRedirectKeeper.clearRedirect = { false }   // pf отклоняет откат

        XCTAssertTrue(DNSRedirectKeeper.sync(active: true, force: true, tunName: "utun4",
                                             tunAddress: "10.8.1.13", scutil: { self.scutil }))
        XCTAssertFalse(DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                              tunAddress: nil, scutil: { "" }))
        // tun поднялся снова, правила те же и всё ещё в pf — перезагружать нечего
        XCTAssertFalse(DNSRedirectKeeper.sync(active: true, force: true, tunName: "utun4",
                                              tunAddress: "10.8.1.13", scutil: { self.scutil }))
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(loaded, rule)
    }

    /// Успешное снятие забывает правила сразу — повторного вызова pfctl нет.
    func testSuccessfulClearIsNotRepeated() {
        var loaded: String?
        var clearAttempts = 0
        DNSRedirectKeeper.setRedirect = { loaded = $0; return true }
        DNSRedirectKeeper.redirectActive = { _ in loaded != nil }
        DNSRedirectKeeper.clearRedirect = { clearAttempts += 1; loaded = nil; return true }

        XCTAssertTrue(DNSRedirectKeeper.sync(active: true, force: true, tunName: "utun4",
                                             tunAddress: "10.8.1.13", scutil: { self.scutil }))
        XCTAssertTrue(DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                             tunAddress: nil, scutil: { "" }))
        XCTAssertEqual(clearAttempts, 1)
        XCTAssertFalse(DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                              tunAddress: nil, scutil: { "" }))
        XCTAssertEqual(clearAttempts, 1)
    }

    /// R-3: неудачное снятие остатков на буте запоминается и повторяется тиком,
    /// пока pf не примет снятие.
    func testFailedStaleDropIsRetriedUntilPfAccepts() {
        var attempts = 0
        DNSRedirectKeeper.dropStale = {
            attempts += 1
            return attempts <= 2 ? .failed : .dropped   // бут и первый повтор — отказ
        }
        DNSRedirectKeeper.adoptAndClear()                  // бут: pf отказал
        XCTAssertEqual(attempts, 1)
        // boot обязан назначить повтор сразу, не дожидаясь тика (.off — 300 с)
        XCTAssertTrue(DNSRedirectKeeper.staleRemovalPending)
        XCTAssertFalse(DNSRedirectKeeper.retryStaleDrop())   // правила всё ещё в pf
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(DNSRedirectKeeper.retryStaleDrop())    // снято
        XCTAssertEqual(attempts, 3)
        XCTAssertFalse(DNSRedirectKeeper.staleRemovalPending)
        // снято — повторов больше нет (pfctl не спавнится)
        XCTAssertTrue(DNSRedirectKeeper.retryStaleDrop())
        XCTAssertEqual(attempts, 3)
    }

    /// R-3: «снимать нечего» повторов не запускает — и не путается с отказом.
    func testNoStaleRulesMeansNoRetry() {
        var attempts = 0
        DNSRedirectKeeper.dropStale = { attempts += 1; return .none }
        DNSRedirectKeeper.adoptAndClear()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(DNSRedirectKeeper.retryStaleDrop())
        XCTAssertEqual(attempts, 1)
    }

    /// R-3: пока применены собственные правила, повтор остатков в ruleset не
    /// лезет — иначе он снёс бы живой перехват.
    func testStaleRetryDoesNotTouchLiveRules() {
        var loaded: String?
        var staleAttempts = 0
        DNSRedirectKeeper.setRedirect = { loaded = $0; return true }
        DNSRedirectKeeper.redirectActive = { _ in loaded != nil }
        DNSRedirectKeeper.dropStale = { staleAttempts += 1; return .failed }
        DNSRedirectKeeper.adoptAndClear()   // бут: остатки снять не удалось
        XCTAssertEqual(staleAttempts, 1)

        XCTAssertTrue(DNSRedirectKeeper.sync(active: true, force: true, tunName: "utun4",
                                             tunAddress: "10.8.1.13", scutil: { self.scutil }))
        XCTAssertEqual(loaded, rule)
        XCTAssertTrue(DNSRedirectKeeper.retryStaleDrop())
        XCTAssertEqual(staleAttempts, 1)
        XCTAssertEqual(loaded, rule)
    }
}
