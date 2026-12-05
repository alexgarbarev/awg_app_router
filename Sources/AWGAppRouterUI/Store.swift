import Foundation
import AWGAppRouterKit

/// Пользовательский выбор: серверы + приложения (какое — на какой сервер).
/// Лежит в ~/Library/Application Support/AWGAppRouter/state.json (без root).
final class Store {
    static let shared = Store()

    private(set) var apps: [AppRule] = []
    private(set) var servers: [ServerSpec] = []
    /// списки-сущности (модель v2): домены/CIDR → маршрут. Персист в том же
    /// state.json; демону уезжает списком в sync(listsJSON:)
    private(set) var lists: [AddressRule] = []
    /// «подключать нужные серверы при старте системы» — зеркало флага демона
    /// (актуальное берём из снимка статуса; это — кэш, когда демон недоступен)
    private(set) var autostartConnect = false

    private let fm = FileManager.default

    private init() {
        // Инцидент 30.11: FileManager.urls(for: .applicationSupportDirectory)
        // игнорирует setenv("HOME") — «песночный» тест тихо перезаписал боевой
        // state.json. Под XCTest путь обязан быть задан ЯВНО override'ом;
        // иначе падаем здесь, а не калечим пользовательские данные.
        precondition(Paths.appSupportOverride != nil || !Self.runningInsideTests,
                     "Store внутри XCTest без Paths.appSupportOverride — тест писал бы в боевой каталог")
        migrateLegacySupportDir()
        load()
    }

