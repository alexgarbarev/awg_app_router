import XCTest
@testable import AWGAppRouterKit

/// D-19 (диагностика 08.12): демону PATH не наследуется, утилиты вызываются
/// абсолютными путями — а Apple их между /usr/bin и /usr/sbin переносит
/// (macOS 27: scutil живёт в /usr/sbin, dscacheutil — в /usr/bin). Одиночный
/// хардкод молча ломал весь P-0: capture давал "", keeper считал это сбоем
/// спавна и план DNS не пересматривал НИКОГДА, ни на одной версии macOS.
final class SystemToolTests: XCTestCase {
    func testPicksFirstExecutableCandidate() {
        // заведомо живой путь стоит ВТОРЫМ — выбирается всё равно первый
        // реально исполняемый, порядок = приоритет
        XCTAssertEqual(SystemTool.firstExecutable(["/bin/definitely-not-here", "/bin/ls",
                                                   "/usr/bin/ls"]), "/bin/ls")
    }
    func testPrefersEarlierCandidate() {
        // обе живые — берём ПЕРВУЮ: контракт приоритета, а не «любую».
        // Детерминизм без догадок о layout ОС (реальный /usr/bin/ls на 27
        // уже не существует — ровно этот класс ошибок и лечим): два своих
        // исполняемых файла в песочнице
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("systool-\(UUID().uuidString)")
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: d) }
        let a = d.appendingPathComponent("tool-a").path
        let b = d.appendingPathComponent("tool-b").path
        try? "".write(toFile: a, atomically: true, encoding: .utf8)
        try? "".write(toFile: b, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: a)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: b)
        XCTAssertEqual(SystemTool.firstExecutable([a, b]), a)
    }
    func testNilWhenNoneExist() {
        XCTAssertNil(SystemTool.firstExecutable(["/usr/bin/awgapprouter-no-such-tool",
                                                 "/bin/awgapprouter-no-such-tool"]))
    }
    func testScutilCandidatesCoverBothLocations() {
        // контракт для демона: scutil обязан находиться хотя бы на ОДНОЙ macOS
        // из пары каталогов — список должен покрывать оба
        XCTAssertTrue(SystemTool.scutilCandidates.contains("/usr/sbin/scutil"))
        XCTAssertTrue(SystemTool.scutilCandidates.contains("/usr/bin/scutil"))
    }
    func testNonDirectoryPathsIgnored() {
        // каталог — не утилита (isExecutableFile на /tmp вернёт true на части
        // Darwin? не полагаемся: каталог обязан отсеиваться)
        let home = FileManager.default.temporaryDirectory.path
        XCTAssertNotEqual(SystemTool.firstExecutable([home, "/bin/ls"]), home)
    }
}
