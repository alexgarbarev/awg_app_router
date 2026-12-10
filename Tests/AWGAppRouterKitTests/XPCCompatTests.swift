import XCTest
import ObjectiveC.runtime
import AWGAppRouterKit

/// v17 сменил ObjC-селектор sync (3→4 аргумента). NSXPC дискритирует вызовы
/// по exported-интерфейсу:v16 GUI со старым селектором у нового демона и
/// v17 GUI у старого демона = «метод не найден» (в живом демоне — исключение
/// unrecognized selector и рестарт launchd). Гарантия: в протоколе живут
/// ОБА селектора, старый — шим с сохранением списков (ревью lists L-1).
final class XPCCompatTests: XCTestCase {

    private func hasRequiredMethod(_ selName: String) -> Bool {
        let d = protocol_getMethodDescription(AWGAppRouterDaemon.self,
                                              Selector(selName), true, true)
        return d.name != nil
    }

    /// новый селектор v17 (фактический ObjC-селектор Swift-объявления
    /// func sync(_:appsJSON:listsJSON:...) — сверено компилятором, не на глаз)
    func testNewFourArgSyncSelector() {
        XCTAssertTrue(hasRequiredMethod("sync:appsJSON:listsJSON:mode:reply:"),
                      "селектор v17 sync поменялся сам — фиксируем фактическое имя")
    }

    /// старый v16 селектор обязан остаться объявленным (шим в демоне)
    func testLegacyThreeArgSyncSelectorKept() {
        XCTAssertTrue(hasRequiredMethod("sync:appsJSON:mode:reply:"),
                      "v16 GUI без этого селектора роняет новый демон (L-1)")
    }

    /// прочие v16-селекторы не должны молча исчезнуть при правках протокола
    func testStableSelectorsUntouched() {
        for sel in ["handshake:reply:", "status:", "version:",
                    "setServer:enabled:reply:", "setAutoConnect:reply:",
                    "setGlobalTunnel:reply:", "powerOff:"] {
            XCTAssertTrue(hasRequiredMethod(sel), "протокол потерял \(sel)")
        }
    }

    /// v20 (P-13): селектор сброса fake-IP кэша. Демон экспортирует интерфейс
    /// целиком — потеря селектора означала бы «unrecognized selector» у GUI
    /// (урок L-1), поэтому фиксируем фактическое имя.
    func testV20ResetFakeIPCacheSelector() {
        XCTAssertTrue(hasRequiredMethod("resetFakeIPCache:"),
                      "протокол потерял селектор сброса fake-IP кэша")
    }
}
