import Foundation

/// Свирепство boot-очистки осиротевших temp-файлов в /etc/awgapprouter
/// (D-4, аудит 05.12). Живой урок Г-12 из v1.5.0: базы вида «.config.json»
/// не матчили НИЧЕГО — имя temp-файла атомарной записи Foundation это
/// «<файл>.sb-XXXXXXXX-YYYYYY» БЕЗ ведущей точки (проверено живьём, прогон
/// №13). Осиротевшие temp переживают любой точечный свип вечно, а среди них
/// — config.json.sb-* с приватными ключами и api.secret.sb-* с секретом.
public enum TempSweep {
    /// Проверяет имя из contentsOfDirectory(etcDir) на «мусор пережитого
    /// crash писателя». Живые файлы каталога («config.json», «mode»,
    /// «api.secret», «ctl.key»-соседи) не матчатся никогда.
    public static func isOrphan(_ name: String) -> Bool {
        // 1) Foundation atomically: write — «<имя>.sb-<hex>-<hex>».
        //    Подстроковый тест, а не перечисление баз: список имён файлов
        //    растёт (прошлая версия перечисляла — и снова бы отстала)
        if name.contains(".sb-") { return true }
        // 2) наш структурный check-temp (Supervisor: config.json.check-<UUID>)
        if name.hasPrefix("config.json.check-") { return true }
        // 3) legacy-гигиена: точечные базы из свипа до v1.5.1 (чужие писатели
        //    могут оставить и такие; живых файлов с точкой в etcDir нет)
        let legacy = [".config.json", ".servers.json", ".lists.json", ".apps.json",
                      ".api.secret", ".mode", ".check-", ".dns-routes.json"]
        return legacy.contains(where: { name.hasPrefix($0) })
    }
}
