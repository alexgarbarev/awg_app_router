import AppKit
import UniformTypeIdentifiers
import AWGAppRouterKit

public final class MainViewController: NSViewController {
    // протоколы — internal conformance: таблицы/трей подключают нас как
    // dataSource/dragging destination только изнутри модуля
    // (ссылка «AppDelegate buildStatusItem» — по action-селекторам ObjC,
    // видимость протокола там не нужна)
    // видимость public — только ради shell-модуля приложения и geometry-тестов;
    // внутренности остаются internal
    public override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    // LR-22 (живое UX-замечание): редкое управление серверами — последним,
    // рабочие сущности (приложения, списки) первыми
    private let segment = NSSegmentedControl(labels: [NSLocalizedString("Приложения", comment: ""), NSLocalizedString("Списки", comment: ""), NSLocalizedString("Туннели", comment: "")],
                                              trackingMode: .selectOne, target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: NSLocalizedString("—", comment: ""))

    // LR-26: тип перетаскивания строк таблицы (не путать с fileURL из Finder);
    // payload «app:<row>»/«list:<row>» — чтобы drag из «Списков» не долетал
    // до «Приложений» и наоборот
    static let rowDragType = NSPasteboard.PasteboardType("dev.amnezia.awgapprouter.row")

    // таблица приложений
    private let appsTable = NSTableView()
    private let appsStack = NSStackView()
    // таблица серверов
    private let serversTable = NSTableView()
    private let serversStack = NSStackView()
    // таблица списков (домены/CIDR -> маршрут)
    private let listsTable = NSTableView()
    private let listsStack = NSStackView()
    // «остальной трафик» (sel-global): выбор + честная подсказка на вкладке «Туннели»
    private let globalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let globalHint = NSTextField(wrappingLabelWithString: "")
    /// v21 (фича 1): ворнинг «роутер раздаёт fake-IP» — прямо под подсказкой
    /// глобального режима (хостка: «рядом с переключателем»)
    private let routerFakeWarning = NSTextField(wrappingLabelWithString: "")
    private var globalSig = ""   // перерисовка только при РЕАЛЬНОМ изменении

    private let primaryButton = NSButton(title: NSLocalizedString("Запустить", comment: ""), target: nil, action: nil)
    private let powerButton = NSButton(title: NSLocalizedString("⏻ Выключить полностью…", comment: ""), target: nil, action: nil)
    private let updateButton = NSButton(title: NSLocalizedString("⟳ Обновить демон", comment: ""), target: nil, action: nil)
    /// сообщение «демон устарел/молчит» — отдельная строка ПОД кнопками:
    /// в титрах сверху оно переносилось на две строки и ломало layout
    private let updateNotice = NSTextField(labelWithString: "")
    private var noticeShown = false
    /// версии в углу: «app X · демон Y» — честная расшифровка «устарел/свеж»
    /// одним взглядом (сверка релизных версий, не байтов)
    private let versionLabel = NSTextField(labelWithString: "")
    /// кнопка ручного refresh — по одной в каждый бар (серверы/приложения/
    /// списки — LR-18: на «Списках» её потеряли, единственный бар без ⟳)
    private let refreshButtons: [NSButton] = [NSButton(), NSButton(), NSButton()]
    private let refreshIndicators: [NSProgressIndicator] = [NSProgressIndicator(), NSProgressIndicator(), NSProgressIndicator()]
    private var serversRefreshButton: NSButton { refreshButtons[0] }
    private var appsRefreshButton: NSButton { refreshButtons[1] }
    private var listsRefreshButton: NSButton { refreshButtons[2] }
    private var serversIndicator: NSProgressIndicator { refreshIndicators[0] }
    private var appsIndicator: NSProgressIndicator { refreshIndicators[1] }
    private var listsIndicator: NSProgressIndicator { refreshIndicators[2] }

    private var status: DaemonState?
    /// последний статус-вызов не получил ответа (демон зарегистрирован, но молчит)
    // internal — аудит B-1: переход в offline моделируется тестом напрямую
    // (в песочнице AWG_NO_DAEMON, где daemonInstalled() ложна, production-ветка
    // applyStatus(nil) не исполняется; флаг/рендер — тот же код)
    var daemonOffline = false
    /// событийная модель обновления (v13): демон пушит DaemonState в onState —
    /// любой refresh (push/pull/appear/кнопка) проходит через applyStatus,
    /// все элементы рендерятся из одного снимка, рассинхрон элементов невозможен;
    /// - после команды — pull-страховка 1 Гц ДО ожидаемого состояния: пуш
    ///   доводит мгновенно, таймер только для старого демона без пуша.
    private var pollTimer: Timer?
    /// фоновая сверка snapshot'ом, пока окно видимо (страховка от потери пуша)
    private var heartbeatTimer: Timer?
    private var pollDeadline: Date?
    private var pendingCheck: ((DaemonState?) -> Bool)?
    private var pendingTimeout: TimeInterval = 10
    private var pendingServerIDs = Set<String>()   // где крутим спиннер в точке
    private var pending = false
    private var syncing = false      // наш sync в полёте — состояние на демоне «устарело»
    /// швы для тестов стартового синка (в проде: проверка launchd-файла и syncNow)
    var daemonPresent: () -> Bool = { DaemonClient.shared.daemonInstalled() }
    var initialSyncAction: (() -> Void)?
    /// трей спрашивает нас о статусе/подключении ( AppDelegate buildStatusItem )
    /// LR-37: третья компонента — применённый снимок (nil при offline-ветке):
    /// трей строит иконку из НЕГО, а не дёргает второй status() за XPC
    public var onStatusUpdate: ((String, Bool, DaemonState?) -> Void)?

