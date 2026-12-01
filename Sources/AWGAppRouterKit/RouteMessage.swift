import Foundation

/// Событие PF_ROUTE (docs/plan-event-model.md, шаг 1): то, что интересно
/// супервизору — адреса туннельного интерфейса появились/исчезли, интерфейс
/// прикреплён/откреплён, сменились флаги. Прочие типы (маршруты, RESOLVE…)
/// парсер пропускает.
public enum RouteEvent: Equatable {
    case newAddress(index: Int, name: String?, addresses: [String])
    case delAddress(index: Int, name: String?, addresses: [String])
    case interfaceAttached(index: Int, name: String)
    case interfaceDetached(index: Int, name: String)
    case interfaceChanged(index: Int, flags: UInt32)

    /// адреса только у адресных событий (фильтр по expectedAddr в супервизоре)
    public var addresses: [String]? {
        switch self {
        case let .newAddress(_, _, a), let .delAddress(_, _, a): return a
        default: return nil
        }
    }
}

/// Парсер буфера PF_ROUTE-сокета: один read() может содержать несколько
/// сообщений переменной длины — рамка идёт по rtm_msglen с округлением до 4
/// (ROUNDUP из net/route.h). Чистая функция без syscall: имя интерфейса
/// берётся из sockaddr_dl внутри сообщения (RTA_IFP), а не из if_indextoname.
/// Константы — Darwin/xnu (SDK net/route.h, net/if.h; RTM_IFANNOUNCE в SDK
/// отсутствует — xnu bsd/net/if.h: 0x10, layout: what@8, name@12..28,
/// фикс. длина 64, version=0).
public enum RouteMessage {
    static let newAddr: UInt8 = 0xC
    static let delAddr: UInt8 = 0xD
    static let ifInfo: UInt8 = 0xE
    static let ifAnnounce: UInt8 = 0x10

    public static func parse(_ buffer: Data) -> [RouteEvent] {
        let d = [UInt8](buffer)   // буферы КБ-ные; целочисленные индексы надёжнее Data-срезов
        var events: [RouteEvent] = []
        var pos = 0
        while pos + 8 <= d.count {
            let msglen = i(d, pos, 2)
            guard msglen >= 8, msglen <= d.count - pos else { break }
            let version = d[pos + 2]
            switch d[pos + 3] {
            case newAddr, delAddr:
                if let e = addressMessage(d, base: pos, len: msglen,
                                          version: version, type: d[pos + 3]) {
                    events.append(e)
                }
            case ifAnnounce:
                // xnu выставляет version=0 у announce — не требуем RTM_VERSION
                if msglen >= 64 {
                    let idx = i(d, pos + 4, 2)
                    let what = i(d, pos + 8, 4)
                    if let name = cstr(d, pos + 12, 16) {
                        if what == 0 { events.append(.interfaceAttached(index: idx, name: name)) }
                        if what == 2 { events.append(.interfaceDetached(index: idx, name: name)) }
                    }
                }
            case ifInfo:
                if version == 5, msglen >= 16 {
                    events.append(.interfaceChanged(index: i(d, pos + 12, 2),
                                                    flags: UInt32(i(d, pos + 8, 4))))
                }
            default:
                break
            }
            pos += (msglen + 3) & ~3
        }
        return events
    }

    /// ifa_msghdr (20 байт, net/if.h: msglen@0 ver@2 type@3 addrs@4 flags@8
    /// index@12 metric@16) + sockaddr'ы по битам RTA_*: имя из RTA_IFP
    /// (sockaddr_dl: nlen@6, данные@12), адреса из всех inet-sockaddr в
    /// порядке обхода битов. version != RTM_VERSION — чужая рамка, мимо.
    private static func addressMessage(_ d: [UInt8], base: Int, len: Int,
                                       version: UInt8, type: UInt8) -> RouteEvent? {
        guard version == 5, len >= 20 else { return nil }
        let index = i(d, base + 12, 2)
        let addrs = i(d, base + 4, 4)
        var walk = 20
        var name: String?
        var ips: [String] = []
        for bit in 0..<12 where addrs & (1 << bit) != 0 {
            // заявлено, но физически не влезло в msglen — обрыв, событие
            // отдаём тем, что разобрали (тест BRD-за-границы)
            guard walk + 2 <= len else { break }
            let saLen = i(d, base + walk, 1)
            guard saLen >= 2, walk + saLen <= len else { break }
            let sb = base + walk
            switch i(d, sb + 1, 1) {
            case 2: // AF_INET: адрес с 8
                if saLen >= 16 {
                    ips.append("\(d[sb + 8]).\(d[sb + 9]).\(d[sb + 10]).\(d[sb + 11])")
                }
            case 30: // AF_INET6: адрес с 8
                if saLen >= 28 { ips.append(ipv6(d, sb + 8)) }
            case 18: // AF_LINK: nlen@6, имя@12
                let nlen = i(d, sb + 6, 1)
                if nlen > 0, walk + 12 + nlen <= len {
                    name = String(bytes: d[(sb + 12)..<(sb + 12 + nlen)], encoding: .utf8)
                }
            default:
                break
            }
            if saLen == 0 { break } // sa_len=0 — прямой путь в бесконечный цикл
            walk += (Int(saLen) + 3) & ~3
        }
        return type == newAddr
            ? .newAddress(index: index, name: name, addresses: ips)
            : .delAddress(index: index, name: name, addresses: ips)
    }

    private static func i(_ d: [UInt8], _ at: Int, _ width: Int) -> Int {
        var v = 0
        for k in 0..<width { v |= Int(d[at + k]) << (8 * k) }
        return v
    }

    private static func cstr(_ d: [UInt8], _ at: Int, _ max: Int) -> String? {
        guard at + max <= d.count else { return nil }
        let end = d[at..<(at + max)].firstIndex(of: 0) ?? at + max
        guard end > at else { return nil }
        return String(bytes: d[at..<end], encoding: .utf8)
    }

    private static func ipv6(_ d: [UInt8], _ at: Int) -> String {
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: d[at..<(at + 16)]) }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return "::"
        }
        return String(cString: buf)
    }
}

public extension RouteEvent {
    /// «Про НАШ туннель?» — строгий фильтр пробуждения супервизора (риск-реестр
    /// docs/plan-event-model.md: без фильтра проснёмся на каждый DHCP).
    /// Адресные события — точное совпадение с expectedAddr (без /маски, как
    /// хранит демон); attach/detach — только utun (других туннельных у нас
    /// нет); IFINFO имени не несёт — false, его дедуплицирует резервный
    /// таймер. Неточные срабатывания (тот же IP на en0) безвредны: событие
    /// только УСКОРЯЕТ тик, решение принимает tunUp() внутри него.
    func matchesTun(expectedAddr: String?) -> Bool {
        guard let want = expectedAddr?.split(separator: "/").first else { return false }
        switch self {
        case let .newAddress(_, _, a), let .delAddress(_, _, a):
            return a.contains(String(want))
        case let .interfaceAttached(_, n), let .interfaceDetached(_, n):
            return n.hasPrefix("utun")
        case .interfaceChanged:
            return false
        }
    }
}
