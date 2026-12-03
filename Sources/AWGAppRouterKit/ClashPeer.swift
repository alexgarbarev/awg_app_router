import Foundation

/// LR-49 (G-11 финального ревью 1.3.0): супервизор соединяется на clash-порт
/// (127.0.0.1:39080) и шлёт `Authorization: Bearer` тому, кто порт держит.
/// Локальный процесс, занявший порт в окно между снятием старого box и bind
/// нового, угонял секрет — а это полный контроль селекторов, dns-swap и
/// DELETE /connections от непривилегированного кода.
///
/// Доказательство пира: getsockopt(LOCAL_PEERPID) на macOS работает только
/// для AF_UNIX (на TCP — EPROTONOSUPPORT, замерено 03.12). Поэтому спрашиваем
/// ядро иначе: сканируем fd-ы НАШЕГО box (libproc) — если ОН держит
/// LISTEN на порту, connect() ядром гарантированно приводит к нему
/// (перехват через SO_REUSEPORT невозможен: Go в sing-box reuseport не
/// включает, второй bind честного слушателя получил бы EADDRINUSE).
/// Pure-сравнение — здесь (тестируется), скан — тонкая обвязка в
/// супервизоре; на результат — ≤1-секундный кэш, чтобы не платить
/// syscall-за- cadaный fd на каждом тике.
public enum ClashPeer {
    /// факт одного fd-а box: tcp/не-tcp, слушает/нет, локальный порт КАК В
    /// ЯДРЕ (network order, insi_lport — эмпирика 03.12: не хост-порядок)
    public struct SocketFact {
        public let isTCP: Bool
        public let isListening: Bool
        public let localPortBigEndian: UInt16
        public init(isTCP: Bool, isListening: Bool, localPortBigEndian: UInt16) {
            self.isTCP = isTCP; self.isListening = isListening
            self.localPortBigEndian = localPortBigEndian
        }
    }

    /// наш ли слушатель порта среди fd-ов box? пусто/сомнительно — false
    /// (fail-closed: вызывающий трактует как «API недоступен», штатный bounce)
    public static func ownsListener(_ facts: [SocketFact], port: UInt16) -> Bool {
        let want = port.bigEndian
        return facts.contains { $0.isTCP && $0.isListening && $0.localPortBigEndian == want }
    }
}
