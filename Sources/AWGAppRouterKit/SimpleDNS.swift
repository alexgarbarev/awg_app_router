import Foundation

/// Минимальный DNS-кодек для зонда честного резолвера (детектор fake-IP).
/// Только сборка A-запроса и разбор A-записей из ответа; ничего лишнего ядру
/// зонда не нужно. Разбор тотально границы-проверяющий: мусор/обрезок →
/// пустой (или частичный) ответ без падения. Сжатие имён (RFC 1035 указатели)
/// поддерживается на чтении.
public enum SimpleDNS {
    /// A-запрос (RD=1, QDCOUNT=1). Пустой массив — имя непригодно (пусто,
    /// пустая метка, метка >63, суммарно >255) — зонд не спавнится вовсе.
    public static func query(id: UInt16, name: String) -> [UInt8] {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !name.isEmpty, !labels.isEmpty,
              labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 && $0.allSatisfy(isAllowedLabelChar) }),
              name.count <= 253 else { return [] }
        var out: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00,
                            0, 1, 0, 0, 0, 0, 0, 0]
        for label in labels {
            out.append(UInt8(label.count))
            out.append(contentsOf: Array(label.utf8))
        }
        out.append(0)
        out.append(contentsOf: [0, 1, 0, 1])   // QTYPE=A, QCLASS=IN
        return out
    }

    private static func isAllowedLabelChar(_ c: Character) -> Bool {
        // ТОЛЬКО ASCII: длина метки считается по символам, а в пакет идёт UTF-8 —
        // не-ASCII буква (isLetter пропускает кириллицу) родила бы packet с
        // length-байтом меньше тела (ревью V21-07)
        c.isASCII && (c.isLetter || c.isNumber || c == "-" || c == "_")
    }

    /// Адреса A-записей из ANSWER. RCODE≠0 или битые заголовки → []. Уже
    /// разобранные записи сохранются, если хвост сообщения обрезан.
    /// expectedID — TXID нашего запроса: чужой/запоздалый пакет (V21-08) не
    /// должен кормить вердикт; nil — не сверять (только для чистых тестов).
    public static func parseARecords(_ msg: [UInt8], expectedID: UInt16? = nil) -> [String] {
        guard msg.count > 12 else { return [] }
        if let id = expectedID, (Int(msg[0]) << 8 | Int(msg[1])) != Int(id) { return [] }
        let flags = (Int(msg[2]) << 8) | Int(msg[3])
        guard flags & 0x000F == 0, flags & 0x8000 != 0 else { return [] }   // ответ, rcode=0
        let qd = (Int(msg[4]) << 8) | Int(msg[5])
        let an = (Int(msg[6]) << 8) | Int(msg[7])
        var i = 12
        // question: QDCOUNT раз «имя + 4 байта»
        for _ in 0..<qd {
            guard let next = skipName(msg, from: i) else { return [] }
            guard next + 4 <= msg.count else { return [] }
            i = next + 4
        }
        var out: [String] = []
        for _ in 0..<an {
            guard let afterName = skipName(msg, from: i),
                  afterName + 10 <= msg.count else { return out }
            let type = (Int(msg[afterName]) << 8) | Int(msg[afterName + 1])
            let rdlen = (Int(msg[afterName + 8]) << 8) | Int(msg[afterName + 9])
            let data = afterName + 10
            guard data + rdlen <= msg.count else { return out }
            if type == 1, rdlen == 4 {
                out.append("\(msg[data]).\(msg[data + 1]).\(msg[data + 2]).\(msg[data + 3])")
            }
            i = data + rdlen
        }
        return out
    }

    /// Конец имени в wire-формате: метки длины или указатель-сжатие (0b11…).
    /// Возвращает индекс ПОСЛЕ имени: указатель «закрывает» имя на месте
    /// (2 байта), нулевая метка — после себя (1 байт).
    private static func skipName(_ msg: [UInt8], from start: Int) -> Int? {
        var i = start
        var hops = 0
        while i < msg.count {
            let len = Int(msg[i])
            if len & 0xC0 == 0xC0 {           // указатель: 2 байта, имя закончено
                return i + 1 < msg.count ? i + 2 : nil
            }
            if len == 0 { return i + 1 }
            if len > 63 { return nil }
            i += 1 + len
            hops += 1
            if hops > 128 { return nil }      // зашита от циклов метками
        }
        return nil
    }
}
