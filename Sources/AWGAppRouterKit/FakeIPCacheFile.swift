import Foundation

/// P-12: заголовок файла кэша ядра (bbolt): magic 0xED0CDAED в офсете 16
/// (снято с живого файла: `ed da 0c ed`). Битый файл роняет старт ядра
/// (bbolt открывает его на Start и падает), поэтому демон удаляет его заранее.
public enum FakeIPCacheFile {
    public static func looksValid(_ head: Data) -> Bool {
        // 32 байта — минимум, чтобы отсечь обрезанный до заголовка файл
        guard head.count >= 32 else { return false }
        return head[16] == 0xED && head[17] == 0xDA && head[18] == 0x0C && head[19] == 0xED
    }
}
