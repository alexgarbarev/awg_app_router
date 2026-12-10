import Foundation

/// Одна строка UI: приложение (или CLI-бинарь), чей трафик идёт в туннель.
public struct AppRule: Codable, Equatable, Identifiable {
    public var id: String { path }
    public var name: String            // "MyApp"
    public var path: String           // /Applications/MyApp.app/Contents/MacOS/MyApp
    public var bundlePath: String?    // /Applications/MyApp.app — regex по всему бандлу (хелперы в Frameworks/)
    /// Хелперы (Chromium/Electron: main, GPU, Renderer, network service) живут в
    /// Contents/Frameworks/ — их ловит ТОЛЬКО regex по корню бандла, не по бинарю.
    /// LR-45: с этого поля настройка «Хелперы» убрана из UI — бандл матчится
    /// целиком всегда. Поле живёт в wire-формате (старые state.json читаются,
    /// round-trip не теряет данные), но поведение задаёт matchesChildren.
    public var includeChildren: Bool  // deprecated: сохраняется, не влияет
    public var isCLI: Bool            // матчится по process_name (basename), без пути
    public var serverID: String       // "srv-1"; "" = первый включённый сервер
    /// LR-25: строка «на тумблере» — выключенное правило не эмитит route/dns
    /// правил в конфиг (трафик идёт ordinary путём). Селектор и DNS-роль
    /// остаются (нумерация app-<i> стабильна). Старые state.json без ключа =
    /// включена: поведение до LR-25 побайтово.
    public var enabled: Bool
    /// Шаг 1.2.0-⑨ «включая дерево процессов»: ВТОРОЕ правило движка с
    /// process_chain_regex (патч awg-process-chain) — трафик и DNS процессов,
    /// ПОРОЖДЁННЫХ этим приложением (Claude→bash→curl), едут тем же маршрутом.
    /// CLI-строки не цепляются намеренно; старые state.json = false (поведение
    /// до шага ⑨ байт-в-байт), GUI по умолчанию включает.
    public var processTree: Bool
    /// LR-43 «редактируем, что матчит»: wildcard-маска (`*` — любая
    /// последовательность, включая `/`; `?` — любой символ) вместо авто-
    /// условий. Матчит ПОЛНЫЙ ПУТЬ бинаря после разрешения симлинков — взгляд
    /// ядра (proc_pidpath): симлинк в PATH (claude → versions/<версия>)
    /// авто-условиями не ловится вообще, маска на каталог-родитель ловит и
    /// текущую, и будущие версии — окна протечки при апдейте нет.
    /// nil/пустая = авто (process_name / бандл / точный путь — прежнее
    /// побайтово, голдены конфига не сдвигаются).
    public var pattern: String?

    public init(name: String, path: String, bundlePath: String? = nil,
                includeChildren: Bool = true, isCLI: Bool = false, serverID: String = "",
                processTree: Bool = false, enabled: Bool = true, pattern: String? = nil) {
        self.name = name
        self.path = path
        self.bundlePath = bundlePath
        self.includeChildren = includeChildren
        self.isCLI = isCLI
        self.serverID = serverID
        self.processTree = processTree
        self.enabled = enabled
        self.pattern = Self.normalizedPattern(pattern)
    }

    /// Пустая/пробельная маска = авто (диалог мог принять пустое поле).
    public static func normalizedPattern(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty
        else { return nil }
        return t
    }

    /// LR-45: единственный источник правды про «матчить детей бандла».
    /// Бандл есть (явный или самолечён из пути) → всегда true; CLI и голый
    /// бинарь — false. Сохранённый includeChildren не влияет.
    public var matchesChildren: Bool {
        !isCLI && (bundlePath ?? Self.bundleFromPath(path)) != nil
    }

    /// Честный префилл диалога LR-43: маска, эквивалентная авто-условию
    /// данного типа записи (ядро матчит тем же взглядом — полный путь).
    public var autoMask: String {
        if isCLI { return "*/" + name }
        if matchesChildren, let bundle = bundlePath ?? Self.bundleFromPath(path) {
            return bundle + "/*"
        }
        return path
    }

    /// LR-48 (G-8 ревью 1.3.0): совпадение АВТО-условия по истинной семантике
    /// ядра, без round-trip через строку маски. Путь с литеральными `*`/`?`
    /// (легальны в APFS) в autoMask развернулся бы wildcard'ом шире, чем
    /// экранированный regex ядра, — здесь литералы и есть литералы:
    /// CLI → basename совпадает; бандл → префикс «бандл/»; голый → точный путь.
    public func autoMatches(resolvedPath p: String) -> Bool {
        if isCLI { return (p as NSString).lastPathComponent == name }
        if matchesChildren, let b = bundlePath ?? Self.bundleFromPath(path) {
            return p.hasPrefix(b + "/")
        }
        return p == path
    }

