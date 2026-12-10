import Foundation

/// P-14: разбор вывода route -n get default — шлюз и интерфейс основного
/// маршрута машины. Чистая функция: демон (Gateway.current, фолбэк перехвата
/// DNS, отпечаток сети) и тесты читают одно и то же.
///
/// Живой вывод:
///     route to: default
/// destination: default
///        mask: default
///     gateway: 192.168.1.1
///   interface: en0
///
/// Берётся ПЕРВАЯ строка каждого ключа. Значение может содержать двоеточия
/// (v6-шлюз fe80::1%en0), поэтому разрез — только по первому двоеточию.
public enum DefaultRoute {
    public static func parse(_ text: String) -> (gateway: String?, interface: String?) {
        var gateway: String?
        var interface: String?
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, !parts[1].isEmpty else { continue }
            switch parts[0] {
            case "gateway" where gateway == nil: gateway = parts[1]
            case "interface" where interface == nil: interface = parts[1]
            default: break
            }
        }
        return (gateway, interface)
    }
}
