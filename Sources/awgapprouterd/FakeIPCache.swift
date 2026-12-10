import Foundation
import AWGAppRouterKit

/// P-12/P-13: файл кэша ядра с персистом fakeip-стора
/// (`experimental.cache_file`, см. Paths.fakeipCache).
enum FakeIPCache {
    /// Битый файл роняет старт ядра, а права 0644 выдали бы историю доменов
    /// всем пользователям. allowDelete — только перед стартом ядра: на живом
    /// кэше (ядро пишет в файл) удалять нельзя.
    static func prepare(allowDelete: Bool) {
        let path = Paths.fakeipCache
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return }
        if allowDelete, let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) {
            let head = (try? fh.read(upToCount: 32)) ?? Data()
            try? fh.close()
            if !FakeIPCacheFile.looksValid(head) {
                NSLog("awgapprouterd: !! %@ не похож на кэш ядра — удаляем (стор пересоздастся)", path)
                try? fm.removeItem(atPath: path)
                return
            }
        }
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let perm = attrs[.posixPermissions] as? NSNumber, perm.intValue != 0o600 {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
    }

    /// P-13: ручной сброс — удалить файл кэша ядра (в нём стор fake-адресов и
    /// DNS-кэш ядра). Вызывать ПОСЛЕ остановки ядра: живой box держит файл
    /// открытым и продолжил бы писать в уже отвязанный inode — новый box
    /// обязан стартовать без файла. existed = файл был на диске; error = текст
    /// отказа (файл остался на месте — сброс неполный).
    static func delete() -> (existed: Bool, error: String?) {
        let path = Paths.fakeipCache
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return (false, nil) }
        do {
            try fm.removeItem(atPath: path)
            NSLog("awgapprouterd: сброс fake-IP: %@ удалён", path)
            return (true, nil)
        } catch {
            let msg = (error as NSError).localizedDescription
            NSLog("awgapprouterd: !! сброс fake-IP: не удалось удалить %@ (%@)", path, msg)
            return (true, msg)
        }
    }
}
