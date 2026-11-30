import Foundation

// U-4 (30.11): доказательство утечки «Thread-цикл без autoreleasepool» —
// ровно того баг'а, что раздувал RSS awgapprouterd до ~700 МБ/сутки (тик
// супервизора на голом Thread). Запуск:
//   swiftc -O scripts/leak-proof-autorelease.swift -o /tmp/lp
//   /tmp/lp          → рост RSS ~100+ МБ (как было в демоне)
//   /tmp/lp --pool   → плоский график (как в демоне после фикса)
// Эмуляция tick-потока: тик = типичные ObjC-аллокации супервизора.
// RSS меряется ВНУТРИ потока на последней итерации (до выхода из блока
// Thread — иначе Foundation мог бы погасить один большой пул и скрыть эффект).
func tickWork() {
    let p = Pipe()
    _ = try? p.fileHandleForReading.close()
    _ = try? p.fileHandleForWriting.close()
    let data = Data(repeating: 0x41, count: 4096)
    _ = String(data: data, encoding: .utf8)
    _ = URL(fileURLWithPath: "/etc/awgapprouter/servers.json").path
    _ = (NSError(domain: "d", code: 1) as NSError).localizedDescription
    _ = NSString(string: "hot-select (синхронизация)").length
}

func rssMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return Double(info.resident_size) / 1e6
}

let pool = CommandLine.arguments.contains("--pool")
let n = 300_000
let done = DispatchSemaphore(value: 0)
var peakInside = 0.0
let t = Thread {
    let start = rssMB()
    for i in 0..<n {
        if pool { autoreleasepool { tickWork() } } else { tickWork() }
        if i == n - 1 { peakInside = rssMB() - start }
    }
    done.signal()
}
t.start()
done.wait()
print("pool=\(pool): рост RSS внутри потока за \(n) тиков: \(String(format: "%.1f", peakInside)) MB")