    /// LR-44: здоровье строки для индикатора таблицы. Ручная маска — всегда
    /// «custom» (это настройка, не поломка: процесс может жить где угодно,
    /// сверять её с path записи смысла нет). Авто — ловит/промах по ИСТИННОЙ
    /// семантике условия (autoMatches); путь не существует — resolvingSymlinks
    /// вернул строку, совпадение есть, ложной паники нет.
    public func matchHealth(resolvedPath: String) -> AppMatchHealth {
        if let m = pattern { return .custom(mask: m) }
        return autoMatches(resolvedPath: resolvedPath)
            ? .autoOk : .autoSlips(resolved: resolvedPath)
    }

    /// Скомпилированный ручной паттерн (см. processConditions).
    private var manualRegex: String? {
        pattern.map { AWGProfileTools.wildcardToRegex($0) }
    }

    /// K-5 (аудит 05.12): пустая строка в bundlePath — не бандл: как non-nil
    /// она давала matchesChildren=true и process_path_regex «^/.*» (матчит
    /// ЛЮБОЙ путь) — правило угоняло весь трафик системы. Пустое = nil.
    static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    // старые state.json без serverID/processTree/enabled/pattern — decodeIfPresent
    private enum CodingKeys: String, CodingKey {
        case name, path, bundlePath, includeChildren, isCLI, serverID, processTree, enabled, pattern
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        bundlePath = Self.nonEmpty(try c.decodeIfPresent(String.self, forKey: .bundlePath))
        includeChildren = try c.decodeIfPresent(Bool.self, forKey: .includeChildren) ?? true
        isCLI = try c.decodeIfPresent(Bool.self, forKey: .isCLI) ?? false
        serverID = try c.decodeIfPresent(String.self, forKey: .serverID) ?? ""
        processTree = try c.decodeIfPresent(Bool.self, forKey: .processTree) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        pattern = Self.normalizedPattern(try c.decodeIfPresent(String.self, forKey: .pattern))
    }

    /// Ядро процессных условий сущности (общее для route- и DNS-правил — дрейф
    /// расхождения поймает PerEntityDNSTests.testDNSRuleMirrorsRouteRuleConditions).
    /// Хелперы (Chromium/Electron: main, GPU, Renderer, network service) живут в
    /// Contents/Frameworks/ — их ловит ТОЛЬКО regex по корню бандла, не по бинарю.
    private func processConditions() -> [String: Any] {
        if let re = manualRegex {
            return ["process_path_regex": re]
        }
        if isCLI {
            return ["process_name": name]
        }
        if matchesChildren, let bundle = bundlePath ?? Self.bundleFromPath(path) {
            return ["process_path_regex": "^" + AWGProfileTools.regexEscaped(bundle) + "/.*"]
        }
        return ["process_path": path]
    }

    /// Условие дерева (шаг ⑨): тот же паттерн, что базовое условие, но по
    /// цепочке self+предков: бандл → «^<бандл>/.*», бинарь → «^<путь>$»,
    /// CLI (LR-6, ветка D) → «(^|/)<имя>$» — цепочка ядра это proc_pidpath
    /// (пути), а базовое CLI-правило матчит имя, поэтому chain для CLI
    /// per-element по basename: any/предок-элемент /usr/bin/curl совпал,
    /// /usr/bin/mycurl — нет. Патча ядра не требует (regex по элементу уже есть).
    private func chainConditions() -> [String: Any]? {
        guard processTree else { return nil }
        if let re = manualRegex {
            return ["process_chain_regex": [re]]
        }
        if isCLI {
            return ["process_chain_regex": ["(^|/)" + AWGProfileTools.regexEscaped(name) + "$"]]
        }
        if matchesChildren, let bundle = bundlePath ?? Self.bundleFromPath(path) {
            return ["process_chain_regex": ["^" + AWGProfileTools.regexEscaped(bundle) + "/.*"]]
        }
        return ["process_chain_regex": ["^" + AWGProfileTools.regexEscaped(path) + "$"]]
    }

    /// sing-box route rules этого приложения на указанный outbound: база, а
    /// при processTree — следом правило дерева (тот же outbound; Порядок
    /// «сразу за базой» сохраняет соседство сущностей в списке правил).
    public func routeRules(outbound: String) -> [[String: Any]] {
        var base = processConditions()
        base["action"] = "route"
        base["outbound"] = outbound
        guard let chain = chainConditions() else { return [base] }
        var c = chain
        c["action"] = "route"
        c["outbound"] = outbound
        return [base, c]
    }

