import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// R2-3/R2-4 (пре-релизный прогон №2, 02.12): state.json писался не-атомарно,
/// а толерантный decode оборванного файла давал «конфиг пустой» — и первое
/// же действие (из ~23 мутантов) затирало файл начисто: серверы с ключами,
/// приложения, списки терялись молча. Плюс удаление сервера оставляло
/// осиротевший profiles/<id>.conf с приватным ключом навсегда.
final class StoreCorruptionTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private let goodConf = """
    [Interface]
    PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
    Address = 10.66.0.2/32
    DNS = 172.29.172.254
    MTU = 1420

    [Peer]
    PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
    PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
    Endpoint = 192.0.2.10:31101
    PersistentKeepalive = 25
    """

    /// оборванный state.json обязан быть ЭВАКУИРОВАН (не перезаписан молча):
    /// содержимое сохраняется в state.json.corrupt-*, путь освобождается
    func testCorruptStateIsQuarantinedNotErased() throws {
        try FileManager.default.createDirectory(at: Paths.appSupport,
                                                withIntermediateDirectories: true)
        let url = Paths.appSupport.appendingPathComponent("state.json")
        let garbage = "{\"apps\": [{\"name\": \"об\"}"   // обрыв на середине
        try garbage.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let n = Store.recoverCorruptState(at: url)
        XCTAssertEqual(n, 1, "битый файл обязан быть посчитан и спрятан")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "путь освобождён: иначе первый save() затрёт улики")
        let copies = try FileManager.default.contentsOfDirectory(atPath: Paths.appSupport.path)
            .filter { $0.hasPrefix("state.json.corrupt-") }
        XCTAssertEqual(copies.count, 1)
        defer { try? FileManager.default.removeItem(
            at: Paths.appSupport.appendingPathComponent(copies[0])) }
        XCTAssertEqual(try String(
            contentsOf: Paths.appSupport.appendingPathComponent(copies[0]),
            encoding: .utf8), garbage, "содержимое сохранено для восстановления руками")
    }

    /// валидный и отсутствующий файлы не эвакуируем; пустой (0 байт — типичный
    /// след не-атомарной записи при крахе) — битый
    func testValidAndMissingNotQuarantined() throws {
        try FileManager.default.createDirectory(at: Paths.appSupport,
                                                withIntermediateDirectories: true)
        let url = Paths.appSupport.appendingPathComponent("state.json")
        // синглтон Store мог написать state.json в песочницу в предыдущем
        // тесте — «нет файла» здесь надо обеспечить явно
        try? FileManager.default.removeItem(at: url)
        XCTAssertEqual(Store.recoverCorruptState(at: url), 0, "нет файла — нечего эвакуировать")
        // R3-9: боевой файл ВСЕГДА содержит ключи apps+servers — fixture тоже
        // (файл без ключей теперь и есть «содержательно битый»)
        let valid = "{\"apps\":[],\"servers\":[]}"
        try valid.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(Store.recoverCorruptState(at: url), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try Data().write(to: url)
        XCTAssertEqual(Store.recoverCorruptState(at: url), 1, "0 байт = оборванная запись")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        for c in try FileManager.default.contentsOfDirectory(atPath: Paths.appSupport.path)
        where c.hasPrefix("state.json.corrupt-") {
            try? FileManager.default.removeItem(at: Paths.appSupport.appendingPathComponent(c))
        }
    }

    /// R2-4: «Удалить сервер» обязан сносить и копию конфига с приватным
    /// ключом — раньше осиротка жила в домашнем каталоге вечно
    func testRemoveServerDeletesProfileConf() throws {
        let store = Store.shared
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-\(UUID().uuidString).conf")
        try goodConf.write(to: src, atomically: true, encoding: .utf8)
        let spec = try store.importServer(from: src)
        defer { store.removeServer(id: spec.id); try? FileManager.default.removeItem(at: src) }
        let profile = Paths.appSupport
            .appendingPathComponent("profiles").appendingPathComponent(spec.id + ".conf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.path),
                      "импорт обязан оставить копию (контроль прежнего контракта)")
        store.removeServer(id: spec.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path),
                       "осиротевший приватный ключ удалён вместе с сервером")
    }

    /// R3-9 (прогон №3): толерантный decode State проглатывает «синтаксически
    /// живой, содержательно пустой» JSON («{}») — это тот же тихий «конфиг
    /// пустой» из R2-3. Боевой writer ВСЕГДА пишет ключи apps+servers, значит
    /// файл без них — битый: эвакуировать
    func testSemanticEmptyJsonIsQuarantined() throws {
        try FileManager.default.createDirectory(at: Paths.appSupport,
                                                withIntermediateDirectories: true)
        let url = Paths.appSupport.appendingPathComponent("state.json")
        try? FileManager.default.removeItem(at: url)
        try "{}".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(Store.recoverCorruptState(at: url), 1,
                       "«{}» без ключей — не боевой файл, эвакуировать")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        for c in try FileManager.default.contentsOfDirectory(atPath: Paths.appSupport.path)
        where c.hasPrefix("state.json.corrupt-") {
            try? FileManager.default.removeItem(at: Paths.appSupport.appendingPathComponent(c))
        }
    }

    /// ловушка R3-9 (перепроверка руками): v1-файл легально НЕ содержит
    /// ключей apps/servers (только profileName/profileText) — live-критерий
    /// обязан принимать его, иначе эвакуация убьёт миграцию v1→v2 до запуска
    func testLegacyV1FileIsNotQuarantined() throws {
        try FileManager.default.createDirectory(at: Paths.appSupport,
                                                withIntermediateDirectories: true)
        let url = Paths.appSupport.appendingPathComponent("state.json")
        let v1 = #"{"profileName":"дом","profileText":"[Interface]\nPrivateKey = x=\n"}"#
        try v1.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(Store.recoverCorruptState(at: url), 0,
                       "v1-файл (только profileText) — живой, не эвакуировать")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
