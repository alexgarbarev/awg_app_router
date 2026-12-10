import Foundation

/// LR-41: честный оратор про смерть ядра. Плановое снятие box при рестарте
/// (terminate/SIGKILL эскалация осиротевшего предшественника) НЕ падение:
/// до разделения лог-строка была идентична аварии, и любой читатель
/// daemon.log тратил вечер на «расследование» rc=9, который был убилен
/// самим супервизором по плану (живьём 02.12 17:52–17:53).
public enum BoxExit {
    /// P-14: как ядро закончило работу — от этого зависит судьба fakeip-стора
    /// (см. FakeIPStorePolicy): только чистое снятие успевает дописать
    /// указатель пула в файл кэша.
    public enum Kind: Equatable {
        /// обработало сигнал и вышло с кодом 0 — Close() отработал
        case graceful
        /// снято сигналом без обработки (SIGKILL; реже — SIGTERM)
        case killed
        /// ненулевой код возврата (FATAL на конфиге, падение)
        case crashed
    }

    /// Foundation: terminationReason == .uncaughtSignal означает «убит
    /// сигналом», а terminationStatus тогда — номер сигнала (9, 15).
    public static func classify(uncaughtSignal: Bool, status: Int32) -> Kind {
        if uncaughtSignal { return .killed }
        return status == 0 ? .graceful : .crashed
    }

    /// Сообщение в лог + признак «это сбой» (lastError пишется только им).
    /// rc — сырой terminationStatus ядра (9 = SIGKILL, 15 = SIGTERM).
    public static func describe(rc: Int32, planned: Bool) -> (log: String, isFailure: Bool) {
        if planned {
            return ("box снят при рестарте (rc=\(rc), kill по плану)", false)
        }
        return ("box завершился rc=\(rc)", true)
    }
}
