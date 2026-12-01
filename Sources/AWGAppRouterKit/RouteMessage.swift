import Foundation

/// Событие PF_ROUTE (docs/plan-event-model.md, шаг 1): то, что интересно
/// супервизору — адреса туннельного интерфейса появились/исчезли, сменились
/// флаги. Прочие типы (маршруты, RESOLVE…) парсер пропускает.
///
/// Attach/detach СОЗНАТЕЛЬНО нет (решение ревью LR-27): RTM_IFANNOUNCE (0x10)
/// в публичных заголовках отсутствует (в SDK это RTM_DELMADDR — multicast),
/// if_announce_msghdr приватен в xnu и его layout неподтвердим, а парсить
/// неподтверждённый wire-формат нельзя (генерировал бы фантомные события на
/// реальных DELMADDR). Смерть нашего tun будит нас честным RTM_DELADDR:
/// при уничтожении интерфейса его адрес уходит вместе с ним.
public enum RouteEvent: Equatable {
    case newAddress(index: Int, name: String?, addresses: [String])
    case delAddress(index: Int, name: String?, addresses: [String])
    case interfaceChanged(index: Int, flags: UInt32)

    /// адреса только у адресных событий (фильтр по expectedAddr в супервизоре)
    public var addresses: [String]? {
        switch self {
        case let .newAddress(_, _, a), let .delAddress(_, _, a): return a
        case .interfaceChanged: return nil
        }
    }
}

/// Парсер буфера PF_ROUTE-сокета: один read() может содержать несколько
/// сообщений переменной длины — рамка идёт по rtm_msglen с округлением до 4
/// (ROUNDUP из net/route.h). Чистая функция без syscall.
///
/// Смещения — НЕ «по памяти о заголовках», а сверенные offsetof-замером,
/// скомпилированным против SDK этой машины (урок первой ревьюшки LR-27:
/// первые векторы были скроены по парсеру, тесты самосогласованно зелёные,
/// а адрес читался из sin_zero):
///   sockaddr_in:  len@0 fam@1 port@2 addr@4..7 sin_zero@8..15 (16 байт)
///   sockaddr_in6: sin6_addr@8 (28 байт)
///   sockaddr_dl:  len@0 fam@1 index@2 type@4 nlen@5 alen@6 slen@7 data@8
///   ifa_msghdr:   msglen@0 ver@2 type@3 addrs@4 flags@8 index@12 (20 байт)
///   ifiamsg:      msglen@0 ver@2 type@3 pad len@4..7 flags@8 pad index@12
public enum RouteMessage {
    static let newAddr: UInt8 = 0xC
    static let delAddr: UInt8 = 0xD
    static let ifInfo: UInt8 = 0xE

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
            case ifInfo:
                if version == 5, msglen >= 16 {
                    events.append(.interfaceChanged(index: i(d, pos + 12, 2),
                                                    flags: UInt32(i(d, pos + 8, 4))))
                }
            default:
                break // в т.ч. 0x10: RTM_DELMADDR/неподтверждённый announce — см. шапку
            }
            pos += (msglen + 3) & ~3
        }
        return events
    }

    /// ifa_msghdr (20 байт) + sockaddr'ы по битам RTA_* в порядке возрастания
    /// бита. version != RTM_VERSION — чужая рамка, мимо. sa_len=0 — стоп-цикл.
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
            case 2: // AF_INET: sin_addr@4 (не @8 — там sin_zero)
                if saLen >= 16 {
                    ips.append("\(d[sb + 4]).\(d[sb + 5]).\(d[sb + 6]).\(d[sb + 7])")
                }
            case 30: // AF_INET6: sin6_addr@8
                if saLen >= 28 { ips.append(ipv6(d, sb + 8)) }
            case 18: // AF_LINK: nlen@5, имя в sdl_data@8 (LLADDR)
                if saLen >= 8 {
                    let nlen = i(d, sb + 5, 1)
                    if nlen > 0, nlen <= 16, walk + 8 + nlen <= len {
                        name = String(bytes: d[(sb + 8)..<(sb + 8 + nlen)], encoding: .utf8)
                    }
                }
            default:
                break
            }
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
    /// хранит демон); IFINFO имени не несёт — false, его дедуплицирует
    /// резервный таймер. Неточные срабатывания (тот же IP на en0) безвредны:
    /// событие только УСКОРЯЕТ тик, решение принимает tunUp() внутри него.
    func matchesTun(expectedAddr: String?) -> Bool {
        guard let want = expectedAddr?.split(separator: "/").first else { return false }
        switch self {
        case let .newAddress(_, _, a), let .delAddress(_, _, a):
            return a.contains(String(want))
        case .interfaceChanged:
            return false
        }
    }
}
