import XCTest
@testable import AWGAppRouterKit

/// LR-24 (регрессия 01.12, живой отчёт): «Обновить демон» нажимается, пароль
/// введён, демон реально переустанавливается — а баннер НЕ уходит и кнопка
/// остаётся. Причина: minDaemonVersion задрали на 1.1.13 — версию ЛИНИИ
/// ПРИЛОЖЕНИЯ, тогда как демон докладывает daemonVersion из СВОЕЙ линейки
/// (1.1.2) и никогда не доложит 1.1.13. Баннер вечен, sync запрещён
/// (blocksV17Sync сравнивает те же числа) — свежий демон считается устаревшим
/// собственным же GUI. Инварианты ниже были неотестированы — зря.
final class VersionGateTests: XCTestCase {

    /// ГЛАВНЫЙ инвариант: демон, который GUI несёт в своём бандле (тот же
    /// исходник Version.swift), обязан проходить гейт этого GUI. Иначе
    /// «Обновить демон» неуспешен BY CONSTRUCTION: обновлённый демон докладывает
    /// версию, которую гейт снова считает старой.
    func testBundledDaemonPassesOwnGate() {
        XCTAssertFalse(daemonVersionOlderThan(daemonVersion, than: minDaemonVersion),
            "minDaemonVersion=\(minDaemonVersion) выше, чем версия \(daemonVersion), которую демон "
            + "вообще способен доложить: баннер «Обновить демон» вечен, sync забит blocksV17Sync")
    }

    /// Ритуал release.sh --daemon поднимает daemonVersion и minDaemonVersion
    /// вместе; manual-правка minDaemonVersion в обход ритуала (мой фейл 01.12)
    /// уводила гейт в app-линейку. Пока демон один — равенство и есть ритуал.
    func testMinDaemonVersionIsADaemonLineVersion() {
        XCTAssertEqual(minDaemonVersion, daemonVersion,
            "гейт живёт в линейке daemonVersion; версия приложения сюда не пишется")
    }
}
