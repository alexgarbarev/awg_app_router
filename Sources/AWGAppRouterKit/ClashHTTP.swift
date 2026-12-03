import Foundation

/// Разбор тела HTTP-ответа clash_api поверх сырого сокета (LR-42, 03.12).
///
/// Почему это вообще нужно: clash_api — это Go net/http, а он при streaming-
/// теле больше внутреннего буфера (2048 Б) отдаёт `Transfer-Encoding: chunked`
/// БЕЗ Content-Length. Живой спайк 03.12 (тот же бинарь ядра, что в бою):
/// GET /connections с 30 соединениями — chunked, тело начинается с hex-
/// размера (`2b3c\r\n{...`); короткие ответы (пустые) — с Content-Length.
/// Raw-чтение демона без декаoding получало не JSON, JSONSerialization
/// молча падал, карта выхода пустела и счётчик тихомолком возвращался к
/// прежней lsof-эвристике — ровно симптом LR-42 в бою при 31 соединении
/// (DELETE/PUT при этом отвечают 204 без тела, поэтому фрейминг раньше
/// никогда не всплывал).
///
/// Фрейминг (RFC 7230 §7.1): строка «hex-размер[;расширение]» CRLF, столько
/// байт, CRLF; чанк размера 0 завершает (трейлеры до пустой строки
/// отбрасываются). Не-chunked — тело как есть. битый фрейминг → nil:
/// вызывающий деградирует в тот же молчаливый fallback, а не паникует.
public enum ClashHTTP {
    public static func decodeBody(head: String, _ body: Data) -> String? {
        let isChunked = head.split(separator: "\r\n").contains { line in
            let l = line.lowercased()
            return l.hasPrefix("transfer-encoding:") && l.contains("chunked")
        }
        guard isChunked else { return String(data: body, encoding: .utf8) }
        let b = [UInt8](body)
        var out: [UInt8] = []
        var i = 0
        while true {
            // строка размера: до CRLF; пустая строка размера — мусор
            var j = i
            while j + 1 < b.count, !(b[j] == 13 && b[j + 1] == 10) { j += 1 }
            guard j + 1 < b.count, b[j] == 13, b[j + 1] == 10, j > i,   // CRLF реально найден
                  let line = String(bytes: b[i..<j], encoding: .ascii),
                  let sizeHex = line.split(separator: ";").first?.trimmingCharacters(
                    in: .whitespaces),
                  // G-1 (ревью 1.3.0): Int(_, radix:16) принимает знак — «-2» давал
                  // невалидный диапазон b[(j+2)..<j] (fatalError в root-демоне),
                  // «7fffffffffffffff» — overflow на сложении. Враждебный локальный
                  // сокет не должен уметь вешать демона: только nil (тихий fallback).
                  let size = Int(sizeHex, radix: 16), size >= 0,
                  size <= b.count - (j + 2) else { return nil }
            if size == 0 { break }                 // трейлеры после 0-чанка не нужны
            let dataStart = j + 2
            let dataEnd = dataStart + size
            guard dataEnd + 2 <= b.count, b[dataEnd] == 13, b[dataEnd + 1] == 10 else { return nil }
            out.append(contentsOf: b[dataStart..<dataEnd])
            i = dataEnd + 2
        }
        return String(bytes: out, encoding: .utf8)
    }
}
