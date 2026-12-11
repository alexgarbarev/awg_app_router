import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Автоматическая проверка ГЕОМЕТРИИ главного окна — ответ на регрессию
/// ручного теста 30.11 («таблица уехала вправо», «строка прилипла к левому
/// краю», лечилось ручным ресайзом): раньше раскладка проверялась только
/// глазами. Здесь окно реально собирается офф-скрин, ресайзится и проверяется
/// инвариантами; плюс golden-дамп кадров всех видимых вью (deadzone/сдвиг
/// ловится как diff кадров, без пиксельных скриншотов и WindowServer-зависимостей).
final class WindowGeometryTests: XCTestCase {
    override class func setUp() {
        TestSandbox.isolate()
        TestSandbox.resetStore()   // golden детерминирован: пустой store, не остатки GlobalRowTests
    }

    private static let fixedStatusText = "1/1 серверов live · 3/3 приложений в туннеле · tun ✓"

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared   // NSView/NSWindow требуют существующего NSApp
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 640, height: 520))
        // фиксируем текст статуса: его длина влияет на intrinsic widths
        if let label = win.contentView?.descendantMarked("status") as? NSTextField {
            label.stringValue = Self.fixedStatusText
        }
        win.contentView?.layoutSubtreeIfNeeded()
        return win
    }

    private func relayout(_ win: NSWindow, _ size: NSSize) {
        win.setContentSize(size)
        win.contentView?.layoutSubtreeIfNeeded()
    }

    /// все видимые вью с ненулевым размером, их frame в координатах contentView
    private func visibleFrames(_ root: NSView) -> [(view: NSView, rect: NSRect)] {
        var out: [(NSView, NSRect)] = []
        func walk(_ v: NSView) {
            guard !v.isHidden, !v.frame.isEmpty else { return }
            if let content = root.window?.contentView, v !== content {
                out.append((v, v.convert(v.bounds, to: content)))
            }
            v.subviews.forEach(walk)
        }
        walk(root)
        return out
    }

    // MARK: инварианты

    /// всё видимое лежит внутри contentView (±1pt) — «уехавшая за край таблица»
    /// или прилиплипая к рамке строка падают здесь
    private func assertInsideContent(_ win: NSWindow, _ tag: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        guard let content = win.contentView else { return XCTFail("no contentView") }
        let b = content.bounds
        for (v, r) in visibleFrames(content) {
            let inside = r.minX >= b.minX - 1 && r.maxX <= b.maxX + 1
                      && r.minY >= b.minY - 1 && r.maxY <= b.maxY + 1
            if !inside {
                XCTFail("\(tag): \(type(of: v)) вне контента: x=\(r.minX)...\(r.maxX) y=\(r.minY)...\(r.maxY) в окне \(b.width)x\(b.height) — \(Self.describe(v))",
                        file: file, line: line)
            }
        }
    }

    /// внешний стек с edgeInsets 12: его строки (topBar/container/bottomStack)
    /// обязаны начинаться на 12 и быть шириной «стек − 24» — пустая колонка
    /// слева или кривой сдвиг ловятся именно тут
    private func assertOuterInsets(_ win: NSWindow, _ tag: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        guard let content = win.contentView,
              let outer = content.subviews.first as? NSStackView else {
            return XCTFail("\(tag): outer stack не найден", file: file, line: line)
        }
        for row in outer.arrangedSubviews where !row.isHidden {
            let r = row.convert(row.bounds, to: content)
            XCTAssertEqual(r.minX, 12, accuracy: 1.5,
                           "\(tag): строка внеш. стека \(type(of: row)) съехала по X (minX=\(r.minX))",
                           file: file, line: line)
            XCTAssertEqual(r.width, content.bounds.width - 24, accuracy: 1.5,
                           "\(tag): строка внеш. стека \(type(of: row)) не на всю ширину (w=\(r.width) vs \(content.bounds.width - 24))",
                           file: file, line: line)
        }
    }

    private static func describe(_ v: NSView) -> String {
        var path = [String]()
        var cur: NSView? = v
        while let c = cur {
            path.insert(String(describing: type(of: c)), at: 0)
            cur = c.superview
        }
        return path.joined(separator: "/")
    }

    // MARK: тесты

    /// ресайз-сценарий пользователя: открыл → растянул → сжал → растянул.
    /// после КАЖДОГО шага всё на месте (ручной тест 30.11 чинился ресайзом —
    /// теперь если что-то «встаёт на место только после ресайза», значит до
    /// ресайза оно падало здесь)
    func testResizeKeepsEverythingInside() {
        let win = makeWindow()
        let sizes: [(NSSize, String)] = [
            (NSSize(width: 640, height: 520), "размер по умолчанию"),
            (NSSize(width: 985, height: 778), "растянуто (user screenshot)"),
            (NSSize(width: 560, height: 440), "сжато в минимум"),
            (NSSize(width: 985, height: 778), "растянуто снова"),
            (NSSize(width: 1440, height: 900), "очень широко"),
        ]
        for (s, tag) in sizes {
            relayout(win, s)
            assertInsideContent(win, tag)
            assertOuterInsets(win, tag)
        }
    }

    /// fresh-окно сразу большим (как восстановление/второй запуск без ресайза)
    func testFreshLargeWindowLayout() {
        let win = makeWindow()
        relayout(win, NSSize(width: 985, height: 778))
        assertInsideContent(win, "fresh large")
        assertOuterInsets(win, "fresh large")
    }

    /// вкладка «Туннели» (строка «Остальной трафик» + подсказка) — геометрия
    /// тоже никогда глазами не виделась
    func testServersTabGeometry() {
        let win = makeWindow()
        relayout(win, NSSize(width: 985, height: 778))
        // переключаем вкладку честно: через target/action сегмента (путь UI)
        func findSegment(_ v: NSView) -> NSSegmentedControl? {
            if let s = v as? NSSegmentedControl { return s }
            for sub in v.subviews { if let s = findSegment(sub) { return s } }
            return nil
        }
        guard let seg = win.contentView.flatMap({ findSegment($0) }),
              let target = seg.target, let action = seg.action else {
            return XCTFail("сегмент вкладок не найден")
        }
        // по label, а не индексом: порядок вкладок менялся (LR-22), тест
        // обязан переключить ИМЕННО «Туннели»
        seg.selectedSegment = (0..<seg.segmentCount).first { seg.label(forSegment: $0) == "Туннели" } ?? -1
        target.perform(action)
        win.contentView?.layoutSubtreeIfNeeded()
        assertInsideContent(win, "вкладка Туннели")
        assertOuterInsets(win, "вкладка Туннели")
    }

    // MARK: golden кадров

    /// детерминированный прогон: фиксированные размеры, фиксированный текст
    /// статуса; дамп кадров сравнивается с коммиченным golden (допуск 2pt —
    /// метрики шрифтов/контролов между ОС могут гулять на 1pt). Golden пишет
    /// `UPDATE_GEOMETRY_GOLDEN=1 swift test`.
    func testGeometryGolden() {
        let win = makeWindow()
        relayout(win, NSSize(width: 985, height: 778))
        guard let content = win.contentView else { return XCTFail("no contentView") }
        var lines = [String]()
        func walk(_ v: NSView, depth: Int) {
            guard !v.isHidden, !v.frame.isEmpty else { return }
            let r = v.convert(v.bounds, to: content)
            lines.append("\(String(repeating: "  ", count: depth))\(type(of: v)) "
                + "x=\(Int(r.minX.rounded())) y=\(Int(r.minY.rounded())) "
                + "w=\(Int(r.width.rounded())) h=\(Int(r.height.rounded()))")
            v.subviews.forEach { walk($0, depth: depth + 1) }
        }
        walk(content, depth: 0)
        let dump = lines.joined(separator: "\n") + "\n"

        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Goldens/geometry-985x778.txt")
        if ProcessInfo.processInfo.environment["UPDATE_GEOMETRY_GOLDEN"] == "1" {
            try? dump.write(to: url, atomically: true, encoding: .utf8)
        }
        guard let golden = try? String(contentsOf: url, encoding: .utf8) else {
            return XCTFail("golden нет (\(url.path)) — сгенерируй: UPDATE_GEOMETRY_GOLDEN=1 swift test")
        }
        let g = golden.split(separator: "\n").map(String.init)
        let d = dump.split(separator: "\n").map(String.init)
        XCTAssertEqual(g.count, d.count, "число видимых вью изменилось — diff:\n\(Self.diff(g, d))")
        for (a, b) in zip(g, d) where a != b {
            // допуск: тот же путь (глубина+тип), координаты в пределах 2pt
            let nameA = a.components(separatedBy: " x=").first ?? a
            let nameB = b.components(separatedBy: " x=").first ?? b
            if nameA != nameB || !Self.closeWithin(a, b, tol: 2) {
                XCTFail("golden расходится:\n  golden: \(a)\n  сейчас: \(b)")
            }
        }
    }

    /// та же ли строка дампа, только координаты гуляют в пределах tol
    private static func closeWithin(_ a: String, _ b: String, tol: Int) -> Bool {
        let na = a.split(separator: " ").filter { !$0.contains("=") }
        let nb = b.split(separator: " ").filter { !$0.contains("=") }
        let va = ka(a), vb = ka(b)
        guard na == nb, va.count == vb.count, !va.isEmpty else { return false }
        return zip(va, vb).allSatisfy { abs($0 - $1) <= tol }
    }
    private static func ka(_ s: String) -> [Int] {
        ["x=", "y=", "w=", "h="].compactMap { k in
            guard let r = s.range(of: k) else { return nil }
            return Int(s[r.upperBound...].prefix { $0.isNumber || $0 == "-" })
        }
    }
    private static func diff(_ a: [String], _ b: [String]) -> String {
        var out = [String]()
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : "<нет>", y = i < b.count ? b[i] : "<нет>"
            if x != y { out.append("+ \(y)\n- \(x)") }
        }
        return out.joined(separator: "\n")
    }
}
