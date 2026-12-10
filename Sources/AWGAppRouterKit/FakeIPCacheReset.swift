import Foundation

/// P-13 (кнопка «Сбросить fake-IP DNS-кэш» в «Диагностике»): что именно
/// делает сброс — чистая таблица, чтобы демон и тесты читали одно и то же.
///
/// Fake-адреса могли осесть в трёх слоях, и сброс обязан пройти по всем:
///  • файл `experimental.cache_file` ядра (`Paths.fakeipCache`) — в нём и
///    стор «fake-адрес → домен», и DNS-кэш ядра;
///  • живой стор в памяти ядра — без перезапуска ядра не очищается (hot-API
///    на это нет), поэтому при включённой защите сброс = плановый рестарт;
///  • системный DNS-кэш macOS (mDNSResponder + dscacheutil) — иначе
///    getaddrinfo-приложения ещё TTL отдавали бы старые fake-адреса.
public enum FakeIPCacheReset {
    public enum Step: String, Equatable, CaseIterable {
        /// снять ядро: живой стор в памяти иначе не очистить
        case stopCore
        /// удалить файл кэша ядра — ПОСЛЕ остановки: живой box держит файл
        /// открытым и продолжил бы писать в уже отвязанный inode
        case deleteCacheFile
        /// поднять ядро заново — с пустым стором
        case startCore
        /// сбросить системный DNS-кэш машины
        case flushSystemDNS
    }

    /// Ядро выключено («Выключить полностью») — останавливать и поднимать
    /// нечего: чистим файл и системный кэш. Иначе — плановый рестарт ядра.
    public static func steps(coreRunning: Bool) -> [Step] {
        coreRunning
            ? [.stopCore, .deleteCacheFile, .startCore, .flushSystemDNS]
            : [.deleteCacheFile, .flushSystemDNS]
    }

    /// P-14: стор fake-адресов переживает только ЧИСТОЕ снятие ядра.
    ///
    /// Ядро пишет указатель пула в файл кэша только в Close() (и при
    /// резервировании блока). Если ядро сняли по SIGKILL или оно упало,
    /// указатель на диске отстаёт от выданных адресов: после старта пул
    /// откатится и раздаст занятые адреса чужим доменам, а клиенты ещё
    /// TTL (600 с) ходят по старым. Сброс стора + сброс системного
    /// DNS-кэша (он и так делается на подъёме tun) дают честный отказ
    /// «missing fakeip record» на несколько секунд вместо тихого ухода
    /// не на тот сайт на десять минут.
    public static func mustResetStore(_ kind: BoxExit.Kind) -> Bool {
        kind != .graceful
    }

    /// Строка в лог демона: почему стор сбрасывается (вид снятия ядра).
    public static func storeResetNote(_ kind: BoxExit.Kind) -> String {
        switch kind {
        case .graceful: return "ядро снято чисто"
        case .killed: return "ядро снято сигналом без обработки"
        case .crashed: return "ядро упало"
        }
    }

    /// Итог для GUI и лога: что именно сделали.
    public static func summary(coreRunning: Bool, fileExisted: Bool) -> String {
        let file = fileExisted ? "кэш fake-IP удалён" : "кэша fake-IP на диске не было"
        let core = coreRunning ? ", ядро перезапущено" : " (ядро выключено)"
        return "\(file)\(core), системный DNS-кэш сброшен"
    }
}
