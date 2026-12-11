import Foundation
import Network

/// Генератор config.json для ядра amnezia-box — v13 «горячие тумблы»:
///  • system DNS не трогаем; резолвим через роутер (default_domain_resolver);
///  • awg — ENDPOINT (не outbound), urltest — OUTBOUND;
///  • ВСЕ валидные серверы всегда в конфиге (вкл/выкл НЕ меняет состав
///    эндпоинтов) — включение 2-го сервера не дёргает первый;
///  • выбор сервера приложением — selector-группа «app-<i>» на каждое
///    приложение: переключение = PUT /proxies/app-<i> через clash API,
///    без рестарта ядра и без переподключения туннелей;
///  • «выключенный» сервер = его приложения на block; сам эндпоинт тёплый
///    (urltest пробует раз в минуту — копейки трафика, зато мгновенный up);
///  • DNS v2 «route = DNS»: dns.rules/final ссылатся только на роли (role-*),
///    тело роли = резолвер выбранного пути (сервер → его DNS через его туннель,
///    direct → роутер, мёртвый пин → block); переключение роли — PUT /dns/swap
///    (наш патч ядра), рестарт не нужен; independent_cache, чтобы кэш одного
///    резолвера не врал другому;
///  • P-14: назначение соединения — по SNI/Host (sniff + sniff_override_destination
///    в tun-инбаунде), а не по записи fakeip-стора: запись может смениться
///    раньше, чем истечёт отданный клиенту TTL; адреса fake-IP роутера
///    (198.18.0.0/15) и локальные имена (LAN) идут напрямую;
///  • DNS-перехват (P-12): пока жив tun, демон снимает привязку глобального
///    резолвера к интерфейсу, и запросы mDNSResponder (getaddrinfo-путь) входят
///    в ядро; dns.rules отдают ему СВОЙ fakeip на A и пустой ответ на
///    AAAA/HTTPS, а route-правила `resolve` резолвят домен из fakeip-стора
///    ролью приложения — «закреплённое приложение не ходит в роутер за DNS»;
///  • ни одного валидного сервера — prison: tun на 198.51.100.1;
///  • рестарт ядра нужен только при смене СОСТАВА (добавить/убрать сервер
///    или приложение, смена IP/конфа) — structuralHash это и ловит;
///  • clash_api TCP-петля: демон читает now у urltest (alive) и у selector
///    (куда реально ходит приложение), пишет выбор через PUT.
public struct ConfigBuilder {
    // TODO: сделать списки настраиваемыми (UI), сейчас — дефолты
    /// ключевые слова для DNS-страховки AI-сервисов (резолв через туннель)
    public static let aiDNSKeywords =
        ["anthropic", "claude", "claudemcpcontent", "anthropic-observable"]
    /// домены-страховка: если процесс не сматчился — трафик туда всё равно в туннель
    public static let aiDomains =
        ["claude.ai", "anthropic.com", "claudeusercontent.com"]
    /// адрес tun в prison-режиме. RFC 5737 (TEST-NET-2): вне LAN, вне нашего
    /// fakeip-пула (198.42.0.0/15) и вне fake-IP роутера (198.18.0.0/15) —
    /// прежний 198.18.0.1/32 попадал в диапазон роутера.
    public static let prisonTUN = "198.51.100.1/32"
    /// clash-контроллер. Эта сборка sing-box принимает ТОЛЬКО host:port
    /// ("unix:///path" → unknown port, "/path" → missing port). TCP-петля + секрет.
    public static let clashAPI = "127.0.0.1:39080"
    /// Наследие v1.0.5 и раньше (и дефолт для тестов). Боевой секрет —
    /// рандомный, из Paths.apiSecret (MAJ-2): публичный захардкоженный
    /// секрет = любой локальный процесс крутит селекторы.
    public static let legacyClashSecret = "awgapprouter-ctl"
    /// selector для доменного запасного пути AI-сервисов (страховка утечки)
    public static let aiSelector = "sel-ai"
    /// selector «всего остального трафика»: direct (как раньше) или выбранный
    /// сервер; block при тюрьме/сдохнувшем выборе (решение хостки 30.11 —
    /// как Amnezia VPN: выбрал туннель → либо туннель, либо тишина)
    public static let globalSelector = "sel-global"
    /// LAN/вспомогательные сети: всегда напрямую, в любой режиме («роутер
    /// священен»: DHCP, соседи, принтеры; 100.64/10 — CGNAT, 169.254 — link-local)
    public static let lanCIDRs = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
                                  "100.64.0.0/10", "169.254.0.0/16", "fe80::/10"]
    /// P-14: fake-IP роутера — второй fake-мир, с нашим пулом не пересекается.
    /// Адрес из него знает только роутер: в туннеле он не маршрутизируется
    /// (чёрная дыра), в LAN — работает. Поэтому всегда напрямую, как остальной
    /// LAN (живая проба 10.12 на временном диапазоне роутера 198.20.0.0/16:
    /// 198.20.0.6:80 → 301 за 0.3 с, 198.20.255.254 → отказ роутера).
    /// F-1 (11.12): пул роутера — 198.18.0.0/15, обе половины, а правило
    /// покрывало только 198.18.0.0/16. Пока наш пул был 198.19.0.0/16, адреса
    /// второй половины ядро убивало как «missing fakeip record» ДО правил
    /// (vendor/amnezia-box/route/route.go:315–320); с переносом пула они
    /// доходят до правил, и правило обязано покрывать весь пул роутера.
    /// Пресеты роутера 198.20.0.0/15 и 198.22.0.0/15 не покрыты намеренно:
    /// это публичное пространство, и прямое правило уводило бы туда настоящие
    /// хосты в обход туннеля.
    public static let routerFakeIPCIDR = "198.18.0.0/15"
    /// P-14: локальные имена — напрямую. С sniff_override_destination
    /// назначение сниффируемого соединения становится ДОМЕНОМ, и ip_cidr-правило
    /// LAN на него уже не матчится: без этого правила закреплённое приложение
    /// (или режим «всё в туннель») уносило бы интерфейс роутера по имени
    /// (router.lan, keenetic.net → 192.168.1.1) в туннель. Имена, которых не
    /// знает DNS роутера (чистый mDNS), ядро разрешить не может — для них
    /// остаётся работать только вход по IP.
    /// С 11.12 сюда же домашние зоны `.home`, `.loc` и `.localhost`
    /// (RFC 6761): имена из зоны роутера должны ходить в LAN, а не в туннель.
    public static let lanDomainSuffixes = ["local", "lan", "home.arpa",
                                           "localdomain", "internal",
                                           "home", "loc", "localhost"]
    /// IPv4-литерал попадает в CIDR (свой разбор — без Foundation-Netz, чтобы
    /// мусор и IPv6 давали false, а не исключение). Нужен детектору лживого
    /// роутера (диапазон сверяется с routerFakeIPCIDR — общим источником).
    public static func isRouterFakeIP(_ ip: String) -> Bool {
        cidr4Contains(routerFakeIPCIDR, ip)
    }

    static func cidr4Contains(_ cidr: String, _ ip: String) -> Bool {
        let c = cidr.split(separator: "/")
        guard c.count == 2, let bits = Int(c[1]), bits >= 0, bits <= 32,
              let addr = ipv4ToUInt32(String(c[0])),
              let target = ipv4ToUInt32(ip) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : ~(UInt32.max >> UInt32(bits))
        return addr & mask == target & mask
    }

    static func ipv4ToUInt32(_ s: Substring) -> UInt32? { ipv4ToUInt32(String(s)) }

    static func ipv4ToUInt32(_ s: String) -> UInt32? {
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 4, p.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
        else { return nil }
        var out: UInt32 = 0
        for part in p {
            guard let n = UInt32(part), n <= 255 else { return nil }
            out = (out << 8) | n
        }
        return out
    }
    /// публичный fallback, если у сервера нет внутреннего DNS (резолвится через
    /// urltest ЭТОГО сервера — «route = DNS»)
    static let publicFallbackDNS = "1.1.1.1"
    /// DNS-роли v2 (шаг 1.2.0-②): final и dns.rules ссылатся только на них;
    /// тело роли = резолвер по desired, свапается hot через PUT /dns/swap
    /// (патч awg-dns-swap), состав/теги — только от структуры конфига.
    public static let dnsRoleFinal = "role-final"
    public static let dnsRoleAI = "role-ai"
    public static func dnsRoleApp(appIndex: Int) -> String { "role-app-\(appIndex)" }
    /// DNS-роля списка (шаг ④): presence от membership (структура), тело hot
    public static func dnsRoleList(listIndex: Int) -> String { "role-list-\(listIndex)" }
    /// P-12 DNS-перехват: пул fakeip ЯДРА — карту адрес→домен читает тот, кто
    /// обрабатывает соединение (ядро), свой пул в демоне потребовал бы патча.
    /// Диапазон не пересекается ни с адресом нашего tun (профиль или
    /// 198.51.100.1), ни с fakeip роутера (198.18.0.0/15).
    /// F-1 (11.12): перенесён с 198.19.0.0/16 — это вторая половина пула
    /// роутера 198.18.0.0/15, и ядро убивало его адреса до правил. Любой адрес
    /// пула, которого нет в нашем сторе, ядро убивает («missing fakeip record»),
    /// поэтому публичный диапазон глушит и настоящие хосты в нём: 198.42.0.0/15
    /// на 11.12.2026 не анонсирован в BGP (RIPEstat: 0 из 325 RIS-пиров).
    /// Это снимок, а не гарантия: если блок анонсируют, хосты внутри станут
    /// недоступны при включённой защите.
    public static let fakeipTag = "fakeip"
    public static let fakeipV4Range = "198.42.0.0/15"
    /// процесс, который резолвит getaddrinfo-приложения (общий системный
    /// резолвер macOS)
    public static let systemResolverProcess = "mDNSResponder"
    /// типы, на которые системному резолверу отвечаем пусто: наш tun без
    /// IPv6-адреса и v6-маршрута в него нет (отдать v6-адрес = увести трафик
    /// мимо туннеля), а роутер на AAAA/HTTPS отвечает своим fakeip-адресом
    public static let systemResolverEmptyTypes = ["AAAA", "HTTPS"]
    public static let emptyAnswerRcode = "NOERROR"

    /// сервер в конфиге: id + профиль + желаемое состояние (для default)
    public struct Endpoint {
        public let id: String          // "srv-1"
        public let profile: AWGProfile
        public let enabled: Bool       // desired (для selectable default; состав не меняет)
        /// резолвнутый адрес эндпоинта: ядро требует IP (см. EndpointResolver)
        public let peerIP: String?
        public init(id: String, profile: AWGProfile, enabled: Bool = true,
                    peerIP: String? = nil) {
            self.id = id; self.profile = profile; self.enabled = enabled
            self.peerIP = peerIP
        }
        /// адрес для peers/pf: IP, иначе (крайний случай) хост как есть
        var peerAddress: String { peerIP ?? profile.endpointHost }
        var shortID: String {
            id.hasPrefix("srv-") ? String(id.dropFirst(4)) : id
        }
        var awgTag: String { "awg-" + shortID }
        var urltestTag: String { id }
        var dnsTag: String { "dns-" + shortID }
    }

    public let servers: [Endpoint]        // все валидные; порядок = приоритет
    public let apps: [AppRule]
    /// списки-сущности (шаг ④): домены/CIDR на свой маршрут; порядок = индекс
    public let lists: [AddressRule]
    public let gateway: String            // "192.168.1.1"
    /// секрет clash_api для конфига (MAJ-2): боевой путь — рандомный из
    /// Paths.apiSecret; default — только для тестов/диагностики
    public let apiSecret: String
    /// «остальной трафик»: "direct" или id сервера ("srv-1"); default — прямое
    /// поведение (обратная совместимость со старым GUI/демоном)
    public let globalChoice: String
    /// LR-40: уровень лога ядра. По умолчанию false → «warning»: sing-box на
    /// debug/info печатает каждое соединение со sniffed-доменом и пути
    /// процессов в неограниченный /var/log/awgapprouter-box.log (G-4 ревью
    /// 02.12 + запрос пользователя «не жечь диск»). true ставит демон, когда
    /// существует /etc/awgapprouter/diagnostics — подробный оратель LR-29
    /// (handshake/udp-bind) остаётся включаемым
    public let boxLogDebug: Bool
    /// Галочка «перехват системного DNS» (решение хостки 11.12 по итогам ревью
    /// PR #1): весь P-12 — fakeip-сервер ядра, последние dns.rules перехвата
    /// (A → fakeip, AAAA/HTTPS → predefined) и пустой ответ, route-правила
    /// `resolve`, персист стора (experimental.cache_file) — эмитится только
    /// при true. Выключенный флаг = семантика v1.5.2: честный роутер не
    /// получает наших fake-адресов, IPv6-резолв не режется, системный DNS не
    /// зависит от жизни ядра. P-14 (правило fake-IP роутера → direct,
    /// LAN-суффиксы, sniff_override_destination, prison-адрес) от флага НЕ
    /// зависит: оно безопасно при любом роутере.
    public let dnsIntercept: Bool

    public init(servers: [Endpoint], apps: [AppRule], lists: [AddressRule] = [],
                gateway: String,
                apiSecret: String = ConfigBuilder.legacyClashSecret,
                globalChoice: String = "direct",
                boxLogDebug: Bool = false,
                dnsIntercept: Bool = false) {
        self.servers = servers
        self.apps = apps
        self.lists = lists
        self.gateway = gateway
        self.apiSecret = apiSecret
        self.boxLogDebug = boxLogDebug
        self.globalChoice = globalChoice
        self.dnsIntercept = dnsIntercept
    }

    /// фактический выбор sel-global: выбранный сервер (если включён),
    /// иначе direct (явный выбор) или block (туннель выбран, но сервер
    /// выключен/удалён — «молчит WAN», решение хостки 30.11)
    public func globalSelection() -> String {
        if globalChoice == "direct" { return "direct" }
        return enabledTags.contains(globalChoice) ? globalChoice : "block"
    }

    /// Реальный резолвер сервера (тело для dns-<shortID>): внутренний DNS из
    /// конфига или публичный fallback — в обоих случаях detour = urltest этого
    /// сервера. Presence — только от состава серверов (structural), тело hot.
    /// profile.dns, не являющийся IP-литералом (hostname из кривого конфига),
    /// трактуем как «своего DNS нет»: hostname без address_resolver ядро
    /// роняет на старте, а молчаливый fallback 1.1.1.1 через туннель — честнее.
    private func serverDNSBody(_ ep: Endpoint) -> [String: Any] {
        ["type": "udp",
         "server": Self.resolvableDNS(ep.profile.dns) ?? Self.publicFallbackDNS,
         "detour": ep.urltestTag]
    }

    /// IP-литерал (v4/v6) — единственное, что синг-box примет как server без
    /// address_resolver; прочее (hostname, мусор из конфига) — nil.
    static func resolvableDNS(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if let v4 = IPv4Address(t) { return v4.debugDescription }
        if let v6 = IPv6Address(t) { return v6.debugDescription } // vX сам разбирает литералы;
        return nil                                               // скобки [::1]:53 parсер не выдаёт
    }

    /// Тело DNS-роли по выбору (globalSelection/selection(for:) того же сущности):
    /// direct → резолвер роутера, сервер → его резолвер
    /// через его туннель, block/неизвестный → мёртвое тело (detour block —
    /// «либо туннель, либо тишина», DNS не течёт к провайдеру). Конфиг при
    /// рестарте перепекается под текущий desired — правда после краша сохраняется.
    private func roleBody(tag: String, selection: String) -> [String: Any] {
        switch selection {
        case "direct":
            return ["type": "udp", "tag": tag, "server": gateway]
        case "block":
            return ["type": "udp", "tag": tag, "server": "127.0.0.1",
                    "server_port": 53, "detour": "block"]
        default:
            if let ep = servers.first(where: { $0.urltestTag == selection }) {
                var body = serverDNSBody(ep)
                body["tag"] = tag
                return body
            }
            return ["type": "udp", "tag": tag, "server": "127.0.0.1",
                    "server_port": 53, "detour": "block"]
        }
    }

    /// tun адрес стабилен: первый валидный сервер независимо от вкл/выкл —
    /// иначе тумбла меняли бы адрес tun и дёргали рестарт
    public var tunAddress: String {
        servers.first?.profile.address ?? Self.prisonTUN
    }

    /// теги urltest включённых (по desired) серверов — пул для selector'ов
    public var enabledTags: [String] {
        servers.filter(\.enabled).map(\.urltestTag)
    }

    /// selector-тег i-го приложения (порядок = apps!)
    public static func selectorTag(appIndex: Int) -> String { "app-\(appIndex)" }
    /// Куда реально «привязаны» сущности для автоподключения на boot демона:
    /// «авто» ("") и "direct" привязкой не считаются — иначе bound
    /// наполняется пустой строкой, фолбэк «включить первый сервер» глушится,
    /// и после рестарта машины туннель не поднимается вовсе (ревью L-3)
    public static func autoConnectBoundServerIDs(apps: [AppRule],
                                                 lists: [AddressRule]) -> Set<String> {
        Set((apps.map(\.serverID) + lists.map(\.serverID))
            .filter { !$0.isEmpty && $0 != "direct" })
    }

    /// selector-тег i-го списка (порядок = lists; пустые списки индекс тоже
    /// занимает — правило не эмитится, но нумерация стабильна)
    public static func listSelectorTag(listIndex: Int) -> String { "list-\(listIndex)" }

    /// желаемый выбор для приложения: direct легитимен (LR-5, симметрия со
    /// списками — явная побега живёт и в тюрьме), выключенный/неизвестный
    /// сервер → block
    public func selection(for app: AppRule) -> String {
        if app.serverID == "direct" { return "direct" }
        let pool = enabledTags
        if app.serverID.isEmpty { return pool.first ?? "block" }
        return pool.contains(app.serverID) ? app.serverID : "block"
    }

    /// выбор для списка: direct легитимен (белые списки), далее как приложения.
    /// Важно (ревью ④ F-2): «авто» ('') в тюрьме = block, НЕ direct — контракт
    /// «либо туннель, либо тишина»; легальная побега белого списка — явный
    /// serverID "direct" (он живёт и в тюрьме: роль = router-dns, default = direct)
    public func selectionForList(_ list: AddressRule) -> String {
        if list.serverID == "direct" { return "direct" }
        let pool = enabledTags
        if list.serverID.isEmpty { return pool.first ?? "block" }
        return pool.contains(list.serverID) ? list.serverID : "block"
    }

    /// базовый пул «туннель или тишина»: все urltest + block (AI-страховка;
    /// сущности с 1.1.13 добирают direct — см. entityPool)
    private var selectablePool: [String] {
        servers.map(\.urltestTag) + ["block"]
    }

    /// пул сущностей (приложения и списки): серверы + block + direct.
    /// Приложение «Напрямую» — тот же легальный побег, что белый список:
    /// явный выбор пользователя живёт и в тюрьме (ревью ④ F-2 про direct
    /// распространяется на обе сущности, LR-5)
    private var entityPool: [String] {
        selectablePool + ["direct"]
    }

    public func buildJSON() throws -> String {
        var endpoints: [[String: Any]] = []
        var outbounds: [[String: Any]] = [
            ["type": "direct", "tag": "direct"],
            ["type": "block", "tag": "block"],
        ]
        for ep in servers {
            let p = ep.profile
            var e: [String: Any] = [
                "type": "awg",
                "tag": ep.awgTag,
                "useIntegratedTun": false,
                "private_key": p.privateKey,
                "address": [p.address],
            ]
            // legacy dns эндпоинта — netip.Addr внутри ядра: hostname из кривого
            // конфита сюда попадать нельзя (ядро падает на декоде), пустое — как
            // в профиле без DNS (urltest пробует без него)
            if let dnsIP = Self.resolvableDNS(p.dns) { e["dns"] = [dnsIP] }
            if let mtu = p.mtu { e["mtu"] = mtu }
            for (k, v) in p.junkInts { e[k] = v }
            for (k, v) in p.junkStrings { e[k] = v }
            if p.randomTrailers { e["random_trailers"] = true }
            if p.disableCookies { e["disable_cookies"] = true }
            var peer: [String: Any] = [
                "address": ep.peerAddress,   // IP! хост → FATAL у этого форка
                "port": p.endpointPort,
                "public_key": p.publicKey,
                "allowed_ips": ["0.0.0.0/0", "::/0"],
                "persistent_keepalive_interval": p.keepalive,
            ]
            if let psk = p.presharedKey { peer["preshared_key"] = psk }
            e["peers"] = [peer]
            endpoints.append(e)
            outbounds.append(["type": "urltest", "tag": ep.urltestTag,
                              "outbounds": [ep.awgTag],
                              "url": "https://api.ipify.org",
                              "interval": "1m", "tolerance": 30])
        }
        // selector на каждое приложение: default = желаемый выбор прямо сейчас
        // (переживает рестарт ядра), дальнейшие смены — PUT через clash API
        for (i, app) in apps.enumerated() {
            outbounds.append(["type": "selector",
                              "tag": Self.selectorTag(appIndex: i),
                              "default": selection(for: app),
                              "outbounds": entityPool])
        }
        // списки-сущности (шаг ④): тот же механизм и тот же пул (LR-5)
        for (i, list) in lists.enumerated() where !list.isEmpty {
            outbounds.append(["type": "selector",
                              "tag": Self.listSelectorTag(listIndex: i),
                              "default": selectionForList(list),
                              "outbounds": entityPool])
        }
        // доменный запасной путь AI-сервисов — тоже selector (тумблы без рестарта)
        let aiDefault = enabledTags.first ?? "block"
        outbounds.append(["type": "selector", "tag": Self.aiSelector,
                          "default": aiDefault, "outbounds": selectablePool])
        // «остальной трафик»: direct — как раньше; сервер — весь WAN в туннель;
        // default штампуется из фактического выбора (переживает рестарт ядра)
        outbounds.append(["type": "selector", "tag": Self.globalSelector,
                          "default": globalSelection(),
                          "outbounds": selectablePool + ["direct"]])

        // DNS v2: реальные резолверы (presence только от состава) + роли
        // (final/ai/app-i), чьи тела штампуемся из desired. Ядро резолвит тег
        // роли на каждый запрос (matchDNS), переключение = PUT /dns/swap по
        // телу + ClearCache (патч awg-dns-swap, контракт verify-dns-swap.sh).
        // independent_cache: общий кэш ключуется только вопросом и отдал бы
        // ответ чужого резолвера — нарушил бы «route = DNS».
        var dnsServers: [[String: Any]] = [
            ["type": "udp", "tag": "router-dns", "server": gateway],
        ]
        if dnsIntercept {
            // P-12: пул fakeip ядра — A-запросы системного резолвера получают
            // адрес из нашего пула, ядро знает карту адрес→домен (персист —
            // experimental.cache_file) и заменяет назначение на домен
            dnsServers.append(["type": "fakeip", "tag": Self.fakeipTag,
                               "inet4_range": Self.fakeipV4Range])
        }
        for ep in servers {
            var body = serverDNSBody(ep)
            body["tag"] = ep.dnsTag
            dnsServers.append(body)
        }
        dnsServers.append(roleBody(tag: Self.dnsRoleFinal, selection: globalSelection()))
        // AI-страховка: есть сервер с внутренним DNS — резолвим им (стабильно по
        // составу, тумблы не влияют); нет — повторяем role-final (едет за выбором)
        if let legacy = servers.first(where: { Self.resolvableDNS($0.profile.dns) != nil }) {
            dnsServers.append(roleBody(tag: Self.dnsRoleAI, selection: legacy.urltestTag))
        } else {
            dnsServers.append(roleBody(tag: Self.dnsRoleAI, selection: globalSelection()))
        }
        for (i, app) in apps.enumerated() {
            dnsServers.append(roleBody(tag: Self.dnsRoleApp(appIndex: i),
                                       selection: selection(for: app)))
        }
        // роли списков (шаг ④): direct-роль = роутерский резолвер (roleBody
        // сам даёт gateway), серверная — резолвер сервера через его туннель.
        // CIDR-only спискам роли НЕ эмитим: dns-правила у них нет, висящий
        // тег только шумел бы в hot-DNS плане (roleSwapPlan) — свапать нечего
        for (i, list) in lists.enumerated()
        where !list.isEmpty && !list.normalizedDomains.isEmpty {
            dnsServers.append(roleBody(tag: Self.dnsRoleList(listIndex: i),
                                       selection: selectionForList(list)))
        }
        // «route = DNS» (шаг ③): у каждого приложения своё dns-правило на свою
        // роль (те же процессные условия, что у route-правила) — приложение за
        // vpn1 резолвит через vpn1 даже при глобальном direct. Правила статичны
        // по составу приложений (структурные); выбор сервера — только тело роли
        // (hot со свапом в ⑥). Затем списки (шаг ④): доменная часть списка на
        // Затем списки (шаг ④): доменная часть списка на
        // его роль. Нюанс (ревью ④ F-7): getaddrinfo-приложение с пином,
        // идущее в домен белого списка, резолвится ролью списка (процессное
        // dns-правило не матчит пакеты mDNSResponder) — route при этом в
        // туннель приложения; утечки нет (домен белым списком и так наружу),
        // возможен GeoDNS-перекос ответа. AI-ключевые слова — страховка после
        // сущностей и списков.
        var dnsRules: [[String: Any]] = apps.enumerated().filter(\.element.enabled)
            .flatMap { i, app in app.dnsRules(server: Self.dnsRoleApp(appIndex: i)) }
        for (i, list) in lists.enumerated() where !list.isEmpty && list.enabled {
            if let r = list.dnsRule(server: Self.dnsRoleList(listIndex: i)) {
                dnsRules.append(r)
            }
        }
        dnsRules.append(["action": "route", "server": Self.dnsRoleAI,
                         "domain_keyword": Self.aiDNSKeywords])
        // P-12 DNS-перехват системного резолвера — ПОСЛЕДНИМИ (только под
        // галочкой перехвата, см. dnsIntercept): всё, что не сматчили правила
        // приложений, списков и AI-страховка, отвечаем сами:
        // A → наш fakeip (дальше route-правила `resolve` резолвят домен ролью
        // приложения), AAAA/HTTPS → пустой ответ (v6 в наш tun не входит).
        if dnsIntercept {
            dnsRules.append(["action": "route", "server": Self.fakeipTag,
                             "process_name": [Self.systemResolverProcess],
                             "query_type": ["A"]])
            dnsRules.append(["action": "predefined", "rcode": Self.emptyAnswerRcode,
                             "process_name": [Self.systemResolverProcess],
                             "query_type": Self.systemResolverEmptyTypes])
        }

        var routeRules: [[String: Any]] = [
            ["action": "sniff"],
            ["action": "hijack-dns", "protocol": "dns"],
            // LAN/роутер — напрямую в ЛЮБОМ режиме, до всего остального
            ["action": "route", "outbound": "direct", "ip_cidr": Self.lanCIDRs],
            // P-14: fake-IP роутера — тоже напрямую и ДО правил приложений:
            // адрес разрешается только роутером, туннель его не знает. С
            // sniff_override_destination сюда доходит лишь то, что не
            // сниффится (QUIC без SNI, сырые UDP/TCP); HTTP/TLS с доменом
            // уходят по назначению из SNI/Host.
            ["action": "route", "outbound": "direct",
             "ip_cidr": [Self.routerFakeIPCIDR]],
            // P-14: локальные имена — тоже напрямую (см. lanDomainSuffixes)
            ["action": "route", "outbound": "direct",
             "domain_suffix": Self.lanDomainSuffixes],
        ]
        for (i, app) in apps.enumerated() where app.enabled {
            // P-12: resolve ДО route — route терминален, а resolve обязан успеть
            // резолвить домен (назначение из fakeip-стора ядро заменяет на домен)
            // ролью приложения, а не общим default_domain_resolver. Только под
            // галочкой перехвата: без fakeip-стора резолвить нечего.
            if dnsIntercept {
                routeRules.append(contentsOf: app.resolveRules(server: Self.dnsRoleApp(appIndex: i)))
            }
            routeRules.append(contentsOf: app.routeRules(outbound: Self.selectorTag(appIndex: i)))
        }
        // списки после приложений (важнее), до AI-страховки (план v2, шаг ④)
        for (i, list) in lists.enumerated() where !list.isEmpty && list.enabled {
            routeRules.append(contentsOf: list.routeRules(outbound: Self.listSelectorTag(listIndex: i)))
        }
        // доменный запасной путь для AI-сервисов (если процесс не сматчился)
        routeRules.append(["action": "route", "outbound": Self.aiSelector,
                           "domain_suffix": Self.aiDomains])
        // catch-all: весь остаток — в sel-global (direct или выбранный сервер);
        // route.final остаётся safety-net'ом и недостижим
        routeRules.append(["action": "route", "outbound": Self.globalSelector])

        let root: [String: Any] = [
            // LR-40: тихий режим warning (только ошибки ядра); debug — по
            // флагу диагностики (детальные handshake/oracle-строки LR-29)
            "log": ["level": boxLogDebug ? "debug" : "warning", "timestamp": true],
            "dns": [
                "servers": dnsServers,
                "rules": dnsRules,
                "final": Self.dnsRoleFinal,
                "independent_cache": true,
            ],
            "inbounds": [[
                "type": "tun", "tag": "tun0",
                "address": [tunAddress],
                "auto_route": true, "strict_route": false, "stack": "gvisor",
                // P-14: назначение соединения — по SNI/Host, а не по записи
                // fakeip-стора. Ядро отдаёт клиенту TTL 600 с, а запись в
                // сторе может смениться раньше (10.12: 198.19.0.44 выдан
                // registry.npmjs.org в 18:23:01, в 18:26:47 переназначен
                // 39-courier.push.apple.com — node 15 раз уходил не туда).
                // В ЭТОЙ сборке sniff_override_destination действует только
                // в паре с legacy-полем sniff (живая проба: без него
                // назначение остаётся fake-адресом); дубликат с правилом
                // action: sniff ядро пропускает («duplicate sniff skipped»),
                // а resolve-правила продолжают резолвить домен ролью.
                "sniff": true, "sniff_override_destination": true,
            ]],
            "endpoints": endpoints,
            "outbounds": outbounds,
            "route": [
                "rules": routeRules,
                "final": "direct",
                "auto_detect_interface": true,
                "default_domain_resolver": "router-dns",
            ],
            "experimental": {
                var exp: [String: Any] = ["clash_api": ["external_controller": Self.clashAPI,
                                                        "secret": apiSecret]]
                if dnsIntercept {
                    // P-12: персист fakeip-стора. Без него рестарт ядра стирает карту
                    // адрес→домен: соединение на уже выданный fake-адрес умирает
                    // («missing fakeip record»), а новый стор раздал бы те же адреса
                    // чужим доменам (живой прогон: 302 → после рестарта с кэшем 302,
                    // без кэша ошибка соединения)
                    exp["cache_file"] = ["enabled": true, "path": Paths.fakeipCache,
                                         "store_fakeip": true]
                }
                return exp
            }(),
        ]
        let data = try JSONSerialization.data(withJSONObject: root,
                                              options: [.prettyPrinted, .sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    /// структурный срез конфига: всё, кроме hot-поверхности — «default»
    /// селекторов (значение решает desired/PUT) и тел DNS-ролей (role-* —
    /// свап PUT /dns/swap без рестарта). Состав outbounds селектора — часть
    /// структуры (LR-5): PUT принимается только на тег из загруженного пула,
    /// пул, изменившийся между сборками (апгрейд: direct в app-<i>), обязан
    /// ловиться и вести в рестарт, иначе hot-путь молча проигнорирует direct.
    /// Совпал — значит состав (эндпоинты/приложения/IP/реальные резолверы) не
    /// менялся: применять можно через clash PUT + свапы, без рестарта ядра.
    public static func structuralHash(of json: String) -> String? {
        guard let data = json.data(using: .utf8),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var ubs = obj["outbounds"] as? [[String: Any]] else { return nil }
        for i in ubs.indices where (ubs[i]["type"] as? String) == "selector" {
            ubs[i].removeValue(forKey: "default")
        }
        obj["outbounds"] = ubs
        if var dns = obj["dns"] as? [String: Any],
           let servers = dns["servers"] as? [[String: Any]] {
            dns["servers"] = servers.filter {
                !(($0["tag"] as? String) ?? "").hasPrefix("role-")
            }
            obj["dns"] = dns
        }
        obj.removeValue(forKey: "log")
        guard let d = try? JSONSerialization.data(withJSONObject: obj,
                                                  options: [.sortedKeys]) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Аварийные pf-правила: LAN/DHCP/mDNS/UDP-эндпоинты живы, остальной WAN — блок.
    /// quick обязателен (в pf без quick последнее совпадение выигрывает),
    /// вставка — ПЕРЕД anchor "com.apple/*" (см. watchdog).
    public func pfEmergencyRules() -> String {
        var rules = """
        # аварийный блок: sing-box мёртв, tun исчез — запечатать WAN
        pass in quick on lo0 all
        pass out quick on lo0 all
        pass out quick inet to 192.168.0.0/16
        pass out quick inet to 10.0.0.0/8
        pass out quick inet to 172.16.0.0/12
        pass out quick inet6 to fe80::/10
        pass out quick proto udp from any port = 68 to any port = 67
        """
        for ep in servers {
            rules += "\npass out quick proto udp to \(ep.peerAddress) port = \(ep.profile.endpointPort)"
        }
        rules += "\nblock drop out quick inet\nblock drop out quick inet6"
        return rules
    }
}
