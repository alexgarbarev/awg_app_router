import XCTest
import AWGAppRouterKit

/// LR-34 живой свидетель 02.12: демон рапортует «xpc ⇒ push … клиентам=1»,
/// а GUI-side Observer не видел НИ ОДНОГО stateChanged (gui.log пуст по push
/// целиком, включая «не разобрался»; команды GUI→демон на том же соединении
/// живы). Механизм-кандидат: NSXPCProxy respects protocols of
/// remoteObjectInterface; на соединениях ДЕМОНА remoteObjectInterface никогда
/// не выставляется (GUI свою сторону выставляет — отсюда асимметрия
/// «команды ходят, пуш молчит»). Демон делает
/// `conn.remoteObjectProxyWithErrorHandler { _ in } as? AWGAppRouterObserver`
/// — если каст даёт nil, `observer?.stateChanged(...)` молча НЕ выполняется:
/// ни доставки, ни errorHandler — ровно наблюдаемая «тихая тишина».
///
/// Живой XPC-пэр в тест-бандле недоступен (mach-имя без launchd-делегирования
/// крешит листенер), поэтому тестируется локальный механизм прокси — он от
/// транспорта не зависит.
final class XPCPushDeliveryTests: XCTestCase {

    private func dangling() -> NSXPCConnection {
        // мёртвое mach-имя: прокси создаются локально, транспорт не нужен
        NSXPCConnection(machServiceName: "com.awgapprouter.absent.\(UUID().uuidString)",
                        options: .privileged)
    }

    /// механизм: БЕЗ remoteObjectInterface каст прокси в протокол наблюдателя
    /// fails ⇒ пуш демона физически не отправляется (молча). Если Apple
    /// когда-то изменит поведение и каст заработает — тест красный, вывод
    /// пересматривается честно.
    func testProxyWithoutInterfaceCannotBecomeObserver() {
        let c = dangling()
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in }
        XCTAssertNil(proxy as? AWGAppRouterObserver,
            "поведение NSXPC изменилось: каст без интерфейса проходит — RCA надо пересмотреть")
    }

    /// с правильной конфигурацией (remoteObjectInterface выставлен — как GUI
    /// делает для демона) каст обязан проходить: это инвариант фикса демона
    func testProxyWithObserverInterfaceCasts() {
        let c = dangling()
        c.remoteObjectInterface = NSXPCInterface(with: AWGAppRouterObserver.self)
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in }
        XCTAssertNotNil(proxy as? AWGAppRouterObserver,
            "демон после фикса обязан получать observer — иначе пуш мёртв навсегда")
    }

    /// порядок имеет значение: интерфейс, выставленный ПОСЛЕ создания прокси,
    /// на уже полученный прокси не действует — демон обязан выставить
    /// remoteObjectInterface до первого broadcast
    func testInterfaceMustBeSetBeforeProxyCreation() {
        let c = dangling()
        let early = c.remoteObjectProxyWithErrorHandler { _ in }
        c.remoteObjectInterface = NSXPCInterface(with: AWGAppRouterObserver.self)
        XCTAssertNil(early as? AWGAppRouterObserver,
            "прокси, полученный до интерфейса, не «оживает» задним числом")
        let late = c.remoteObjectProxyWithErrorHandler { _ in }
        XCTAssertNotNil(late as? AWGAppRouterObserver)
    }

    /// оракул production-проводки (LR-35): демон на accept соединения зовёт
    /// PushChannel.enableObserver — после него прокси обязан быть observer'ом.
    /// До фикcа функция была пустой — тест красный (проверено 02.12)
    func testEnableObserverMakesProxyDeliverable() {
        let c = dangling()
        PushChannel.enableObserver(c)
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in }
        XCTAssertNotNil(proxy as? AWGAppRouterObserver,
            "enableObserver не прокладывает пуш-канал — демон продолжит молчать")
    }
}