    /// DNS-правила той же сущности (шаг 1.2.0-③ «route = DNS»): те же
    /// процессные условия, что у routeRules, но server = DNS-роль приложения;
    /// при processTree — зеркало дерева (DNS порождённого curl резолвится
    /// маршрутом приложения).
    /// ОГРАНИЧЕНИЕ (ревью ③, F-2/F-3): матчинг — по ВЛАДЕЛЬЦУ UDP-сокета
    /// запроса. Работает для приложений со своим резолвером (Chromium/Electron,
    /// Go, dig). Приложения на getaddrinfo резолвит общий mDNSResponder — этим
    /// правилом его запросы не матчатся; с P-12 (DNS-перехват) они получают
    /// fakeip ядра, а домен резолвит resolveRules(server:) — см. ниже.
    /// Трафик при этом пинится всегда (route-пакеты принадлежат самому процессу).
    public func dnsRules(server: String) -> [[String: Any]] {
        var base = processConditions()
        base["action"] = "route"
        base["server"] = server
        guard let chain = chainConditions() else { return [base] }
        var c = chain
        c["action"] = "route"
        c["server"] = server
        return [base, c]
    }

    /// Правила `resolve` (P-12, DNS-перехват): те же процессные условия, что у
    /// routeRules, но действие — резолв домена через DNS-роль приложения.
    /// Нужны для пути «fakeip → домен»: назначение из fakeip-стора ядро
    /// заменяет на домен (route.go: «found fakeip domain»), и resolve по
    /// процессу резолвит его РОЛЬЮ ПРИЛОЖЕНИЯ (его DNS через его туннель), а не
    /// общим default_domain_resolver. Действие нетерминальное — следом
    /// срабатывает обычное route-правило, поэтому resolve обязан стоять ДО него.
    public func resolveRules(server: String) -> [[String: Any]] {
        var base = processConditions()
        base["action"] = "resolve"
        base["server"] = server
        guard let chain = chainConditions() else { return [base] }
        var c = chain
        c["action"] = "resolve"
        c["server"] = server
        return [base, c]
    }

    /// Самолечение для записей, сохранённых старыми сборками (bundlePath nil).
    static func bundleFromPath(_ path: String) -> String? {
        guard let r = path.range(of: "/Contents/") else { return nil }
        return String(path[..<r.lowerBound])
    }
}

public enum AWGProfileTools {
    /// Экранирование метасимволов regex (sing-box: Go RE2; слэш не экранируем).
    public static func regexEscaped(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            if "^$.[]|()?*+{}\\".unicodeScalars.contains(ch) { out.append("\\") }
            out.unicodeScalars.append(ch)
        }
        return out
    }

    /// LR-43: wildcard-маска → анкоренный regex (полное совпадение строки).
    /// Метасимволы экранируются, `*` → `.*`, `?` → `.`, якоря `^…$`
    /// дописываются — на выходе ВСЕГДА компилируемый regex (только литералы,
    /// `.` и `*`), поэтому диалог не может породить «битый regex → box не
    /// стартует» (спайк: это FATAL с exit=1). Отличие от shell-glob: `*`
    /// матчит и `/` — «всё дерево под каталогом», что и нужно для версионных
    /// бинарей (`…/claude/*` ловит `versions/<любая версия>`).
    public static func wildcardToRegex(_ mask: String) -> String {
        var out = "^"
        for ch in mask.unicodeScalars {
            switch ch {
            case "*": out += ".*"
            case "?": out += "."
            default: out += regexEscaped(String(ch))
            }
        }
        return out + "$"
    }

    /// Совпадение маски с полным путём — та же семантика, что у ядра
    /// (анкоренный regex по разрешённому пути). Один источник правды для UI
    /// и PidMatcher, чтобы подсказка диалога не расходилась с конфигом.
    public static func matches(_ mask: String, path: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: wildcardToRegex(mask))
        else { return false }
        return re.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
}

/// LR-44: здоровье строки в таблице. Разрешённый путь (взгляд ядра,
/// proc_pidpath) передаёт вызывающий — Kit без файловых систем, чисто.
public enum AppMatchHealth: Equatable {
    case autoOk
    /// авто-условие промахивается: бинар за симлинком, basename которого
    /// не имя записи (LR-43) — трафик уходит «в остальной» незамеченным
    case autoSlips(resolved: String)
    /// работает ручная маска (диалог LR-43) — это настройка, не авария
    case custom(mask: String)
}