    private let store = Store.shared

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 480))

        segment.target = self
        segment.action = #selector(switchTab)
        segment.selectedSegment = 0
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        // сжимается ПОСЛЕДНОЙ, но по первому требованию ряда: «…» лучше,
        // чем вылезший за inset ряд с прилипшими к краю кнопками (30.11)
        statusLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        updateNotice.font = .systemFont(ofSize: 11, weight: .semibold)
        updateNotice.textColor = .systemOrange
        updateNotice.isHidden = true
        for (i, b) in refreshButtons.enumerated() {
            configureRefresh(b)
            b.identifier = NSUserInterfaceItemIdentifier(
                ["refresh-servers", "refresh-apps", "refresh-lists"][i])
        }
        for iv in refreshIndicators {
            iv.style = .spinning
            iv.controlSize = .small
            iv.isDisplayedWhenStopped = false
        }
        // верхняя строка — РУЧНЫЕ пины, не стек: NSStackView оставлял у
        // лейбла 2pt «клетки» за правым краем ряда, и при длинном статусе
        // всё в строке прилипало к краю окна (ручной тест 30.11). Здесь
        // правый край статуса приколот намертво — обрезать «…» дешевле,
        // чем сдвигать соседей
        statusLabel.identifier = NSUserInterfaceItemIdentifier("status")
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(segment)
        topBar.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            segment.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            segment.topAnchor.constraint(equalTo: topBar.topAnchor),
            segment.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            // правый край статуса приколот с компенсацией 2pt: NSTextField-
            // метка имеет ячейку-«клетку», выступающую на 2pt за bounds
            // (видно в дампе: NSTextFieldSimpleLabel.minX == -2 required),
            // без компенсации обрезанный «…» вставал вплотную к краю окна
            statusLabel.trailingAnchor.constraint(equalTo: topBar.trailingAnchor,
                                                  constant: -2),
            statusLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: segment.trailingAnchor,
                                                 constant: 8),
        ])

        // ---- вкладка приложений ----
        let addButton = NSButton(title: NSLocalizedString("＋ Приложение", comment: ""), target: self, action: #selector(addApp))
        let addCLIButton = NSButton(title: NSLocalizedString("＋ CLI утилита…", comment: ""), target: self, action: #selector(addCLI))
        let removeButton = NSButton(title: NSLocalizedString("−", comment: ""), target: self, action: #selector(removeSelected))
        let appsBar = NSStackView(views: [addButton, addCLIButton, removeButton, NSView(),
                                            appsIndicator, appsRefreshButton])
        appsBar.orientation = .horizontal
        appsBar.spacing = 8

        // суммарная ширина колонок должна влезать в «сжато в минимум» окна
        // (WindowGeometryTests): с появлением «Дерева» (шаг ⑨) остальные
        // поджатны; LR-25 добавил первый столбец-тумбл — бюджет держим
        for (id, title, width) in [("on", NSLocalizedString("Вкл", comment: ""), CGFloat(24)),
                                    ("name", NSLocalizedString("Приложение", comment: ""), CGFloat(124)),
                                    ("server", NSLocalizedString("Сервер", comment: ""), CGFloat(96)),
                                    ("conns", NSLocalizedString("Соединения", comment: ""), CGFloat(78)),
                                    // LR-45: колонка «Хелперы» убрана — бандл
                                    // матчится целиком всегда (matchesChildren)
                                    ("tree", NSLocalizedString("Дерево", comment: ""), CGFloat(50)),
                                    ("path", NSLocalizedString("Путь", comment: ""), CGFloat(130))] {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            appsTable.addTableColumn(col)
        }
        appsTable.dataSource = self
        appsTable.delegate = self
        appsTable.rowSizeStyle = .small
        // LR-43: двойной клик по строке приложения — диалог «что матчит ядро»
        // (тот же жест, что у servers/lists; раньше строку нельзя было править)
        appsTable.doubleAction = #selector(editAppMatcher)
        // LR-26: перетаскивание строк (порядок = приоритет) + drop файлов из
        // Finder сосуществуют: два pasteboard-типа на одной таблице
        appsTable.registerForDraggedTypes([.fileURL, Self.rowDragType])
        appsTable.draggingDestinationFeedbackStyle = .regular
        // удаление — контекстным меню (кнопка «−» остаётся как быстрый путь)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: NSLocalizedString("Изменить совпадение…", comment: ""),
                        action: #selector(editAppMatcher), keyEquivalent: "")
        appMenu.addItem(withTitle: NSLocalizedString("Удалить", comment: ""),
                        action: #selector(removeAppMenuAction), keyEquivalent: "")
        appMenu.items.forEach { $0.target = self }
        appsTable.menu = appMenu
        let appsScroll = wrapping(appsTable)

        appsStack.orientation = .vertical
        appsStack.alignment = .width
        appsStack.spacing = 8
        appsStack.translatesAutoresizingMaskIntoConstraints = false
        appsScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        appsScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        appsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        // кнопка/подсказка не должны «дышать» — иначе при нехватке высоты AppKit
        // сжимает бар в 0 и кнопки уезжают за край окна
        appsBar.setContentCompressionResistancePriority(.required, for: .vertical)
        appsBar.setContentHuggingPriority(.required, for: .vertical)
        appsStack.addArrangedSubview(appsBar)
        appsStack.addArrangedSubview(appsScroll)

        // ---- вкладка серверов ----
        let addServerButton = NSButton(title: NSLocalizedString("＋ Подключение (.conf)…", comment: ""), target: self,
                                        action: #selector(addServer))
        let delServerButton = NSButton(title: NSLocalizedString("−", comment: ""), target: self, action: #selector(removeServer))
        let srvBar = NSStackView(views: [addServerButton, delServerButton,
                                           NSView(), serversIndicator, serversRefreshButton])
        srvBar.orientation = .horizontal
        srvBar.spacing = 8

        for (id, title, width) in [("dot", "", CGFloat(24)),
                                    ("name", NSLocalizedString("Имя", comment: ""), CGFloat(150)),
                                    ("endpoint", NSLocalizedString("Эндпоинт", comment: ""), CGFloat(150)),
                                    ("conn", NSLocalizedString("Подключение", comment: ""), CGFloat(110))] {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            serversTable.addTableColumn(col)
        }
        serversTable.dataSource = self
        serversTable.delegate = self
        // контекстное меню — надёжнее двойного клика
        let srvMenu = NSMenu()
        srvMenu.addItem(withTitle: NSLocalizedString("Переименовать", comment: ""), action: #selector(renameServerAction),
                        keyEquivalent: "")
        srvMenu.addItem(.separator())
        srvMenu.addItem(withTitle: NSLocalizedString("Подключить / отключить", comment: ""),
                        action: #selector(toggleSelectedServer), keyEquivalent: "")
        srvMenu.addItem(withTitle: NSLocalizedString("Удалить", comment: ""), action: #selector(removeServer),
                        keyEquivalent: "")
        srvMenu.items.forEach { $0.target = self }
        serversTable.menu = srvMenu
        // двойной клик по строке = начать переименование (не полагаемся на
        // «второй клик долетит до текстового поля» — таблицу трясёт опросом)
        serversTable.doubleAction = #selector(serverRowDoubleClicked(_:))
        serversTable.target = self
        serversTable.rowSizeStyle = .small
        let srvScroll = wrapping(serversTable)

        serversStack.orientation = .vertical
        serversStack.alignment = .width
        serversStack.spacing = 8
        serversStack.isHidden = true
        serversStack.translatesAutoresizingMaskIntoConstraints = false
        srvScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        srvScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        srvScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        srvBar.setContentCompressionResistancePriority(.required, for: .vertical)
        srvBar.setContentHuggingPriority(.required, for: .vertical)
        serversStack.addArrangedSubview(srvBar)
        // ---- «Остальной трафик» (режим sel-global) ----
        globalPopup.target = self
        globalPopup.action = #selector(globalPicked(_:))
        globalPopup.controlSize = .small
        globalPopup.font = .systemFont(ofSize: 11)
        globalPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let gTitle = NSTextField(labelWithString: NSLocalizedString("Остальной трафик:", comment: ""))
        gTitle.font = .systemFont(ofSize: 11)
        let gRow = NSStackView(views: [gTitle, globalPopup, NSView()])
        gRow.orientation = .horizontal
        gRow.spacing = 6
        globalHint.font = .systemFont(ofSize: 10)
        globalHint.textColor = .secondaryLabelColor
        globalHint.lineBreakMode = .byWordWrapping
        gRow.setContentCompressionResistancePriority(.required, for: .vertical)
        globalHint.setContentCompressionResistancePriority(.required, for: .vertical)
        // UX хостки 30.11: переключатель «Остальной трафик» — на ГЛАВНОЙ
        // вкладке под таблицей приложений (там смотрят на туннель каждый день;
        // на вкладке серверов он терялся)
        appsStack.addArrangedSubview(gRow)
        appsStack.addArrangedSubview(globalHint)
        // v21: предупреждение о fake-IP роутера — тем же блоком, сразу под
        // подсказкой режима (виден только при срабатывании детектора)
        routerFakeWarning.font = .systemFont(ofSize: 10)
        routerFakeWarning.textColor = .systemOrange
        routerFakeWarning.lineBreakMode = .byWordWrapping
        routerFakeWarning.setContentCompressionResistancePriority(.required, for: .vertical)
        routerFakeWarning.identifier = NSUserInterfaceItemIdentifier("router-fake-warning")
        routerFakeWarning.isHidden = true
        appsStack.addArrangedSubview(routerFakeWarning)
        serversStack.addArrangedSubview(srvScroll)

        // ---- вкладка списков ----
        let addListButton = NSButton(title: NSLocalizedString("＋ Список…", comment: ""), target: self,
                                     action: #selector(addList))
        let editListButton = NSButton(title: NSLocalizedString("✎ Изменить…", comment: ""), target: self,
                                      action: #selector(editSelectedList))
        let delListButton = NSButton(title: NSLocalizedString("−", comment: ""), target: self,
                                     action: #selector(removeSelectedList))
        // LR-18: ⟳ справа, как в баре серверов (spacer → индикатор → кнопка)
        let listsBar = NSStackView(views: [addListButton, editListButton, delListButton,
                                             NSView(), listsIndicator, listsRefreshButton])
        listsBar.orientation = .horizontal
        listsBar.spacing = 8

        for (id, title, width) in [("lon", NSLocalizedString("Вкл", comment: ""), CGFloat(24)),
                                    ("lname", NSLocalizedString("Список", comment: ""), CGFloat(130)),
                                    ("lentries", NSLocalizedString("Записи", comment: ""), CGFloat(140)),
                                    ("lroute", NSLocalizedString("Куда", comment: ""), CGFloat(170))] {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            listsTable.addTableColumn(col)
        }
        listsTable.dataSource = self
        listsTable.delegate = self
        listsTable.rowSizeStyle = .small
        // LR-26: списки тоже переставляются (порядок = приоритет)
        listsTable.registerForDraggedTypes([Self.rowDragType])
        listsTable.draggingDestinationFeedbackStyle = .regular
        listsTable.doubleAction = #selector(editSelectedList)
        listsTable.target = self
        let listMenu = NSMenu()
        listMenu.addItem(withTitle: NSLocalizedString("Изменить", comment: ""), action: #selector(editSelectedList),
                         keyEquivalent: "")
        listMenu.addItem(.separator())
        listMenu.addItem(withTitle: NSLocalizedString("Удалить", comment: ""), action: #selector(removeSelectedList),
                         keyEquivalent: "")
        listMenu.items.forEach { $0.target = self }
        listsTable.menu = listMenu
        let listsScroll = wrapping(listsTable)

        listsStack.orientation = .vertical
        listsStack.alignment = .width
        listsStack.spacing = 8
        listsStack.isHidden = true
        listsStack.translatesAutoresizingMaskIntoConstraints = false
        listsScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        listsScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        listsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        listsBar.setContentCompressionResistancePriority(.required, for: .vertical)
        listsBar.setContentHuggingPriority(.required, for: .vertical)
        listsStack.addArrangedSubview(listsBar)
        listsStack.addArrangedSubview(listsScroll)

        // ---- низ ----
        primaryButton.target = self
        primaryButton.action = #selector(primaryAction)
        primaryButton.bezelStyle = .rounded
        // keyEquivalent="\r" убран: он перехватывал Enter из редактора имени
        // сервера и подключал/отключал сервер при переименовании
        powerButton.target = self
        powerButton.action = #selector(powerOffAction)
        powerButton.contentTintColor = .secondaryLabelColor
        updateButton.target = self
        updateButton.action = #selector(updateDaemonAction)
        updateButton.contentTintColor = .controlAccentColor
        updateButton.isHidden = true

        let bottomBar = NSStackView(views: [updateButton, NSView(), powerButton, primaryButton])
        bottomBar.orientation = .horizontal
        bottomBar.spacing = 8
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        // уведомление об обновлении демона — ПОСЛЕ кнопок: оно появляется
        // редко, окно при этом растягивается (см. showUpdateNotice)
        versionLabel.font = .systemFont(ofSize: 10)
        versionLabel.textColor = .tertiaryLabelColor
        versionLabel.alignment = .right
        versionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let bottomStack = NSStackView(views: [bottomBar, updateNotice, versionLabel])
        bottomStack.orientation = .vertical
        bottomStack.alignment = .width
        bottomStack.spacing = 4

        appsStack.distribution = .fill
        serversStack.distribution = .fill
        listsStack.distribution = .fill
        topBar.setContentCompressionResistancePriority(.required, for: .vertical)
        bottomBar.setContentCompressionResistancePriority(.required, for: .vertical)
        bottomBar.setContentHuggingPriority(.required, for: .vertical)
        bottomStack.setContentCompressionResistancePriority(.required, for: .vertical)

        // Обе вкладки поверх друг друга в одном контейнере — единственный
        // «резиновый» элемент общей вертикальной цепи
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(appsStack)
        container.addSubview(serversStack)
        container.addSubview(listsStack)
        NSLayoutConstraint.activate([
            appsStack.topAnchor.constraint(equalTo: container.topAnchor),
            appsStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            appsStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            appsStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            serversStack.topAnchor.constraint(equalTo: container.topAnchor),
            serversStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            serversStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            serversStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            listsStack.topAnchor.constraint(equalTo: container.topAnchor),
            listsStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            listsStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            listsStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        // ОДИН внешний стек вместо ручной цепочки пинов — нижний бар всегда видим.
        let outer = NSStackView(views: [topBar, container, bottomStack])
        outer.orientation = .vertical
        outer.alignment = .width
        outer.distribution = .fill
        outer.spacing = 8
        outer.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        outer.translatesAutoresizingMaskIntoConstraints = false
        container.setContentHuggingPriority(.defaultLow, for: .vertical)
        container.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        // ГОРИЗОНТАЛЬНЫЙ hugging строк внеш. стека обязан быть НИЖЕ equality
        // (.width alignment, приоритет 75): у NSStackView/NSTableView по оси
        // сжатия хватает, а обычный NSView и вложенные стеки сжимались до
        // intrinsic кнопки-бара и прижимались ВПРАВО — «таблица уехала вправо»
        // из ручного теста 30.11. Словил WindowGeometryTests на широком окне.
        for row in [topBar, container, bottomStack, appsStack, serversStack, listsStack] {
            row.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        }
        // То же на уровень ниже: NSStackView/label по горизонтали hugging 750,
        // а row-width у родителя — приоритет 75. С реальными текстами кнопок
        // bottomStack сжимался до них и уезжал вправо («перекосило экран»,
        // ручной тест 30.11; поймал GlobalRowTests с заполненным Store)
        for child in [bottomBar, updateNotice, versionLabel, appsBar, appsScroll,
                      srvBar, gRow, globalHint, routerFakeWarning, srvScroll, listsBar, listsScroll] {
            child.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        }
        root.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: root.topAnchor),
            outer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            outer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        // REQUIRED-ширина и посадка строк: NSStackView выравнивает их по
        // ширине приоритетом 75, и при длинном статусе строка «выпирала»
        // за правый inset — кнопки прилипали к краю окна (ручной тест 30.11;
        // NarrowWindowTests). Теперь за шириной ряда обязан успеть обжаться
        // статус (у него сопротивление сжатию низкое — уходит в «…»)
        for row in [topBar, container, bottomStack] {
            row.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -24).isActive = true
            row.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: 12).isActive = true
        }
        view = root
    }

    private func wrapping(_ table: NSTableView) -> NSScrollView {
        let s = NSScrollView()
        s.documentView = table
        s.hasVerticalScroller = true
        s.borderType = .bezelBorder
        // таблица — единственный «резиновый» элемент: при нехватке высоты
        // сжимается она, а не нижняя панель с кнопками (иначе панель уезжала
        // за край окна и кнопки «исчезали»)
        s.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        s.setContentHuggingPriority(.defaultLow, for: .vertical)
        return s
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        // подписка на пуш демона (идемпотентна): все изменения состояния
        // прилетают в applyStatus сами; + один pull при появлении окна —
        // страховка для демона без пуша и на случай разрыва XPC
        DaemonClient.shared.onState = { [weak self] s in self?.applyStatus(s) }
        // заголовок кнопки — по факту диска ДО первого статуса: на чистой
        // машине статуса нет и applyStatus(nil) молча выходит, а кнопка
        // оставалась дефолтной «Запустить» вместо «Установить демон…»
        updateControls()
        refreshStatus()
        // layout-нудж (ручной тест 30.11: «таблица уехала вправо, лечится
        // ресайзом»): кадр окна приходит из autosave, а showUpdateNotice
        // двигает его вручную — AppKit иногда оставляет подвью в старых
        // фреймах. Программный эквивалент ручного ресайза — полный pass
        view.window?.contentView?.layoutSubtreeIfNeeded()
        // heartbeat-сверка (залипание «запечатано» при потерянном пуше):
        // тот же immutable-снимок каждые 5 с, пока окно видимо. Ожидание
        // команды (pollTimer) важнее — он сам дёргает applyStatus на тик
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.pollTimer == nil else { return }
            DaemonClient.shared.status(from: "heartbeat") { [weak self] s in self?.applyStatus(s) }
        }
    }

    public override func viewWillDisappear() {
        super.viewWillDisappear()
        stopPoll()
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    // MARK: - событийный refresh (см. свойства выше)

    private func configureRefresh(_ b: NSButton) {
        b.title = ""
        b.bezelStyle = .texturedRounded
        b.imagePosition = .imageOnly
        // −10% по живому замечанию на 1.1.11: 15pt выглядело крупно в баре
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        b.image = NSImage(systemSymbolName: "arrow.clockwise",
                          accessibilityDescription: NSLocalizedString("Обновить статус", comment: ""))?
            .withSymbolConfiguration(cfg)
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = NSLocalizedString("Обновить статус", comment: "")
        b.target = self
        b.action = #selector(manualRefresh)
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
    }

    private func controls() -> [NSControl] {
        [primaryButton, powerButton, updateButton] + refreshButtons
    }

    /// ручной refresh: крутилка на время запроса, один снимок статуса
    @objc private func manualRefresh() {
        refreshIndicators.forEach { $0.startAnimation(nil) }
        refreshButtons.forEach { $0.isEnabled = false }
        DaemonClient.shared.status(from: "manual") { [weak self] s in
            guard let self else { return }
            self.applyStatus(s)
            self.reloadAppsIfNeeded(force: true)    // ручной ⟳ — рисуй заново всё
            self.reloadServersIfNeeded(force: true)
            self.reloadListsIfNeeded(force: true)
            guard self.pollTimer == nil else { return }   // параллельно идёт ожидание
            self.refreshIndicators.forEach { $0.stopAnimation(nil) }
            self.refreshButtons.forEach { $0.isEnabled = true }
        }
    }

    /// после команды — опрос 1 Гц ДО ПОЯВЛЕНИЯ ожидаемого состояния (🟢 или
    /// «защита»), максимум `timeout` сек. Ждём именно зелёного, а не «любого
    /// изменения»: промежуточный снимок показывает красный, которого быть не должно.
    /// internal — тесты входят в НАСТОЯЩИЙ pending (LR-33: честность строк
    /// в окне переключения проверяется на production-механизме ожидания)
    internal func startPoll(serverIDs: Set<String>, timeout: TimeInterval,
                            check: @escaping (DaemonState?) -> Bool) {
        pending = true
        pendingServerIDs = serverIDs
        pendingCheck = check
        pendingTimeout = timeout
        pollDeadline = Date().addingTimeInterval(timeout)
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.pollTick()
        }
        refreshIndicators.forEach { $0.startAnimation(nil) }
        controls().forEach { $0.isEnabled = false }
        reloadServersIfNeeded(force: true)   // точки → спиннеры
        updateControls()                       // статус: «поднимаю…», не красный
    }

    private func pollTick() {
        guard pollTimer != nil else { return }
        DaemonClient.shared.status(from: "settle") { [weak self] s in
            guard let self, self.pollTimer != nil else { return }
            self.applyStatus(s)   // expectation проверится внутри applyStatus
            if let d = self.pollDeadline, Date() >= d {
                self.stopPoll()
                // демон молчит ≠ эндпоинт битый: не врать пользователю
                self.flashStatus(self.status == nil
                    ? String(format: NSLocalizedString("демон не отвечает за %1$d с — «⟳ Обновить демон»", comment: ""), Int(self.pendingTimeout))
                    : String(format: NSLocalizedString("не поднялось за %1$d с — проверь эндпоинт/ключ", comment: ""), Int(self.pendingTimeout)))
            }
        }
    }

    /// ожидание команды проверяется на КАЖДОМ снимке — и из пуша, и из pull:
    /// демон сообщил целевое состояние — стоп immediately, не дожидаясь тика
    private func evaluatePending() {
        guard pollTimer != nil, pendingCheck?(status) == true else { return }
        stopPoll()
    }

    internal func stopPoll() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollDeadline = nil
        pendingCheck = nil
        pendingServerIDs = []
        pending = false
        refreshIndicators.forEach { $0.stopAnimation(nil) }
        refreshButtons.forEach { $0.isEnabled = true }
        reloadServersIfNeeded(force: true)   // спиннеры → реальные точки
        updateControls()
        // LR-33: конец ожидания — само по себе изменение состояния: подсказку
        // перерисовать немедленно, ⏳ не должен переживать свой pending
        globalSig = ""
        refreshGlobalRow(force: true)
    }

    // ожидаемые состояния

    /// 🟢: туннель поднят и ВСЕ включённые серверы live (urltest выбрал working)
    private func connectedExpectation(_ s: DaemonState?) -> Bool {
        guard let s, s.mode == .running, s.tunUp else { return false }
        let on = store.servers.filter(\.enabled).map(\.id)
        guard !on.isEmpty else { return true }
        return on.allSatisfy { id in s.server(id)?.phase == .up }
    }

    /// «защита»: ни один сервер не live (туннель-тюрьма допустим)
    private func stoppedExpectation(_ s: DaemonState?) -> Bool {
        guard let s else { return false }
        let on = store.servers.filter(\.enabled).map(\.id)
        if !on.isEmpty { return false }
        return !s.servers.contains { $0.alive == true }
    }

    @objc private func switchTab() {
        // порядок сегментов LR-22: 0=приложения, 1=списки, 2=серверы
        let tab = segment.selectedSegment
        appsStack.isHidden = tab != 0
        listsStack.isHidden = tab != 1
        serversStack.isHidden = tab != 2
        [appsTable, listsTable, serversTable][tab].reloadData()
    }

    // MARK: - статус

    public func refreshStatus() {
        DaemonClient.shared.status(from: "refresh") { [weak self] s in
            self?.applyStatus(s)
        }
    }

    /// Вспышка поверх строки статуса: текст+тон до дедлайна (LR-33).
    private struct StatusFlash { let text: String; let tone: GlobalHintTone; let until: Date }
    private var statusFlash: StatusFlash?
    /// последняя «снятковая» строка — вернуть её после смерти вспышки
    private var statusBaseLine: String?

    static func color(for tone: GlobalHintTone) -> NSColor {
        switch tone {
        case .neutral: return .secondaryLabelColor
        case .warning: return .systemOrange
        case .danger:  return .systemRed
        }
    }

    /// Временное сообщение в статусной строке (например, про сбой).
    /// ТОН задаёт цвет: danger — авария, warning/neutral — штатные подсказки
    /// (красный «переключаю…» врал при каждом нормальном переключении, LR-33).
    /// Вспышка переживает следующие снимки — перекрывает их целиком, досрочно
    /// текст больше не затирается (наследие F-10: ошибка обязана быть видна),
    /// но и НЕ переживает дедлайн: applyStatus перекрашивает строку сам,
    /// цвет — часть строки (4-секундный фантомный красный с видео 02.12).
    /// internal (не private) — тесты гоняют ровно production-путь вспышки (LR-33)
    internal func flashStatus(_ text: String, tone: GlobalHintTone = .danger,
                              duration: TimeInterval = 4) {
        let until = Date().addingTimeInterval(duration)
        guard Date() < until else { return }   // просроченная вспышка не красит
        statusFlash = StatusFlash(text: text, tone: tone, until: until)
        statusLabel.stringValue = text
        statusLabel.textColor = Self.color(for: tone)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.statusFlash?.until == until else { return }
            self.statusFlash = nil
            if let base = self.statusBaseLine { self.statusLabel.stringValue = base }
            self.statusLabel.textColor = self.daemonOffline ? .systemOrange : .secondaryLabelColor
        }
    }

    /// internal (не private) — тесты гоняют ровно production-путь доставки снимка
    func applyStatus(_ s: DaemonState?) {
        guard let s else {
            // offline: XPC-дедлайн сработал — показать это и разблокировать
            // управление (демон в launchd есть, а не отвечает = завис)
            if DaemonClient.shared.daemonInstalled(), !daemonOffline {
                daemonOffline = true
                // v21: ворнинг детектора — собственность снимка; без демона
                // он неактуален (вчерашняя «ложь роутера» может быть правдой)
                routerFakeWarning.isHidden = true
                // B-1 (аудит 05.12): раньше здесь ставили офлайн-текст, а
                // updateControls() мгновенно перерисовывал его из СТАРОГО
                // снимка («🟢 live» при зависшем демоне) и сбрасывал цвет.
                // Теперь текст и цвет — собственность updateControls по флагу
                updateControls()
                onStatusUpdate?(statusLabel.stringValue, trayConnected, nil)
            }
            return
        }
        if daemonOffline {
            daemonOffline = false
            statusLabel.textColor = .secondaryLabelColor
        }
        // защита от переупорядочивания: старый generation игнорируем, НО только
        // в пределах одного экземпляра демона — после рестарта счётчик с нуля,
        // bootID другой, снимок признаём (иначе GUI залип на вечном «…»)
        if let cur = status, s.bootID == cur.bootID,
           s.generation != 0, s.generation < cur.generation { return }
        status = s
        evaluatePending()
        // не трогать таблицы/выделение во время переименования — ярлыки можно
        let editing = view.window?.firstResponder is NSText
        // зеркало с демона: он хозяин servers.json (после ⟳-установки там
        // может быть enabled=false) — признаём его состояние, не споря
        if !syncing {
            var mirrored = false
            for ds in s.servers where ds.enabled != (store.servers.first { $0.id == ds.id }?.enabled ?? false) {
                if store.servers.contains(where: { $0.id == ds.id }) {
                    store.setServerEnabled(ds.id, ds.enabled)
                    mirrored = true
                }
            }
            if mirrored { serversSig = "" }   // зеркало → точки серверов тоже перерисуем
        }
        // зеркало глобального выбора: демон хозяин (отказ «сервера нет» / выбор
        // из другого экземпляра GUI должны отражаться у нас, а не залипать)
        if !syncing, s.globalChoice != store.globalChoice {
            store.setGlobalChoice(s.globalChoice)
        }
        maybeInitialSync()   // первый снимок ⟹ один полный sync GUI → демон
        if !editing { reloadServersIfNeeded() }
        if !editing { reloadAppsIfNeeded() }   // бейджи «Трафик» без этого залипали
        if !editing { reloadListsIfNeeded() }
        refreshGlobalRow()
        updateControls()
        // трей показывает ровно то же, что в правом верхнем угла окна —
        // один источник текста на оба UI, никаких расхождений; LR-37 — и один
        // источник СОСТОЯНИЯ: снимок едет в колбэке, вторичный pull не нужен
        onStatusUpdate?(statusLabel.stringValue, trayConnected, s)
    }

    /// перезагрузка таблицы приложений только при РЕАЛЬНОМ изменении видимого
    /// (селектор приложения, прямые/туннельные сокеты, набор включённых серверов):
    /// ячейки NSTableView живут до reloadData — без этого «7 direct» висело
    /// часами, хотя демон уже видел tun
    private var appsSig = ""
    private func reloadAppsIfNeeded(force: Bool = false) {
        if view.window?.firstResponder is NSText { return }   // не мешать вводу
        let sig = store.apps.enumerated().map { (i, a) in
            let r = status?.appRoutes.first { $0.selector == ConfigBuilder.selectorTag(appIndex: i) }
            return "\(a.name)|\(a.serverID)|\(a.processTree)|"
                + store.servers.filter(\.enabled).map(\.id).joined(separator: ",")
                + "|\(r?.actual ?? "")·\(r?.carrying == true ? 1 : 0)"
                + "·\(r?.directConns ?? -1)/\(r?.tunConns ?? -1)"
        }.joined(separator: ";")
        if force || sig != appsSig {
            appsSig = sig
            appsTable.reloadData()
        }
    }

    /// перезагрузка таблицы серверов только при РЕАЛЬНОМ изменении — reloadData
    /// на каждом опросе сбрасывал выделение строки и закрывал редактор имени
    private var serversSig = ""
    private func reloadServersIfNeeded(force: Bool = false) {
        if view.window?.firstResponder is NSText { return }   // редактируют имя
        let sig = store.servers.map { s in
            let phase = status?.server(s.id)?.phase.rawValue ?? "?"
            return "\(s.id)|\(s.name)|\(s.enabled)|\(phase)|"
                + (pendingServerIDs.contains(s.id) ? "spin" : "")
        }.joined(separator: ";")
        if force || sig != serversSig {
            serversSig = sig
            serversTable.reloadData()
        }
    }

    /// списки — та же дисциплина: reloadData только при реальном изменении
    /// (имена/маршрут из снимка/состав серверов для подписей попапа)
    private var listsSig = ""
    private func reloadListsIfNeeded(force: Bool = false) {
        if view.window?.firstResponder is NSText { return }
        let sig = store.lists.enumerated().map { (i, l) in
            let r = status?.listRoutes.first {
                $0.selector == ConfigBuilder.listSelectorTag(listIndex: i)
            }
            return "\(l.name)|\(l.domains.count)/\(l.cidrs.count)|\(l.serverID)"
                + "|\(r?.desired ?? "")·\(r?.actual ?? "")·\(r?.carrying == true ? 1 : 0)"
        }.joined(separator: ";")
            + "||" + store.servers.map { "\($0.id):\($0.name):\($0.enabled)" }
                .joined(separator: ",")
        if force || sig != listsSig {
            listsSig = sig
            listsTable.reloadData()
        }
    }

    // MARK: - трей

    public var trayConnected: Bool {
        guard let status, status.mode == .running, status.tunUp else { return false }
        if status.appRoutes.isEmpty { return status.servers.contains { $0.alive == true } }
        return status.anyCarrying
    }

    public func trayConnect() {
        if !DaemonClient.shared.daemonInstalled() {
            DaemonClient.shared.installDaemon { [weak self] ok, msg in
                guard let self else { return }
                if ok {
                    self.push(mode: .running)
                } else {
                    self.warnIfNeeded(ok, msg)
                    self.updateControls()
                }
            }
            return
        }
        if status?.mode == .off {
            push(mode: .running)
            return
        }
        // включить серверы, к которым привязаны приложения (как основная кнопка)
        var on = store.servers.filter { srv in store.apps.contains { $0.serverID == srv.id } }
        if on.isEmpty, let first = store.servers.first { on = [first] }
        for s in on { store.setServerEnabled(s.id, true) }
        push(mode: .running)
    }

    public func trayDisconnect() {
        // 0 включённых серверов = тюрьма: защита остаётся, туннеля нет
        for s in store.servers where s.enabled {
            store.setServerEnabled(s.id, false)
        }
        push(mode: .running)
    }

    private func serverStatus(_ id: String) -> ServerState? {
        status?.server(id)
    }

    /// Лампочка статусной строки — агрегат фаз ВКЛЮЧЁННЫХ серверов снимка.
    /// Одна модель с точкой в строке туннеля (`dotColor`): красная — если хоть
    /// один включённый сервер мёртв, жёлтая — кто-то ещё прогревается,
    /// зелёная — все live, серая — снимка нет или включённых серверов нет
    /// (знаем не всё). Раньше строка собиралась с литералом 🟢 и врала
    /// «зелёным» при 0/1 — живой случай 21.12: туннель лежал, точка рядом с
    /// ним была красной, а шапка и трей показывали зелёную лампочку.
    static func statusLamp(_ s: DaemonState?) -> String {
        guard let s else { return "⚪" }
        let enabled = s.servers.filter(\.enabled)
        guard !enabled.isEmpty else { return "⚪" }
        if enabled.contains(where: { $0.phase == .down }) { return "🔴" }
        if enabled.contains(where: { $0.phase == .starting }) { return "🟡" }
        if enabled.allSatisfy({ $0.phase == .up }) { return "🟢" }
        return "⚪"
    }

    /// цвет индикатора берётся строго из фазы демона (одна модель на все UI)
    private func dotColor(_ id: String) -> NSColor {
        switch serverStatus(id)?.phase ?? .off {
        case .off:     return .systemGray
        case .starting: return .systemYellow
        case .up:      return .systemGreen
        case .down:    return .systemRed
        }
    }

    /// Подсказка главной кнопки. Есть только у «Закрыть туннели»: в остальных
    /// состояниях заголовок другой, чужая подсказка вводила бы в заблуждение.
    /// Свойство меняем только при смене текста: updateControls вызывается на
    /// каждый снимок демона, а пересоздание подсказки на лету сбивало бы её показ.
    private func setPrimaryToolTip(_ tip: String?) {
        if primaryButton.toolTip != tip { primaryButton.toolTip = tip }
    }

    func updateControls() {   // internal — см. daemonOffline (B-1)
        // единая точка включения/выключения управляющих элементов: раньше
        // startPoll глушил primaryButton/powerButton/updateButton, а stopPoll
        // возвращал только ⟳ — после любой команды кнопки оставались мёртвыми
        let interactive = !pending && !syncing
        primaryButton.isEnabled = interactive
        powerButton.isEnabled = interactive
        updateButton.isEnabled = interactive
        refreshButtons.forEach { $0.isEnabled = !pending }
        // «не установлен» — только когда и бинаря нет, и снимок ни одного
        // ответа не давал: приехавший снимок доказывает живой демон лучше
        // проверки пути (в тестах LR-23 демон объявлен мёртвым по файлу, а
        // applyStatus с lastError обязан оставаться видимым — F-10)
        guard DaemonClient.shared.daemonInstalled() || status != nil else {
            primaryButton.title = NSLocalizedString("Установить демон…", comment: "")
            setPrimaryToolTip(nil)
            statusLabel.stringValue = NSLocalizedString("демон не установлен (нужен пароль один раз)", comment: "")
            versionLabel.stringValue = String(format: NSLocalizedString("app %1$@ · демон —", comment: ""), DaemonClient.shared.appVersion)
            powerButton.isHidden = true
            showUpdateNotice(stale: false, offline: false)
            return
        }
        powerButton.isHidden = false
        let stale = DaemonClient.shared.daemonNeedsUpdate(reportedVersion: status?.daemonVersion,
                                                          reportedProto: status?.proto)
        let demoV = status?.daemonVersion.isEmpty == false ? status!.daemonVersion : "?"
        versionLabel.stringValue = String(format: NSLocalizedString("app %1$@ · демон %2$@", comment: ""),
                                          DaemonClient.shared.appVersion, demoV)
            + (stale ? String(format: NSLocalizedString(" (нужен ≥ %1$@)", comment: ""), minDaemonVersion) : "")
        // демон молчит (завис): кнопка обязательна — installDaemon(force) делает
        // bootout+bootstrap, это единственная починка висящего сервиса;
        // скрыть её «потому что бинарь свежий» = оставить пользователя один на один
        let offline = daemonOffline || status == nil
        updateButton.isHidden = !(stale || offline)
        updateButton.title = offline && !stale
            ? NSLocalizedString("⟳ Перезапустить демон", comment: "")
            : NSLocalizedString("⟳ Обновить демон", comment: "")
        let enabledCount = status?.enabledCount ?? store.servers.filter(\.enabled).count
        let aliveCount = status?.upCount ?? 0
        let appsCount = status.map { $0.appRoutes.isEmpty ? store.apps.count : $0.appRoutes.count } ?? store.apps.count
        // при выключенном ядре «выключать» нечего — прячем экстренную кнопку
        if status?.mode == .off { powerButton.isHidden = true }
        switch status?.mode ?? .running {
        case .running:
            if enabledCount > 0 {
                primaryButton.title = NSLocalizedString("Закрыть туннели", comment: "")
                setPrimaryToolTip(NSLocalizedString("Туннели выключатся, защита останется: закреплённые приложения останутся без сети. Остальной трафик пойдёт напрямую, а если на вкладке «Туннели» для него выбран сервер — замрёт.", comment: ""))
                // ждём 🟢 — не красим промежуточное «ещё не live»
                if pending {
                    // LR-33: глобальное переключение (серверов не ждём) — это
                    // «переключаю», а не «поднимаю» (кадры 63–91 видео 02.12)
                    let verb = pendingServerIDs.isEmpty
                        ? NSLocalizedString("переключаю", comment: "")
                        : NSLocalizedString("поднимаю", comment: "")
                    statusLabel.stringValue = String(format: NSLocalizedString("⏳ %1$@: %2$d/%3$d live · tun %4$@", comment: ""), verb, aliveCount, enabledCount, status?.tunUp == true ? "✓" : "…")
                } else {
                    let carrying = (status?.appRoutes.isEmpty == false) ? (status?.carryingCount ?? 0) : aliveCount
                    statusLabel.stringValue = String(format: NSLocalizedString("%1$@ %2$d/%3$d серверов live · %4$d/%5$d приложений в туннеле · tun %6$@", comment: ""), Self.statusLamp(status), aliveCount, enabledCount, carrying, appsCount, status?.tunUp == true ? "✓" : "✗") + (status?.sealed == true ? NSLocalizedString(" · ЗАПЕЧАТАНО", comment: "") : "")
                }
            } else {
                primaryButton.title = store.servers.isEmpty
                    ? NSLocalizedString("Добавь сервер", comment: "")
                    : NSLocalizedString("Включить туннели", comment: "")
                setPrimaryToolTip(nil)
                let globalWord = (status?.globalChoice ?? "direct") != "direct"
                    ? NSLocalizedString("остальное молчит", comment: "")
                    : NSLocalizedString("остальное напрямую", comment: "")
                statusLabel.stringValue = String(format: NSLocalizedString("🔒 защита · %1$d приложений block · %2$@ · tun %3$@", comment: ""), appsCount, globalWord, status?.tunUp == true ? "✓" : "…")
            }
        case .off:
            primaryButton.title = NSLocalizedString("Включить защиту (запустить ядро)", comment: "")
            setPrimaryToolTip(nil)
            statusLabel.stringValue = NSLocalizedString("⛔ ядро выключено — ЗАЩИТЫ НЕТ", comment: "")
        }
        if daemonOffline {
            // B-1 (аудит 05.12): при зависшем демоне старый снимок неотличим
            // от живого — статусная строка принадлежит офлайн-флагу,
            // содержимое протухшего статуса не показываем
            statusLabel.stringValue = NSLocalizedString("демон не отвечает", comment: "")
        }
        // глобальный режим в статусной строке: «молчит WAN» обязан быть виден
        // без захода на вкладку «Туннели» (тюрьма — текст выше уже учитывает)
        if !daemonOffline, let st = status, st.mode == .running, st.globalChoice != "direct" {
            switch st.globalActual {
            case "block": statusLabel.stringValue += NSLocalizedString(" · ⚠ остальное молчит (сервер недоступен)", comment: "")
            case "":      statusLabel.stringValue += NSLocalizedString(" · остальное: ждём туннель…", comment: "")
            case "direct":
                // LR-33: раньше "direct" ловила default-ветка и шапка клялась
                // «через туннель» ровно в тот момент, когда рядом стоял красный
                // «фактически напрямую» (кадры 62–91)
                statusLabel.stringValue += pending
                    ? NSLocalizedString(" · ⏳ остальное: ещё напрямую", comment: "")
                    : NSLocalizedString(" · ⚠ остальное: напрямую — выбор не применён", comment: "")
            default:      statusLabel.stringValue += NSLocalizedString(" · остальное через туннель", comment: "")
            }
        }
        if !daemonOffline, let err = status?.lastError, !err.isEmpty {
            // полный текст — в тултип: строка усекается, ошибку обязан быть видно целиком
            statusLabel.toolTip = err
            if status?.mode != .running {
                statusLabel.stringValue = err
            } else {
                // F-10 (раунд 2): отложенный apply (коалесинг) может фейлиться
                // уже после «ok» — при running ошибка дописывается в строку,
                // иначе GUI рапортует тихое «всё хорошо» при мёртвом применении
                let short = err.count > 60 ? String(err.prefix(57)) + "…" : err
                statusLabel.stringValue += NSLocalizedString(" · ⚠ ", comment: "") + short
            }
        } else {
            statusLabel.toolTip = nil
        }
        // LR-33: цвет — часть строки. Активная вспышка перекрывает снимок
        // и текстом, и тоном; без неё ЛЮБОЙ снимок рисуется нейтрально —
        // раньше applyStatus менял текст, но не цвет, и 4-секундный красный
        // flash переживал здоровые снимки («авария» при штатном переключении,
        // кадры 62–201 видео 02.12).
        statusBaseLine = statusLabel.stringValue
        if let f = statusFlash, Date() < f.until {
            statusLabel.stringValue = f.text
            statusLabel.textColor = Self.color(for: f.tone)
        } else {
            statusFlash = nil
            statusLabel.textColor = daemonOffline ? .systemOrange : .secondaryLabelColor
        }
        showUpdateNotice(stale: stale, offline: offline)
    }

    /// read-only швы теста B-1: статусная строка после перерисовки
    var statusTextForTests: String { statusLabel.stringValue }
    var statusTextColorForTests: NSColor? { statusLabel.textColor }

    /// уведомление об обновлении/офлайне демона — строка ПОД кнопками:
    /// в заголовке длинный текст переносился на две строки и ломал layout;
    /// при появлении/исчезновении окно растягивается/сжимается на её высоту
    private func showUpdateNotice(stale: Bool, offline: Bool) {
        let text: String = offline
            ? NSLocalizedString("⟳ демон не отвечает — нажмите, чтобы перезапустить", comment: "")
            : (stale ? NSLocalizedString("⟳ демон устарел — нажмите, чтобы обновить", comment: "") : "")
        updateNotice.stringValue = text
        let show = !text.isEmpty
        updateNotice.isHidden = !show
        guard show != noticeShown, let w = view.window else { return }
        noticeShown = show
        var f = w.frame
        let d: CGFloat = 18
        if show { f.origin.y -= d; f.size.height += d }
        else if f.size.height > 300 { f.origin.y += d; f.size.height -= d }
        w.setFrame(f, display: true, animate: true)
        // ручной сдвиг кадра без этого leaves подвью в старых фреймах —
        // «таблица уезжала вправо» после появления баннера (ручной тест 30.11)
        w.contentView?.layoutSubtreeIfNeeded()
    }

    // MARK: - действия

    @objc private func primaryAction() {
        if !DaemonClient.shared.daemonInstalled() {
            // U-9 (аудит 05.12): повторные клики плодили параллельные
            // osascript-установки и admin-промпты — глушим до ответа
            // (installDaemon completion и так зовёт updateControls)
            controls().forEach { $0.isEnabled = false }
            DaemonClient.shared.installDaemon { [weak self] ok, msg in
                self?.warnIfNeeded(ok, msg)
                self?.updateControls()
                if ok { self?.push(mode: .running) }
            }
            return
        }
        switch status?.mode ?? .running {
        case .off:
            push(mode: .running)
        case .running:
            guard !store.servers.isEmpty else { addServer(); return }
            if store.servers.contains(where: \.enabled) {
                for s in store.servers where s.enabled { store.setServerEnabled(s.id, false) }
                push(mode: .running)        // 0 серверов = тюрьма
            } else {
                // включаем НЕ «первый попавшийся», а все серверы, к которым
                // привязаны приложения из списка (несколько — если несколько);
                // привязок нет — первый сервер как fallback
                var on = store.servers.filter { srv in
                    store.apps.contains { $0.serverID == srv.id }
                }
                if on.isEmpty, let first = store.servers.first { on = [first] }
                for s in on { store.setServerEnabled(s.id, true) }
                push(mode: .running)
            }
        }
    }

    @objc private func updateDaemonAction() {
        updateButton.isEnabled = false
        DaemonClient.shared.installDaemon(force: true) { [weak self] ok, msg in
            self?.updateControls()   // U-9: честное восстановление по состоянию
            self?.warnIfNeeded(ok, msg)
            // демон после install пересевил состояние — возвращаем его к тому,
            // что показано в GUI. syncNow (а не push с угаданным режимом):
            // сначала честный pull — угаданный .running поднимал ядро из off
            // (F-2, ревью 30.11)
            if ok { self?.syncNow() } else { self?.refreshStatus() }
        }
    }

    @objc private func powerOffAction() {
        let a = NSAlert()
        a.messageText = NSLocalizedString("Полностью выключить ядро?", comment: "")
        a.informativeText = NSLocalizedString("ЗАЩИТЫ НЕ БУДЕТ: приложения из списка смогут в интернет напрямую.\nДля обычной остановки открой вкладку «Туннели» и выключи серверы.", comment: "")
        a.addButton(withTitle: NSLocalizedString("Выключить", comment: ""))
        a.addButton(withTitle: NSLocalizedString("Отмена", comment: ""))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        primaryButton.isEnabled = false
        DaemonClient.shared.powerOff { [weak self] ok, msg in
            self?.primaryButton.isEnabled = true
            self?.warnIfNeeded(ok, msg)
            if ok {
                self?.startPoll(serverIDs: [], timeout: 8) { $0?.mode == .off }
            } else {
                self?.refreshStatus()
            }
        }
    }

    private func push(mode: TunnelMode) {
        syncing = true
        // U-19 (аудит 05.12): раньше глушился только primary — power/update
        // оставались кликабельны весь полёт sync (два конкурентных root-пути)
        updateControls()
        DaemonClient.shared.sync(servers: store.servers, apps: store.apps,
                                 lists: store.lists, mode: mode) {
            [weak self] ok, msg in
            guard let self else { return }
            self.syncing = false
            self.warnIfNeeded(ok, msg)
            // F-05 (ревью прогон №14): демон отверг битый JSON приложений/
            // списков, но применяет СТАРЫЕ и отвечает ok=true — модалка не
            // открывается (это не отказ), но молчать нельзя: короткая
            // оранжевая вспышка в статусную строку (паттерн ниже по файлу)
            if ok, msg.contains("не обновлены") {
                self.flashStatus(msg, tone: .warning, duration: 6)
            }
            // U-15 (аудит 05.12): голый reloadData обходил гейт «идёт
            // редактирование» — inline-rename умирало на середине
            self.reloadServersIfNeeded(force: true)
            guard ok else {
                self.primaryButton.isEnabled = true
                self.refreshStatus()
                return
            }
            // ждём ЦЕЛЕВОГО состояния, а не «любого»
            switch mode {
            case .off:
                self.startPoll(serverIDs: [], timeout: 8) { $0?.mode == .off }
            case .running:
                let on = Set(self.store.servers.filter(\.enabled).map(\.id))
                if on.isEmpty {   // тюрьма: туннель есть, живых нет
                    self.startPoll(serverIDs: [], timeout: 8,
                                   check: { self.stoppedExpectation($0) })
                } else {
                    self.startPoll(serverIDs: on, timeout: 10,
                                   check: { self.connectedExpectation($0) })
                }
            }
        }
    }

    /// Инцидент 30.11: перезапуск GUI не высылал демону полную синхронизацию —
    /// демон жил старым servers.json, ядро — старым (иногда отвергнутым)
    /// конфигом, а UI показывал выборы пользователя. Первый же снимок демона
    /// обязан ровно один раз столкнуть демона с состоянием GUI. Вызываем ПОСЛЕ
    /// зеркалирования enabled/выборов из снимка — иначе отравили бы демона
    /// устаревшими флагами (серверы, включённые автоподключением на boot).
    private var initialSyncDone = false
    private func maybeInitialSync() {
        guard !initialSyncDone, status != nil, daemonPresent() else { return }
        initialSyncDone = true
        if let initialSyncAction { initialSyncAction() } else { syncNow() }
    }

    /// мгновенная картинка из store (не ждём RTT до демона),
    /// затем честная синхронизация с демоном
    private func syncNow() {
        // НЕ пропускаем правки при mode == .off: демон обязан записать
        // серверы/приложения в свои файлы, иначе его apps.json протухает
        // и после «Запустить» приложение окажется без правила (direct-дыра).
        // При .off демон просто сохранит — ядро поднимать не станет.
        guard DaemonClient.shared.daemonInstalled() else { return }
        syncing = true
        // F-7 (ревью 28.11): mode НЕ угадываем: при status == nil (снимок ещё
        // не пришёл) дефолт .running тихо поднимал ядро off→running без клика.
        // Нет снимка — сначала дешёвый pull, пуш только с настоящим mode.
        let doPush: (TunnelMode) -> Void = { [weak self] mode in
            DaemonClient.shared.sync(servers: self?.store.servers ?? [],
                                     apps: self?.store.apps ?? [],
                                     lists: self?.store.lists ?? [],
                                     mode: mode) { [weak self] ok, msg in
                self?.syncing = false
                // правка списка, не доехавшая до демона, — это дыра в защите:
                // молча глотать ошибку нельзя, пользователь решит что «применилось»
                if !ok { self?.warnIfNeeded(ok, msg) }
                else if msg.contains("не обновлены") {
                    // F-05 (прогон №14): тот же частичный отказ, что в push()
                    self?.flashStatus(msg, tone: .warning, duration: 6)
                }
                self?.refreshStatus()
            }
        }
        if let m = status?.mode {
            doPush(m)
        } else {
            DaemonClient.shared.status(from: "sync") { snap in
                doPush(snap?.mode ?? .off)   // демон молчит → ничего не поднимаем
            }
        }
    }

    private func warnIfNeeded(_ ok: Bool, _ msg: String) {
        if !ok { warn(NSLocalizedString("Не удалось", comment: ""), msg) }
    }

    private func warn(_ title: String, _ info: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.runModal()
    }

    // MARK: - приложения

    @objc private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { addAppURL(url) }
    }

    @objc private func addCLI() {
        // свой пикер: поле с autocomplete по $PATH — вместо file-панели
        AddCLIPicker.present { [weak self] picked in
            guard let self, let picked else { return }
            self.store.addApp(AppRule(name: picked.name, path: picked.path,
                                      includeChildren: false, isCLI: true,
                                      enabled: false))   // новое правило выключено: сначала настройка, потом трафик
            self.appsTable.reloadData()
            self.syncNow()   // без этого CLI-приложение жило только в GUI и ходил direct
        }
    }

    @objc private func removeSelected() {
        let row = appsTable.selectedRow
        guard row >= 0 else { return }
        store.removeApp(at: row)
        appsTable.reloadData()
        syncNow()
    }

    /// удаление из контекстного меню: кликабельная строка важнее выделения
    @objc private func removeAppMenuAction() {
        let row = appsTable.clickedRow >= 0 ? appsTable.clickedRow : appsTable.selectedRow
        guard store.apps.indices.contains(row) else { return }
        store.removeApp(at: row)
        appsTable.reloadData()
        syncNow()
    }

    /// LR-43: двойной клик / пункт меню — открыть диалог «что матчит ядро».
    /// Строка могла уехать при открытом диалоге (он non-modal) — вставляем по
    /// path, не найдя — молча бросаем (как редактор списков по имени).
    @objc private func editAppMatcher() {
        let row = appsTable.clickedRow >= 0 ? appsTable.clickedRow : appsTable.selectedRow
        guard store.apps.indices.contains(row) else { return }
        let editing = store.apps[row]
        AppMatcherEditor.present(initial: editing) { [weak self] rule in
            guard let self, let rule else { return }
            if let i = self.store.apps.firstIndex(where: { $0.path == editing.path }) {
                self.store.replaceApp(at: i, rule)
                self.appsTable.reloadData()
                self.syncNow()
            }
        }
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(removeAppMenuAction):
            return appsTable.clickedRow >= 0 || appsTable.selectedRow >= 0
        case #selector(editAppMatcher):
            let r = appsTable.clickedRow >= 0 ? appsTable.clickedRow : appsTable.selectedRow
            return store.apps.indices.contains(r)
        case #selector(editSelectedList), #selector(removeSelectedList):
            let r = listsTable.clickedRow >= 0 ? listsTable.clickedRow : listsTable.selectedRow
            return store.lists.indices.contains(r)
        default:
            return true
        }
    }

    @discardableResult
    private func addAppURL(_ url: URL, sync: Bool = true) -> Bool {
        let infoPlist = url.appendingPathComponent("Contents/Info.plist")
        if FileManager.default.fileExists(atPath: infoPlist.path),
           let info = NSDictionary(contentsOf: infoPlist),
           let exe = info["CFBundleExecutable"] as? String {
            let name = (info["CFBundleName"] as? String) ?? url.deletingPathExtension().lastPathComponent
            store.addApp(AppRule(name: name,
                                  path: url.appendingPathComponent("Contents/MacOS/\(exe)").path,
                                  bundlePath: url.path,
                                  processTree: true,   // GUI по умолчанию «дерево» вкл (план ⑨)
                                  enabled: false))    // новое правило выключено: сначала настройка, потом трафик
        } else if FileManager.default.isExecutableFile(atPath: url.path) {
            store.addApp(AppRule(name: url.lastPathComponent, path: url.path,
                                  includeChildren: false, isCLI: true,
                                  enabled: false))   // новое правило выключено: сначала настройка, потом трафик
        } else {
            return false
        }
        // U-14 (аудит 05.12): sync=false — дроп N файлов мутирует store в
        // цикле, один sync после (лавина full-XPC на файл была окном U-8)
        if sync {
            appsTable.reloadData()
            syncNow()
        }
        return true
    }

    @objc private func toggleTree(_ sender: NSButton) {
        store.setProcessTree(sender.state == .on, at: sender.tag)
        syncNow()
    }

    /// LR-25: тумбл «включена» — вся строка перекрашивается (dim + дизейбл
    /// контролов рисуются в viewFor/didAdd, нужен reloadData)
    @objc private func toggleAppEnabled(_ sender: NSButton) {
        store.setAppEnabled(sender.state == .on, at: sender.tag)
        appsTable.reloadData()
        syncNow()
    }

    @objc private func toggleListEnabled(_ sender: NSButton) {
        store.setListEnabled(sender.state == .on, at: sender.tag)
        listsTable.reloadData()
        syncNow()
    }

    /// LR-26: итог drag-операции (тот же путь идёт из
    /// tableView(_:acceptDrop:row:dropOperation:)).
    func moveAppRow(from: Int, to: Int) {
        // Г-11: no-op («на себя»/в свою щель) — без reloadData и XPC-синка
        guard store.moveApp(from: from, to: to) else { return }
        appsTable.reloadData()
        syncNow()
    }

    func moveListRow(from: Int, to: Int) {
        guard store.moveList(from: from, to: to) else { return }
        listsTable.reloadData()
        syncNow()
    }

    @objc private func serverPicked(_ sender: NSPopUpButton) {
        let row = sender.tag
        guard appsTable.numberOfRows > 0, row < store.apps.count,
              let id = sender.selectedItem?.identifier?.rawValue else { return }
        store.setAppServer(id, at: row)
        syncNow()
    }

    /// LR-19: выбор маршрута в колонке «Куда» применяется сразу, как в
    /// «Приложениях» (без «Изменить…»)
    @objc private func listRoutePicked(_ sender: NSPopUpButton) {
        let row = sender.tag
        guard store.lists.indices.contains(row),
              let id = sender.selectedItem?.identifier?.rawValue else { return }
        store.setListServer(id, at: row)
        syncNow()
    }

    // MARK: - списки

    private static func routeColor(_ c: ListsUI.RouteColor) -> NSColor {
        switch c {
        case .gray:   return .secondaryLabelColor
        case .orange: return .systemOrange
        case .green:  return .systemGreen
        case .red:    return .systemRed
        }
    }

    private func listCell(id: String, row: Int) -> NSView? {
        guard store.lists.indices.contains(row) else { return nil }
        let list = store.lists[row]
        switch id {
        case "lon":
            // LR-25: тумбл «включена» (см. колонку «on» у приложений)
            let cb = NSButton(checkboxWithTitle: "", target: self,
                              action: #selector(toggleListEnabled(_:)))
            cb.tag = row
            cb.state = list.enabled ? .on : .off
            cb.toolTip = list.enabled
                ? NSLocalizedString("Список включён. Снять галочку — правила списка исчезнут из конфига ядра (рестарт ядра).", comment: "")
                : NSLocalizedString("Список выключен — в ядре его нет. Включите, чтобы редактировать.", comment: "")
            return cell(cb, inset: 2)
        case "lname":
            let tf = NSTextField(labelWithString: list.name)
            tf.lineBreakMode = .byTruncatingTail
            return cell(tf)
        case "lentries":
            // сводка ПОСЛЕ нормализации — «что реально уедет», а не «что
            // напечатано»; битые/дубли не молчат: оранжевый + тултип (F-3)
            let tf = NSTextField(labelWithString: ListsUI.countSummary(list))
            tf.font = .systemFont(ofSize: 10)
            let note = ListsUI.honestNote(list)
            if note.isEmpty {
                tf.textColor = .secondaryLabelColor
            } else {
                tf.textColor = .systemOrange
                tf.toolTip = note + "\n" + (ListsUI.droppedDomains(list) +
                    ListsUI.droppedCIDRs(list)).prefix(10).joined(separator: "\n")
            }
            return cell(tf, inset: 2)
        case "lroute":
            // LR-19 (живой UX-ревью): dropdown как в «Приложениях» — сменить
            // маршрут прямо в строке. Честная факт-строка (routeText: что в
            // ядре сейчас, «применяю…») переезжает в тултип; подсветка —
            // tint по фактическому состоянию
            let items = ListsUI.popupItems(servers: store.servers, orphan: list.serverID)
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.tag = row
            popup.target = self
            popup.action = #selector(listRoutePicked(_:))
            for it in items {
                popup.addItem(withTitle: it.title)
                popup.lastItem?.identifier = NSUserInterfaceItemIdentifier(it.id)
            }
            popup.selectItem(at: ListsUI.popupSelectionIndex(id: list.serverID, items: items))
            let tag = ConfigBuilder.listSelectorTag(listIndex: row)
            let st = status?.listRoutes.first { $0.selector == tag }
            let r = ListsUI.routeText(list: list, state: st, items: items)
            popup.toolTip = r.toolTip + String(format: NSLocalizedString(" · в ядре: %1@", comment: ""), r.text) + (r.apply ? NSLocalizedString(" (применяю…)", comment: "") : "")
            popup.contentTintColor = Self.routeColor(r.color)
            popup.isEnabled = list.enabled   // LR-25: выключенный список не кликабелен
            return cell(popup, inset: 2)
        default:
            return nil
        }
    }

    @objc private func addList() {
        ListEditor.present(initial: nil, servers: store.servers) { [weak self] rule in
            guard let self, let rule else { return }
            self.store.addList(rule)
            self.listsTable.reloadData()
            self.syncNow()
        }
    }

    /// двойной клик и контекстное меню: clickedRow важнее выделения
    @objc private func editSelectedList() {
        let row = listsTable.clickedRow >= 0 ? listsTable.clickedRow : listsTable.selectedRow
        guard store.lists.indices.contains(row) else { return }
        let editing = store.lists[row]
        // редактор не модальный (LR-16) — пока открыт, строка могла уехать/исчезнуть:
        // вставляем по имени, не найдя — как новый список
        ListEditor.present(initial: editing, servers: store.servers) { [weak self] rule in
            guard let self, let rule else { return }
            // U-12 (аудит 05.12): правка ищется по identity (UUID живёт в
            // AddressRule.id, редактор его сохраняет), а не по имени: дубли
            // имён из старых state превращали правку одного списка в тихую
            // замену другого. Коллизия имени при переименовании — тоже отказ.
            if let i = self.store.lists.firstIndex(where: { $0.id == editing.id }) {
                if self.store.lists.enumerated().contains(where: {
                    $0.offset != i && $0.element.name == rule.name
                }) {
                    self.warnIfNeeded(false, NSLocalizedString("список с таким именем уже есть — вставьте другое имя", comment: ""))
                    return
                }
                self.store.replaceList(at: i, rule)
            } else if !self.store.addListUnique(rule) {
                self.warnIfNeeded(false, NSLocalizedString("список с таким именем уже есть — вставьте другое имя", comment: ""))
                return
            }
            self.listsTable.reloadData()
            self.syncNow()
        }
    }

    @objc private func removeSelectedList() {
        let row = listsTable.clickedRow >= 0 ? listsTable.clickedRow : listsTable.selectedRow
        guard store.lists.indices.contains(row) else { return }
        store.removeList(at: row)
        listsTable.reloadData()
        syncNow()
    }

    // MARK: - «остальной трафик» (глобальный режим)

    /// заполнить дропдаун и подсказку из единого снимка: демон — хозяин выбора
    /// (selectItem переставляем на фактический выбор демона, отказ откатывает UI)
    private func refreshGlobalRow(force: Bool = false) {
        let choice = status?.globalChoice ?? store.globalChoice
        let actual = status?.globalActual ?? ""
        // LR-33: pending — часть сигнатуры: вход/выход из окна ожидания сам
        // по себе обязан перекрашивать подсказку (снимок может не меняться)
        // фаза/включённость из СНИМКА: без них «сервер не отвечает» залипало
        // при зелёном статусе (рассинхрон ручного теста 30.11, шаг down→up).
        // Вынесено в отдельное let: единое выражение сигнатуры разрасталось
        // и упиралось в лимит тайп-чекера («unable to type-check»)
        let srvSig = (status?.servers.map { "\($0.id):\($0.phase):\($0.enabled)" }
            .joined(separator: ",") ?? "")
        let sig = "\(choice)|\(actual)|\(status?.mode.rawValue ?? "")|\(pending ? "⏳" : "")|"
            + store.servers.map { "\($0.id):\($0.name)" }.joined(separator: ",")
            + "|" + srvSig
            // v21: флаги детектора/галочки — смена только их обязана перекрасить
            // ряд (V21-03: detail тоже в сигнатуре, иначе тултип протухает)
            + "|dnsint=\(status?.dnsIntercept ?? false)fake=\(status?.routerFakeIP ?? false)"
            + "|fdet=\(status?.routerFakeIPDetail ?? "")"
        if !force, sig == globalSig { return }
        globalSig = sig
        globalPopup.removeAllItems()
        func addGlobalItem(_ title: String, _ id: String) {
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.identifier = NSUserInterfaceItemIdentifier(id)
            globalPopup.menu?.addItem(it)
        }
        addGlobalItem(NSLocalizedString("Напрямую", comment: ""), "direct")
        for srv in store.servers { addGlobalItem(String(format: NSLocalizedString("Через «%1@»", comment: ""), srv.name), srv.id) }
        if choice != "direct", !store.servers.contains(where: { $0.id == choice }) {
            addGlobalItem(NSLocalizedString("⚠ удалённый сервер — выберите другой", comment: ""), choice)
        }
        if let item = globalPopup.itemArray.first(where: { $0.identifier?.rawValue == choice }) {
            globalPopup.select(item)
        }
        let (hint, color) = globalHintText(choice: choice, actual: actual)
        globalHint.stringValue = hint
        globalHint.textColor = color
        // v21: ворнинг fake-IP роутера (только при ложном роутере и выключенной
        // галочке; таблица истинности — GlobalHint в Kit)
        let warning = GlobalHint.routerFakeIPWarning(
            dnsIntercept: status?.dnsIntercept ?? false,
            routerFakeIP: status?.routerFakeIP ?? false)
        routerFakeWarning.stringValue = warning ?? ""
        routerFakeWarning.isHidden = warning == nil
        if let detail = status?.routerFakeIPDetail, !detail.isEmpty {
            routerFakeWarning.toolTip = String(format: NSLocalizedString("Проверка: %1@", comment: ""), detail)
        } else {
            routerFakeWarning.toolTip = warning
        }
    }

    /// состояние ворнинга fake-IP глазами UI — для регрессионных тестов
    var routerFakeRowProbe: (text: String, visible: Bool, tooltip: String) {
        (routerFakeWarning.stringValue, !routerFakeWarning.isHidden,
         routerFakeWarning.toolTip ?? "")
    }

    /// состояние строки «Остальной трафик» глазами UI — для регрессионных
    /// тестов (рассинхрон подписи и снимка ловится именно здесь)
    var globalRowProbe: (hint: String, popupTitle: String) {
        (globalHint.stringValue, globalPopup.titleOfSelectedItem ?? "")
    }

    /// строка статуса текстом И ЦВЕТОМ — для тестов (LR-33: цвет — часть
    /// состояния; фантомный красный при штатном переключении ловится здесь)
    var statusLineProbe: (text: String, color: NSColor) {
        (statusLabel.stringValue, statusLabel.textColor ?? .labelColor)
    }

    /// честная расшифровка состояния: «молчит WAN» — самое опасное недоумение,
    /// оно должно быть написано словами (решение хостки 30.11: либо туннель,
    /// либо тишина; побег — «Напрямую», без пароля). Таблица — в Kit
    /// (GlobalHint), покрыта тестами; здесь только цвет от тона
    private func globalHintText(choice: String, actual: String) -> (String, NSColor) {
        let name = store.servers.first(where: { $0.id == choice })?.name
            ?? serverStatus(choice)?.name ?? NSLocalizedString("удалённый сервер", comment: "")
        // имя ФАКТИЧЕСКОГО сервера из снимка — для строк «выбор не применён»
        let actualName: String? = {
            guard actual != "direct", actual != "block", !actual.isEmpty else { return nil }
            return serverStatus(actual)?.name ?? actual
        }()
        let (hint, tone) = GlobalHint.text(mode: status?.mode ?? .running,
                                           choice: choice, actual: actual,
                                           serverName: name,
                                           serverPhase: choice == "direct" ? nil : serverStatus(choice)?.phase,
                                           actualName: actualName,
                                           // LR-33: рассогласование в окне ожидания — процесс, не поломка
                                           pending: pending)
        return (hint, Self.color(for: tone))
    }

    @objc private func globalPicked(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.identifier?.rawValue else { return }
        if id == (status?.globalChoice ?? store.globalChoice) { return }
        // оптимистичное зеркало; при отказе демона снимок вернёт реальный выбор
        store.setGlobalChoice(id)
        // LR-33 (кадры 62–201 видео 02.12): здесь висел красный flashStatus
        // «переключаю…» на 4 с — красный = авария, а переключение штатное;
        // он врал при КАЖДОМ клике и переживал здоровые снимки. Честные
        // свидетели ожидания: «⏳ переключаю» в строке статуса и ⏳-подсказка.
        DaemonClient.shared.setGlobalTunnel(id) { [weak self] ok, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    // ждём ПОЛНОГО целевого состояния, а не равенства globalChoice:
                    // он совпадает уже в первом снимке посреди мигания (tun ещё
                    // лежит, WAN запечатан) — ожидание гасло раньше времени и UI
                    // залипал на «запечатано» до ручного рефреша (ручной тест 30.11)
                    self.startPoll(serverIDs: [], timeout: 25) { s in
                        self.globalSettled(choice: id, s)
                    }
                } else {
                    self.flashStatus(msg)
                }
                self.globalSig = ""
                self.refreshGlobalRow(force: true)
            }
        }
    }

    /// цель глобального переключения — чистая таблица GlobalSettle (Kit, тесты);
    /// targetGone: сервер удалён из GUI и из снимка во время ожидания — цели
    /// некуда приходить, молчание демона и есть финал (F-7, ревью 30.11)
    private func globalSettled(choice: String, _ s: DaemonState?) -> Bool {
        guard let s else { return false }
        let gone = choice != "direct"
            && !store.servers.contains { $0.id == choice }
            && s.server(choice) == nil
        return GlobalSettle.settled(choice: choice, s, gone)
    }

    // MARK: - серверы

    @objc private func addServer() {
        let panel = NSOpenPanel()
        panel.allowsOtherFileTypes = true
        if let confType = UTType(filenameExtension: "conf") {
            panel.allowedContentTypes = [confType]
        } else {
            panel.allowedContentTypes = [.plainText, .text]
        }
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var added = false
        for url in panel.urls {
            do {
                _ = try store.importServer(from: url)
                added = true
            }
            catch { warn(String(format: NSLocalizedString("Не удалось прочитать %1@", comment: ""), url.lastPathComponent), "\(error)") }
        }
        if added {
            serversTable.reloadData()
            appsTable.reloadData()
            syncNow()
        }
    }

    @objc private func removeServer() {
        let row = serversTable.selectedRow
        guard row >= 0 else { return }
        let spec = store.servers[row]
        let bound = store.apps.filter { $0.serverID == spec.id }.count
        let a = NSAlert()
        a.messageText = String(format: NSLocalizedString("Удалить сервер «%1@»?", comment: ""), spec.name)
        a.informativeText = bound > 0
            ? String(format: NSLocalizedString("%1$d прил. привязаны к нему: они уйдут на первый включённый сервер, а если включённых не останется — на защиту (без сети).", comment: ""), bound)
            : NSLocalizedString("Ключи сервера будут стёрты.", comment: "")
        a.addButton(withTitle: NSLocalizedString("Удалить", comment: ""))
        a.addButton(withTitle: NSLocalizedString("Отмена", comment: ""))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        store.removeServer(id: spec.id)
        serversTable.reloadData()
        appsTable.reloadData()
        syncNow()
    }

    @objc private func serverRowDoubleClicked(_ sender: NSTableView) {
        editServerName(row: sender.clickedRow)
    }

    /// inline-редактирование имени прямо в строке таблицы (тот же путь,
    /// что и двойной клик); окно-панель убрано — у пользователя один способ
    private func editServerName(row: Int) {
        guard store.servers.indices.contains(row) else { return }
        serversTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard let col = serversTable.tableColumns.firstIndex(where: { $0.identifier.rawValue == "name" }),
              let cell = serversTable.view(atColumn: col, row: row, makeIfNecessary: true)
        else { return }
        // cell — сам редактируемый NSTextField (я его возвращаю из viewFor)
        let tf: NSTextField
        if let t = cell as? NSTextField { tf = t }
        else if let t = cell.subviews.first(where: { $0 is NSTextField }) as? NSTextField { tf = t }
        else { return }
        view.window?.makeFirstResponder(tf)
        tf.selectText(nil)
    }

    @objc private func nameCommitted(_ sender: NSTextField) {
        let row = sender.tag
        guard store.servers.indices.contains(row) else { return }
        store.renameServer(id: store.servers[row].id, to: sender.stringValue)
        // U-13 (аудит 05.12): renameServer no-op'ит на пустом имени, sig не
        // меняется — поле показывало пустоту при старом имени в store
        sender.stringValue = store.servers[row].name
        appsTable.reloadData()
        syncNow()
    }

    /// «✎ Имя» и пункт контекстного меню — тот же inline-путь, что и двойной клик
    @objc private func renameServerAction() {
        var row = serversTable.selectedRow
        if row < 0 { row = serversTable.clickedRow }
        guard store.servers.indices.contains(row) else {
            warn(NSLocalizedString("Выбери сервер", comment: ""), NSLocalizedString("Кликни по строке сервера, потом «✎ Имя».", comment: ""))
            return
        }
        editServerName(row: row)
    }

    @objc private func toggleSelectedServer() {
        let row = serversTable.clickedRow >= 0 ? serversTable.clickedRow : serversTable.selectedRow
        guard store.servers.indices.contains(row) else { return }
        let fake = NSButton()
        fake.tag = row
        fake.title = store.servers[row].enabled
            ? NSLocalizedString("Остановить", comment: "")
            : NSLocalizedString("Подключить", comment: "")
        connectToggled(fake)
    }

    @objc private func connectToggled(_ sender: NSButton) {
        // U-10 (аудит 05.12): входной гейт — двойной toggle (таблица и
        // контекстное меню с fake-кнопкой) гонял два полных sync; видимый
        // дизейбл рисует viewFor по syncing/pending, а не точечная настройка
        // на уже отсоединённой ячейке
        guard !syncing, !pending else { return }
        let row = sender.tag
        guard store.servers.indices.contains(row) else { return }
        let spec = store.servers[row]
        // LR-31: намерение — из СОСТОЯНИЯ, не из title кнопки: заголовок
        // теперь локализуем, сравнение строки сломалось бы на английском
        // (раньше: sender.title == "Подключить"; fake-путь 1551 и таблица
        // 2001 строят title ровно из этого же enabled — эквивалентно)
        let enable = !spec.enabled
        store.setServerEnabled(spec.id, enable)
        sender.isEnabled = false   // U-10: до reload (после — виден всегда enabled)
        serversTable.reloadData()
        // F-2 (ревью 30.11): режим пуша НЕ угадываем. Нет снимка — только pull
        // (дефолт .running поднимал ядро из off без «Включить защиту»); в off —
        // сервер сохраняем, ядро не будим.
        guard let actualMode = status?.mode,
              ConnectSync.decide(mode: actualMode) != .pullFirst else {
            sender.isEnabled = true
            flashStatus(NSLocalizedString("демон молчит — сначала запрашиваю его состояние…", comment: ""), tone: .warning)
            refreshStatus()
            return
        }
        syncing = true
        DaemonClient.shared.sync(servers: store.servers, apps: store.apps,
                                  lists: store.lists, mode: actualMode) { [weak self] ok, msg in
            guard let self else { return }
            self.syncing = false
            sender.isEnabled = true
            self.warnIfNeeded(ok, msg)
            self.serversTable.reloadData()
            guard ok else { self.refreshStatus(); return }
            if ConnectSync.decide(mode: actualMode) == .saveOnly {
                self.flashStatus(enable
                    ? NSLocalizedString("ядро выключено — сервер сохранён, подключится после «Включить защиту»", comment: "")
                    : NSLocalizedString("ядро выключено — изменения сохранены", comment: ""), tone: .warning)
                return
            }
            if enable {
                // ждём зелёного именно этой строки (+ tun) — другие серверы не в счёт
                self.startPoll(serverIDs: [spec.id], timeout: 10, check: { s in
                    guard let s, s.tunUp else { return false }
                    return s.servers.first { $0.id == spec.id }?.alive == true
                })
            } else {
                self.startPoll(serverIDs: [], timeout: 10, check: { s in
                    guard let s else { return false }
                    return !s.servers.contains { $0.id == spec.id && $0.alive == true }
                })
            }
        }
    }

    // MARK: - drag-перестановка (NSTableViewDataSource, не NSDraggingDestination!)

    /// Прогон №10: draggingEntered/prepareForDragOperation/performDragOperation
    /// и draggingSession(sourceOperationMaskFor:) объявлены только в
    /// NSDragging.h (протоколы NSDraggingDestination/NSDraggingSource) —
    /// NSTableView сам реализует эти протоколы, и AppKit никогда не вызывает
    /// их на dataSource/delegate контроллера. Честные хуки перестановки:
    /// pasteboardWriterForRow (writer) → validateDrop (ховер) →
    /// tableView(acceptDrop:row:dropOperation:) (применение).

    public func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                          proposedRow row: Int,
                          proposedDropOperation dropOperation: NSTableView.DropOperation)
        -> NSDragOperation {
        let what = tableView === appsTable ? NSLocalizedString("Приложения", comment: "")
            : tableView === listsTable ? NSLocalizedString("Списки", comment: "")
            : NSLocalizedString("другая", comment: "")
        // G-11: результат — в переменную, иначе журнал обещает «→ результат»
        // и не печатает его (defer не видит возвращаемое значение)
        let result: NSDragOperation
        if let payload = Self.rowDragPayload(info.draggingPasteboard) {
            // перестановка «своей» таблицы: drag из «Списков» не принимаем
            // в «Приложениях» и наоборот (payload «kind:index»)
            let mine = (payload.kind == "app" && tableView === appsTable)
                || (payload.kind == "list" && tableView === listsTable)
            GuiLog.line("drop: payload=\(payload.kind):\(payload.index) mine=\(mine)")
            result = mine ? .move : []
        } else {
            result = tableView === appsTable && segment.selectedSegment == 0 ? .copy : []
        }
        GuiLog.line("drop: validate таблица=\(what) row=\(row) "
            + "op=\(dropOperation == .on ? "on" : "gap") "
            + "srcMask=\(info.draggingSourceOperationMask.rawValue) "
            + "→ \(result == .move ? "move" : result == .copy ? "copy" : "отказ")")
        return result
    }

    /// Применение дропа: перестановка строк (тот же путь для обеих таблиц —
    /// кросс-табличный drop отсекается ещё в validateDrop, но таблицу
    /// выбираем по kind payload'а, НЕ по draggingSource: у внутреннего
    /// drag'а источник у NSTableView иногда не таблица) + drop файлов из
    /// Finder (только «Приложения», только на вкладке 0).
    public func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                          row: Int,
                          dropOperation: NSTableView.DropOperation) -> Bool {
        // Кросс-табличный drop отсекается ещё в validateDrop, но таблицу и
        // индекс выбираем по payload («kind:index»), НЕ по draggingSource
        // (у внутреннего drag'а NSTableView источник иногда не таблица).
        // proposed row при feedback .regular — точка вставки (.above) в
        // текущей таблице; dropIndex учтёт удаление источника; drop мимо
        // строк (-1) — прижать к концу.
        if let payload = Self.rowDragPayload(info.draggingPasteboard),
           (payload.kind == "app" && tableView === appsTable)
            || (payload.kind == "list" && tableView === listsTable) {
            guard payload.index >= 0, payload.index < tableView.numberOfRows else {
                GuiLog.line("drop: accept отказ: payload \(payload.kind):\(payload.index)"
                    + " вне строк (\(tableView.numberOfRows)) — таблица изменилась во время drag")
                return false
            }
            let to = Self.dropIndex(row, from: payload.index,
                                      rowCount: tableView.numberOfRows)
            GuiLog.line("drop: accept \(payload.kind):\(payload.index) row=\(row) "
                + "op=\(dropOperation == .on ? "on" : "gap") → итог \(to)")
            if payload.kind == "app" {
                moveAppRow(from: payload.index, to: to)
            } else {
                moveListRow(from: payload.index, to: to)
            }
            return true
        }
        guard tableView === appsTable, segment.selectedSegment == 0,
              let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                             options: nil) as? [URL],
              !urls.isEmpty else { return false }
        // U-17 (аудит 05.12): дроп только не-бандлов/не-исполняемых засчитывался
        // как применённый при нулевом эффекте. U-14: один sync на весь дроп
        var added = false
        for url in urls where addAppURL(url, sync: false) { added = true }
        if added {
            appsTable.reloadData()
            syncNow()
        }
        return added
    }

    // MARK: - LR-26: перетаскивание строк (порядок = приоритет)

    public func tableView(_ tableView: NSTableView,
                          pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let kind: String
        if tableView === appsTable { kind = "app" }
        else if tableView === listsTable { kind = "list" }
        else { return nil }   // «Туннели» не переставляются
        let item = NSPasteboardItem()
        item.setData(Data("\(kind):\(row)".utf8), forType: Self.rowDragType)
        return item
    }

    /// payload из pasteboard: («app»|«list», индекс) или nil, если это не наш drag
    static func rowDragPayload(_ pb: NSPasteboard) -> (kind: String, index: Int)? {
        guard let data = pb.data(forType: rowDragType),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.split(separator: ":")
        guard parts.count == 2, parts[0] == "app" || parts[0] == "list",
              let idx = Int(parts[1]) else { return nil }
        return (String(parts[0]), idx)
    }

    /// Прогон №11 (уточнение №10): feedback .regular — proposed row это
    /// ТОЧКА ВСТАВКИ (.above, 0...rowCount), итоговый индекс после удаления
    /// источника = row-1 при вставке ниже источника (семантика TableTool).
    /// Прогон №10 вычитание ошибочно снял: дроп ниже источника падал на
    /// строку ниже индикатора, дроп в щель под источником давал ложный swap;
    /// настоящей поломкой №10 был мёртвый канал доставки (acceptDrop не был
    /// реализован), а не семантика индекса. Мимо строк (-1) — прижать к концу.
    static func dropIndex(_ proposed: Int, from: Int, rowCount: Int) -> Int {
        if proposed < 0 { return max(rowCount - 1, 0) }
        let row = min(proposed, rowCount)   // rowCount = щель под последней
        return row > from ? row - 1 : row
    }

    // MARK: - таблица

    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView == appsTable { return store.apps.count }
        if tableView == listsTable { return store.lists.count }
        return store.servers.count
    }

    /// LR-25: выключенная строка — полупрозрачная (визуальный сигнал «в ядре
    /// её нет»); поля строки приложения при этом доступны — правило настраивают
    /// до включения
    public func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView,
                          forRow row: Int) {
        let enabled: Bool
        if tableView === appsTable {
            enabled = store.apps.indices.contains(row) ? store.apps[row].enabled : true
        } else if tableView === listsTable {
            enabled = store.lists.indices.contains(row) ? store.lists[row].enabled : true
        } else {
            return
        }
        rowView.alphaValue = enabled ? 1.0 : 0.45
    }

    // MARK: - бейджи колонки «Приложение»

    /// бейдж CLI: белый «>» на чёрном квадрате 16×16 — та же ширина,
    /// что и иконки .app, левый край списка ровный
    private static let cliBadge: NSImage = {
        let img = NSImage(size: NSSize(width: 16, height: 16))
        img.lockFocus()
        let bg = NSBezierPath(roundedRect: NSRect(x: 1, y: 1, width: 14, height: 14),
                              xRadius: 3, yRadius: 3)
        NSColor.black.setFill()
        bg.fill()
        let ps = NSMutableParagraphStyle()
        ps.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .bold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: ps,
        ]
        (">" as NSString).draw(in: NSRect(x: 0, y: 1.5, width: 16, height: 13), withAttributes: attrs)
        img.unlockFocus()
        return img
    }()

    private static let iconCache = NSCache<NSString, NSImage>()

    private static func badge(for app: AppRule) -> NSImage {
        if app.isCLI { return cliBadge }
        let key = (app.bundlePath ?? app.path) as NSString
        if let c = iconCache.object(forKey: key) { return c }
        let icon = NSWorkspace.shared.icon(forFile: key as String)
        // копию в кэш: размер правим на своём экземпляре, системный нельзя
        let copy = NSImage(size: NSSize(width: 16, height: 16))
        copy.lockFocus()
        icon.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
        copy.unlockFocus()
        iconCache.setObject(copy, forKey: key)
        return copy
    }

    /// LR-44: индикатор здоровья в колонке имени. ⚠ оранжевый — авто-условие
    /// промахивается по симлинку (LR-43: ядро видит versions/<n>, трафик
    /// уходит «в остальной» незамеченным); ✎ синий — ручная маска работает
    /// (это настройка, не поломка). Выключенная строка молчит: её правила
    /// в конфиге нет — указывать не на что.
    static func appMatchBadge(for app: AppRule, resolved: String)
        -> (glyph: String, color: NSColor, tip: String)? {
        guard app.enabled else { return nil }
        switch app.matchHealth(resolvedPath: resolved) {
        case .autoOk:
            return nil
        case .custom(let mask):
            return ("✎", .systemBlue,
                    String(format: NSLocalizedString("Ручное правило совпадения (маска):\n%1@\nДвойной клик по строке — изменить.", comment: ""), mask))
        case .autoSlips(let r):
            let suggested = (r as NSString).deletingLastPathComponent + "/*"
            return ("⚠", .systemOrange,
                    String(format: NSLocalizedString("Бинар за симлинком — ядро видит его как «%1@» и автоматическое условие мимо него промахнётся: трафик уйдёт «в остальной».\nДвойной клик по строке — задайте маску реальному каталогу, например: %2@", comment: ""), r, suggested))
        }
    }

    /// контейнер ячейки: заполняет строку на всю высоту и центрирует контент
    /// по вертикали — обычные вью, возвращённые из viewFor, NSTableView
    /// прижимает к верху строки (текст «прилипает» к верхней границе)
    private func cell(_ content: NSView, inset: CGFloat = 4) -> NSView {
        let c = NSTableCellView()
        content.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(content)
        NSLayoutConstraint.activate([
            content.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            content.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -inset),
        ])
        if let tf = content as? NSTextField, tf.isEditable { c.textField = tf }
        return c
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                  row: Int) -> NSView? {
        let id = tableColumn?.identifier.rawValue ?? ""
        if tableView == listsTable { return listCell(id: id, row: row) }
        if tableView == appsTable {
            let app = store.apps[row]
            switch id {
            case "on":
                // LR-25: тумбл «включена» — выключенное правило не попадает
                // в конфиг (структурная смена: рестарт ядра, как «Дерево»)
                let cb = NSButton(checkboxWithTitle: "", target: self,
                                  action: #selector(toggleAppEnabled(_:)))
                cb.tag = row
                cb.state = app.enabled ? .on : .off
                cb.toolTip = app.enabled
                    ? NSLocalizedString("Правило включено. Снять галочку — правило исчезнет из конфига ядра, трафик пойдёт обычным путём (рестарт ядра).", comment: "")
                    : NSLocalizedString("Правило выключено — в ядре его нет, трафик идёт обычным путём. Строку можно настроить заранее; включите правило, когда будете готовы.", comment: "")
                return cell(cb, inset: 2)
            case "name":
                // иконка приложения / рисуемый бейдж «$» для CLI — одинаковой
                // ширины (16), левый край выровнен
                let iv = NSImageView()
                iv.image = Self.badge(for: app)
                iv.imageScaling = .scaleNone
                iv.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    iv.widthAnchor.constraint(equalToConstant: 16),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                ])
                // LR-44: после имени — индикатор здоровья (⚠ авто промахивается
                // по симлинку / ✎ ручная маска), тултип объясняет и подсказывает
                let tf: NSTextField
                if let b = Self.appMatchBadge(for: app,
                        resolved: (app.path as NSString).resolvingSymlinksInPath) {
                    let s = NSMutableAttributedString(
                        string: app.name,
                        attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                                     .foregroundColor: NSColor.labelColor])
                    s.append(NSAttributedString(string: " " + b.glyph, attributes: [
                        .foregroundColor: b.color,
                        .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                    ]))
                    tf = NSTextField(labelWithAttributedString: s)
                    tf.toolTip = b.tip
                } else {
                    tf = NSTextField(labelWithString: app.name)
                }
                tf.lineBreakMode = .byTruncatingTail
                let stack = NSStackView(views: [iv, tf])
                stack.orientation = .horizontal
                stack.spacing = 6
                stack.alignment = .centerY
                return cell(stack)
            case "server":
                // LR-5 (ветка C): единый попап с «Куда» редактора списков —
                // «Авто (первый включённый)» явным пунктом / «Напрямую» /
                // серверы (выключенные с пометкой), сирота с ⚠. Попап больше
                // не дизейблится при пустом списке серверов: direct живёт и
                // в тюрьме, «Авто» там честно деградирует в block
                let popup = NSPopUpButton(frame: .zero, pullsDown: false)
                popup.tag = row
                popup.target = self
                popup.action = #selector(serverPicked(_:))
                let items = ListsUI.popupItems(servers: store.servers, orphan: app.serverID)
                for it in items {
                    popup.addItem(withTitle: it.title)
                    popup.lastItem?.identifier = NSUserInterfaceItemIdentifier(it.id)
                    if let srv = store.servers.first(where: { $0.id == it.id }) {
                        popup.lastItem?.toolTip =
                            "\(srv.endpointDisplay) · \(srv.enabled ? NSLocalizedString("включен", comment: "") : NSLocalizedString("выключен", comment: ""))"
                    }
                }
                popup.selectItem(at: ListsUI.popupSelectionIndex(id: app.serverID, items: items))
                // выключенную строку настраивают ДО включения: поля доступны всегда,
                // правила в ядро не попадают, пока строка выключена
                return cell(popup)
            case "conns":
                // established-сокеты приложения. tun — зелёный, direct при живой
                // защите — оранжевый (залипший сокет, kernel route cache):
                // приложение должно ходить только через туннель, ворнинг при 1+
                let tag = ConfigBuilder.selectorTag(appIndex: row)
                let st = status?.appRoutes.first { $0.selector == tag }
                let d = st?.directConns ?? 0, t = st?.tunConns ?? 0
                let protect = status?.tunUp ?? false
                let attrs: (NSColor, Bool) -> [NSAttributedString.Key: Any] = { c, b in
                    [.foregroundColor: c,
                     .font: NSFont.systemFont(ofSize: 10, weight: b ? .bold : .regular)]
                }
                // LR-5: у приложения, отправленного «Напрямую» по выбору,
                // прямые сокеты — не авария; ⚠ остаётся для залипших у
                // туннельных приложений и для случайно уехавших в туннель
                if protect, (st?.desired == "direct" || st?.actual == "direct"), d + t > 0 {
                    let s = NSMutableAttributedString()
                    if d > 0 { s.append(NSAttributedString(string: String(format: NSLocalizedString("● %1$d напрямую", comment: ""), d), attributes: attrs(.systemGreen, false))) }
                    if t > 0 {
                        if d > 0 { s.append(NSAttributedString(string: " · ", attributes: attrs(.secondaryLabelColor, false))) }
                        s.append(NSAttributedString(string: String(format: NSLocalizedString("⚠ %1$d в туннеле", comment: ""), t), attributes: attrs(.systemOrange, true)))
                    }
                    let tf = NSTextField(labelWithAttributedString: s)
                    tf.toolTip = NSLocalizedString("напрямую — по вашему выбору", comment: "")
                        + (t > 0 ? "\n" + String(format: NSLocalizedString("⚠ %1$d идут через туннель (открыты до переключения на «Напрямую») — перезапустите приложение", comment: ""), t) : "")
                    return cell(tf, inset: 2)
                }
                if protect, t + d > 0 {
                    let s = NSMutableAttributedString()
                    if t > 0 { s.append(NSAttributedString(string: "● \(t)", attributes: attrs(.systemGreen, false))) }
                    if t > 0 && d > 0 { s.append(NSAttributedString(string: " · ", attributes: attrs(.secondaryLabelColor, false))) }
                    if d > 0 { s.append(NSAttributedString(string: String(format: NSLocalizedString("⚠ %1$d напрямую", comment: ""), d), attributes: attrs(.systemOrange, true))) }
                    let tf = NSTextField(labelWithAttributedString: s)
                    tf.toolTip = String(format: NSLocalizedString("через туннель: %1$d", comment: ""), t) + (d > 0
                        ? "\n" + String(format: NSLocalizedString("⚠ %1$d идут мимо туннеля (открыты до его подъёма, ядро держит их на физическом интерфейсе) — перезапустите приложение", comment: ""), d)
                        : "")
                    return cell(tf, inset: 2)
                }
                // dead#8 (аудит 05.12): ветки тернарника были идентичны —
                // различие только в тултипе ниже
                let tf = NSTextField(labelWithString: "—")
                tf.font = .systemFont(ofSize: 10)
                tf.textColor = .tertiaryLabelColor
                tf.toolTip = protect
                    ? NSLocalizedString("нет активных соединений", comment: "")
                    : NSLocalizedString("защита выключена — весь трафик идёт напрямую, это штатно", comment: "")
                return cell(tf, inset: 2)
            case "tree":
                // шаг ⑨: «включая дерево процессов» — порождённые приложением
                // (bash→curl) едут его маршрутом. LR-6 (ветка D): CLI тоже
                // цепляется — chain ядра матчит цепочку proc_pidpath по
                // per-element regex, для CLI это basename «(^|/)<имя>$»
                let cb = NSButton(checkboxWithTitle: "", target: self,
                                  action: #selector(toggleTree(_:)))
                cb.tag = row
                cb.state = app.processTree ? .on : .off
                cb.toolTip = NSLocalizedString("Правило «дерево процессов»: трафик и DNS процессов, порождённых этим приложением, идут его маршрутом.", comment: "")
                    + (app.isCLI ? "\n" + String(format: NSLocalizedString("Для CLI совпадение по имени бинаря: любой предок или сам процесс с basename «%1@».", comment: ""), app.name) : "")
                    + "\n" + NSLocalizedString("Смена требует рестарта ядра (правила движка).", comment: "")
                // доступно и у выключенной строки (настройка до включения)
                return cell(cb, inset: 2)
            default:
                let tf = NSTextField(labelWithString: app.path)
                tf.lineBreakMode = .byTruncatingMiddle
                tf.font = .systemFont(ofSize: 10)
                tf.textColor = .secondaryLabelColor
                tf.toolTip = app.path
                return cell(tf)
            }
        } else {
            let srv = store.servers[row]
            switch id {
            case "dot":
                // ждём поднятия этого сервера — крутилка вместо 🟢/🔴
                if pendingServerIDs.contains(srv.id) {
                    let iv = NSProgressIndicator()
                    iv.style = .spinning
                    iv.isDisplayedWhenStopped = false
                    iv.startAnimation(nil)
                    iv.toolTip = NSLocalizedString("поднимаем сервер…", comment: "")
                    return cell(iv, inset: 2)
                }
                let iv = NSImageView()
                let img = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
                iv.image = img
                iv.contentTintColor = dotColor(srv.id)
                iv.toolTip = dotColor(srv.id) == .systemGreen
                    ? NSLocalizedString("жив", comment: "")
                    : (dotColor(srv.id) == .systemRed
                        ? NSLocalizedString("ошибка (urltest fail)", comment: "")
                        : NSLocalizedString("выключен", comment: ""))
                return cell(iv, inset: 2)
            case "name":
                // редактиемое имя: двойной клик как в Finder
                let tf = NSTextField(string: srv.name)
                tf.isBordered = false
                tf.drawsBackground = false
                tf.focusRingType = .none
                tf.lineBreakMode = .byTruncatingTail
                tf.tag = row
                tf.target = self
                tf.action = #selector(nameCommitted(_:))
                tf.toolTip = NSLocalizedString("двойной клик — переименовать", comment: "")
                return cell(tf)
            case "endpoint":
                let tf = NSTextField(labelWithString: srv.endpointDisplay)
                tf.font = .systemFont(ofSize: 11)
                tf.textColor = .secondaryLabelColor
                return cell(tf)
            default: // conn
                let b = NSButton(title: srv.enabled
                                    ? NSLocalizedString("Остановить", comment: "")
                                    : NSLocalizedString("Подключить", comment: ""),
                                 target: self, action: #selector(connectToggled(_:)))
                // U-10 (аудит 05.12): состояние из флагов, а не из sender
                b.isEnabled = !syncing && !pending
                b.tag = row
                b.controlSize = .small
                b.bezelStyle = .rounded
                return cell(b, inset: 2)
            }
        }
    }
}

extension MainViewController: NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {}