    private static var runningInsideTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// ренойм AppRouter → AWG App Router (28.11): переезд каталога
    /// «Application Support/AppRouter» в «AWGAppRouter» целиком (state.json,
    /// profiles/). Старый остаётся только если новый уже создан вручную —
    /// данные тогда не трогаем.
    private func migrateLegacySupportDir() {
        // родитель берём из Paths.appSupport (а не из fm.urls…): тот уважает
        // тестовый override — миграция тоже обязана жить в песочнице
        let dir = Paths.appSupport.deletingLastPathComponent()
        let old = dir.appendingPathComponent("AppRouter", isDirectory: true)
        let new = dir.appendingPathComponent("AWGAppRouter", isDirectory: true)
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return }
        try? fm.moveItem(atPath: old.path, toPath: new.path)
    }

    var hasServers: Bool { !servers.isEmpty }

    func serverName(_ id: String) -> String {
        guard let s = servers.first(where: { $0.id == id }) else { return "—" }
        return s.name
    }

    // MARK: серверы

    /// импорт .conf как нового сервера (валидация парсером сразу)
    @discardableResult
    func importServer(from url: URL) throws -> ServerSpec {
        let text = try String(contentsOf: url, encoding: .utf8)
        let name = url.deletingPathExtension().lastPathComponent
        _ = try ConfParser.parse(text: text, name: name)   // битый .conf — сюда не попадёт
        let spec = ServerSpec(id: ServerID.next(existing: servers.map(\.id)),
                              name: name, confText: text, enabled: false)
        // копия в своё хранилище — quarantine на Desktop потом не помеха
        let dir = Paths.appSupport.appendingPathComponent("profiles", isDirectory: true)
        ensurePrivateDir(dir)
        // U-6 (аудит 05.12): сначала копия, append только при успехе — иначе
        // при throw оставался фантом: UI «не удалось», а следующий save
        // уводил сервер демону без резервной копии конфига
        try text.write(to: dir.appendingPathComponent(spec.id + ".conf"), atomically: true, encoding: .utf8)
        servers.append(spec)
        save()
        return spec
    }

    func removeServer(id: String) {
        servers.removeAll { $0.id == id }
        for i in apps.indices where apps[i].serverID == id { apps[i].serverID = "" }
        for i in lists.indices where lists[i].serverID == id { lists[i].serverID = "" }
        // R2-4 (прогон №2): копия конфига с ПРИВАТНЫМ КЛЮЧОМ переживала
        // «Удалить сервер» вечно (профиль лежит в profiles/<id>.conf,
        // uninstall root-часть чистит, домашнюю — нет). Живёт копия ровно
        // столько, сколько сервер: удаляем вместе с записью. R3-11 (прогон
        // №3): id из state.json не доверяем на веру — путь обязан остаться
        // внутри profiles/ (установка в домен пользователя — не защита,
        // state.json уже может быть чужим)
        let profileDir = Paths.appSupport.appendingPathComponent("profiles")
        let profile = profileDir.appendingPathComponent(id + ".conf")
        if profile.standardizedFileURL.path.hasPrefix(profileDir.path + "/") {
            try? fm.removeItem(at: profile)
        }
        save()
    }

    func setServerEnabled(_ id: String, _ enabled: Bool) {
        guard let i = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[i].enabled = enabled
        save()
    }

    /// переименование: имя — только UI/метка, id (srv-N) и конфиг не трогаем
    func renameServer(id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let i = servers.firstIndex(where: { $0.id == id }),
              servers[i].name != trimmed else { return }
        servers[i].name = trimmed
        save()
    }

    // MARK: приложения

    func addApp(_ rule: AppRule) {
        guard !apps.contains(where: { $0.path == rule.path }) else { return }
        // LR-5 (симметрия со списками): раньше пустой serverID молча
        // штамповался первым сервером в списке — «Авто» было фикцией, а
        // приложение, добавленное при выключенном первом сервере, вязлось
        // к нему и замолчало. Теперь "" живёт честно: следуй за первым
        // включённым (selection(for:) в ядре)
        apps.append(rule)
        save()
    }

    func removeApp(at index: Int) {
        guard apps.indices.contains(index) else { return }
        apps.remove(at: index)
        save()
    }

    /// LR-43: редактирование строки приложения из диалога «что матчит ядро».
    /// path — id строки, диалог его не меняет (снимок берём по path).
    func replaceApp(at index: Int, _ rule: AppRule) {
        guard apps.indices.contains(index) else { return }
        apps[index] = rule
        save()
    }

    func setProcessTree(_ value: Bool, at index: Int) {
        guard apps.indices.contains(index) else { return }
        apps[index].processTree = value
        save()
    }

    func setAppServer(_ serverID: String, at index: Int) {
        guard apps.indices.contains(index) else { return }
        apps[index].serverID = serverID
        save()
    }

    /// LR-25: тумбл «включена» — выключенное правило не эмитит правил в конфиг
    func setAppEnabled(_ value: Bool, at index: Int) {
        guard apps.indices.contains(index) else { return }
        apps[index].enabled = value
        save()
    }

    /// LR-26: перетаскивание строк. Порядок таблицы = порядок правил в конфиге
    /// = приоритет (живой кейс 01.12), поэтому move — обычная мутация с save().
    /// `to` — итоговый индекс в новом массиве; за краем прижимаем.
    @discardableResult
    func moveApp(from: Int, to: Int) -> Bool {
        guard apps.indices.contains(from) else { return false }
        // G-6: дроп «на себя» (и в свою же щель) — no-op БЕЗ save/sync:
        // холостое отпускание строки не должно гонять XPC-синк демону
        let p = min(max(to, 0), apps.count - 1)
        guard p != from else { return false }
        let rule = apps.remove(at: from)
        apps.insert(rule, at: p)
        save()
        return true
    }

    // MARK: списки

    /// пустой список матчил бы весь трафик — не заводим (ядро таких правил не
    /// генерирует, а строка-обманка во UI только врёт)
    func addList(_ rule: AddressRule) {
        guard !rule.isEmpty else { return }
        lists.append(rule)
        save()
    }

    /// U-12 (аудит 05.12): имя — фактическая идентичность списка (правка
    /// ищет firstIndex по name) — дубли превращали редактирование одного
    /// списка в тихую замену другого. Новый путь — только уникальные имена
    @discardableResult
    func addListUnique(_ rule: AddressRule) -> Bool {
        guard !lists.contains(where: { $0.name == rule.name }) else { return false }
        addList(rule)
        return true
    }

    func replaceList(at index: Int, _ rule: AddressRule) {
        guard lists.indices.contains(index), !rule.isEmpty else { return }
        lists[index] = rule
        save()
    }

    /// LR-19: dropdown маршрута в таблице — меняем только serverID (правило
    /// «пустой список не сохраняем» здесь ни при чём: строка уже существует)
    func setListServer(_ id: String, at index: Int) {
        guard lists.indices.contains(index) else { return }
        lists[index].serverID = id
        save()
    }

    func removeList(at index: Int) {
        guard lists.indices.contains(index) else { return }
        lists.remove(at: index)
        save()
    }

    /// LR-25: тумбл «включен» у списка (см. setAppEnabled)
    func setListEnabled(_ value: Bool, at index: Int) {
        guard lists.indices.contains(index) else { return }
        lists[index].enabled = value
        save()
    }

    /// LR-26: перестановка списков (порядок = приоритет, как у приложений)
    @discardableResult
    func moveList(from: Int, to: Int) -> Bool {
        guard lists.indices.contains(from) else { return false }
        let p = min(max(to, 0), lists.count - 1)   // G-6: см. moveApp
        guard p != from else { return false }
        let rule = lists.remove(at: from)
        lists.insert(rule, at: p)
        save()
        return true
    }

    /// снять зеркало флага автоподключения (истина — на диске у демона)
    func setAutostartConnect(_ value: Bool) {
        autostartConnect = value
        save()
    }

    /// JSON списков ровно в том виде, в каком его принимает демон
    /// ([AddressRule]) — пустой список = «[]», не «null»
    var listsJSONText: String {
        String(data: (try? JSONEncoder().encode(lists)) ?? Data("[]".utf8),
               encoding: .utf8) ?? "[]"
    }

    /// перезагрузить state.json (тесты + будущий мульти-процессный GUI).
    /// Начинаем с чистых полей: исчезнувший/битый файл читается как «пусто»,
    /// а не «то, что было в памяти»
    func reload() {
        apps = []
        servers = []
        lists = []
        autostartConnect = false
        globalChoice = "direct"
        load()
    }

    /// «Остальной трафик»: "direct" | id сервера. Хозяин — демон (файл в /etc);
    /// GUI хранит зеркало только как подсказку на случай недоступного демона
    private(set) var globalChoice = "direct"

    func setGlobalChoice(_ value: String) {
        globalChoice = value
        save()
    }

    // MARK: persist

    private struct State: Codable {
        var apps: [AppRule]
        var servers: [ServerSpec]
        var lists: [AddressRule]?    // v2-модель; в старых файлах ключа нет
        var profileName: String?    // legacy v1
        var profileText: String?    // legacy v1
        var autoConnect: Bool?      // «подключать нужные серверы при старте»
        var globalChoice: String?   // зеркало выбора «остального трафика» (хозяин — демон)

        init(apps: [AppRule], servers: [ServerSpec], lists: [AddressRule],
             profileName: String?,
             profileText: String?, autoConnect: Bool?, globalChoice: String?) {
            self.apps = apps; self.servers = servers; self.lists = lists
            self.profileName = profileName; self.profileText = profileText
            self.autoConnect = autoConnect; self.globalChoice = globalChoice
        }

        enum CodingKeys: String, CodingKey {
            case apps, servers, lists, profileName, profileText, autoConnect, globalChoice
        }

        /// Толерантный decode: v1-файлы вообще не знают ключей servers/paid.
        /// lists ("строка", битый элемент) — пустой список, остальное живёт
        /// (тот же принцип, что у адресного AddressRule.init).
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // U-5 (аудит 05.12): прежний «массивный» (try? decode) ?? [] при
            // строгом init элементов (AppRule.name/path — try) означал: один
            // битый элемент обнуляет ВЕСЬ массив — инцидент R2-3 на
            // грануляции элемента. Поэлементно: мусор выпадает, живое остаётся
            apps = Self.tolerant(AppRule.self, c, .apps)
            servers = Self.tolerant(ServerSpec.self, c, .servers)
            lists = Self.tolerant(AddressRule.self, c, .lists)
            profileName = try? c.decode(String.self, forKey: .profileName)
            profileText = try? c.decode(String.self, forKey: .profileText)
            autoConnect = try? c.decode(Bool.self, forKey: .autoConnect)
            globalChoice = try? c.decode(String.self, forKey: .globalChoice)
        }

        // F-04 (ревью прогон №14): синтезированный init требует словарь —
        // скаляр/массив в середине массива не consumption'ился и обрывал
        // разбор (терялись ВСЕ последующие валидные элементы). Пустой
        // init(from:) не трогает контейнер — съедает любой JSON-узел
        private struct RawElement: Decodable {
            init(from decoder: Decoder) throws {}
        }
        private static func tolerant<T: Decodable>(_ type: T.Type,
                                                   _ c: KeyedDecodingContainer<CodingKeys>,
                                                   _ key: CodingKeys) -> [T] {
            guard var it = try? c.nestedUnkeyedContainer(forKey: key) else { return [] }
            var out: [T] = []
            while !it.isAtEnd {
                let idx = it.currentIndex
                if let v = try? it.decode(T.self) { out.append(v); continue }
                // В JSONDecoder неудачный decode позицию НЕ двигает (контракт
                // Swift — undefined, практика — не двигает): RawElement съедает
                // именно мусорный элемент. Если реализация всё-таки сдвинула —
                // на соседний валидный не наступааем. Если не сдвинула и
                // RawElement тоже не смог — выход, иначе бесконечный цикл.
                if it.currentIndex == idx {
                    let before = it.currentIndex
                    _ = try? it.decode(RawElement.self)
                    if it.currentIndex == before { break }
                }
            }
            return out
        }
    }

    /// internal — тест U-5 пишет state.json напрямую
    var stateURL: URL { Paths.appSupport.appendingPathComponent("state.json") }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        // R2-3/R3-9 (прогоны №2/№3): битый/оборванный ИЛИ «содержательно
        // пустой» («{}» без ключей — толерантный decode проглатывает) файл
        // давал ТИХОЕ «конфиг пустой», и первое же действие (из ~23 мутантов
        // save()) затирало state.json начисто — серверы с ключами терялись
        // молча. Эвакуируем содержимое и пишем громкую строку (gui.log
        // always — это канал «пришли в поддержку»)
        guard Store.isLiveState(stateURL) else {
            if Store.recoverCorruptState(at: stateURL) > 0 {
                GuiLog.always("state.json битый — эвакуирован в state.json.corrupt-*; "
                            + "сессию начинаем с пустого конфига (restore вручную из копии)")
            }
            return
        }
        guard let s = try? JSONDecoder().decode(State.self, from: data) else { return }
        apps = s.apps
        servers = s.servers
        lists = s.lists ?? []
        autostartConnect = s.autoConnect ?? false
        globalChoice = s.globalChoice ?? "direct"
        // миграция v1: один профиль -> srv-1. enabled=false (тюрьма): разрешение
        // даёт демон (его servers.json), UI подхватит зеркалом из статуса.
        if servers.isEmpty, let t = s.profileText, !t.isEmpty {
            let name = s.profileName ?? "server-1"
            if (try? ConfParser.parse(text: t, name: name)) != nil {
                servers = [ServerSpec(id: "srv-1", name: name, confText: t, enabled: false)]
                for i in apps.indices where apps[i].serverID.isEmpty {
                    apps[i].serverID = "srv-1"
                }
                save()
            }
            // битый conf — legacy-текст оставляем в файле, чтобы не потерять данные
        } else if !servers.isEmpty {
            save()
        }
    }

    /// живой боевой файл: декодируется И содержит следы нашей модели —
    /// ключи apps+servers (пишем ВСЕГДА с ними) или legacy v1 profileText
    /// (иначе эвакуация убила бы миграцию v1→v2 — RED-тест поймал). Файл без
    /// обоих — чужой/битый («{}»), тихий «конфиг пустой» опасен (R2-3/R3-9)
    static func isLiveState(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              (try? JSONDecoder().decode(State.self, from: data)) != nil,
              let keys = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (keys["apps"] != nil && keys["servers"] != nil)
                  || keys["profileText"] != nil else { return false }
        return true
    }

    /// R2-3/R3-9: перенос битого state.json в state.json.corrupt-<время>-<uid8>.
    /// Возвращает число эвакуированных (0/1). Критерий «битый» — isLiveState
    @discardableResult
    static func recoverCorruptState(at url: URL) -> Int {
        let fm = FileManager.default
        guard (try? Data(contentsOf: url)) != nil, !isLiveState(url) else { return 0 }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let tag = df.string(from: Date()) + "-" + UUID().uuidString.prefix(8)
        let dest = url.appendingPathExtension("corrupt-\(tag)")
        return (try? fm.moveItem(at: url, to: dest)) != nil ? 1 : 0
    }

    /// каталог стора — 0700: там state.json (эндпоинты/конфы серверов) и ctl.key.
    /// createDirectory(withIntermediateDirectories:) не chmod-ит уже существующий —
    /// поэтому права выставляем явно всегда (F-10 ревью 28.11)
    private func ensurePrivateDir(_ url: URL) {
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func save() {
        ensurePrivateDir(Paths.appSupport)
        // legacy v1-поля сохраняем, пока своих серверов нет (данные не теряем)
        var legacyName: String?
        var legacyText: String?
        if servers.isEmpty,
           let data = try? Data(contentsOf: stateURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            legacyName = obj["profileName"] as? String
            legacyText = obj["profileText"] as? String
        }
        let s = State(apps: apps, servers: servers, lists: lists,
                      profileName: legacyName, profileText: legacyText,
                      autoConnect: autostartConnect, globalChoice: globalChoice)
        do {
            // R2-3 (прогон №2): атомарно — раньше полукраш записи оставлял
            // оборванный JSON, а толерантный decode давал «пустой конфиг» и
            // первое действие затирало файл начисто (серверы с ключами)
            let data = try JSONEncoder().encode(s)
            try data.write(to: stateURL, options: .atomic)
        } catch {
            // U-7 (аудит 05.12): раньше обе ошибки глотались try? — источник
            // правды GUI молча расходился с диском («применилось» до reboot)
            GuiLog.always("state.json НЕ записан: \((error as NSError).localizedDescription)"
                          + " — изменения только в памяти, при выходе пропадут")
        }
    }
}
