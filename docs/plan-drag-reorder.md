# План: починить drag-перестановку строк (LR-26). ВРЕМЕННО ПРИОСТАНОВЛЕН (01.12)

Статус: тумблы LR-25 приняты живьём. Drag «выглядит рабочим» ( Rows
перетаскиваются), но **дроп не применяется**. Задача заморожена по решению
пользователя (01.12) — продолжить позже. Ниже — вся накопанная правда, чтобы
продолжать с фактами, а не с догадками.

## Симптом (живой repro пользователя, сборка 1.1.17/127)

- Строку можно схватить и тащить — drag-сессия AppKit начинается.
- При отпускании мыши ничего не происходит: порядок не меняется, статус тих.
- Drop файлов из Finder в «Приложения» (старая фича) работает — т.е. механизм
  NSDraggingDestination-делегата сам по себе живой.

## Что уже пробовано (оба выстрела — история провалов, не решения)

1. `0de5f22` — убрали зависимость `performDragOperation` от `draggingSource`
   (он не таблица у внутреннего drag'а) + явный `prepareForDragOperation`.
   **Не помогло** (заодно добавили GuiLog на развилки — он и дал всю
   дальнейшую доказательную базу).
2. `a88c97e` — гипотеза «маска источника не .move → сессия невалидна»:
   реализовали `tableView(_:draggingSession:sourceOperationMaskFor:)`.
   **Опровержена логами**: там же видно, что делегат даже не вызывается
   (возвращали бы 16=.move, а валидация печатает srcMask=every). Холостой
   фикс; в коде безвреден, но это мёртвый путь — в нём нет веры.

## Что доказано логами (~/Library/Logs/AWGAppRouter/gui.log)

```
drop: payload=app:5 mine=true
drop: validate таблица=Приложения row=4 op=gap srcMask=18446744073709551615 → результат
(при отпускании — полная тишина: ни prepare, ни perform, ни draggingExited)
```

- `validateDrop` вызывается многократно за время drag'а, payload читается,
  `mine=true`, возвращаем `.move`.
- `srcMask = every` (все биты) — пересечение операций НЕ пусто; гипотеза
  маски мертва.
- После mouse-up: нет ни `prepareForDragOperation`, ни `performDragOperation`,
  ни `draggingExited`.

## Слепое пятно текущей диагностики (важно!)

`performDragOperation` пишет GuiLog **только после** успешного чтения
payload'а. Если AppKit вызывает perform, но к моменту дропа кастомный
pasteboard-тип уже не читается — код молча уходит в file-ветку → `false`, и
журнал неотличим от «perform не вызывали». Две живые версии:

- **A**: mouse-up внутренней drag-сессии NSTableView обрабатывает сам и не
  доставляет perform делегату (тогда нужен другой канал приёма дропа).
- **B**: perform вызывается, но `pb.data(forType: rowDragType)` == nil на
  drop-фазе (тип не доехал) → молчаливый false.

## Следующий шаг (когда возобновим) — ТОЛЬКО диагностика, потом фикс

1. GuiLog на входе в `performDragOperation` (до всего), в `draggingExited`,
   `draggingEnded`, и дамп `sender.draggingPasteboard.types` внутри perform.
   Один репро различает A/B. Ответит за один заход.
2. Если B (тип теряется): payload тащить не кастомным типом, а
   `NSFileURL`-подобным переносимым объектом (public data / NSSecureCoding
   item) или строкой стандартного типа — AppKit надёжнее переносит известные
   UTI.
3. Если A (NSTableView съедает собственный drop): смотреть, как это решают
   рабочие view-based перестановки:
   - канонический рецепт Apple (TableTool/«Dragging and Dropping Rows»):
     перестановку делать из `prepareForDragOperation` (не perform!) — таблица
     может вызывать только prepare для своих сессий;
   - или subclass NSTableView и принимать `performDragOperation`/
     `draggingUpdated` на ВЬЮ (переопределения с логом superclass-вызова
     ответят точно);
   - или `beginDraggingSession(with:event:source:pasteboard:delegate:)`
     вручную (полный контроль источника: тип, маска, delegate).
4. Проверить побочные факторы: `selectionHighlightStyle`/`dropRowStyle`,
   `selectionIndexes` в момент drag'а, контекстное меню на mouseDown
   (у таблиц есть rightMouseDown-обработчик), FirstMouse-машина проекта.

## Чего НЕ трогать при починке (контракты, закреплены тестами)

- Drop `.fileURL` из Finder в «Приложения» обязан продолжать работать
  (file-ветка живёт в tableView(_:acceptDrop:...) — performDragOperation
  удалён прогоном №10 как мёртвый код NSDraggingDestination).
- Кросс-табличный drop («Списки»→«Приложения») отсекается в validateDrop по
  `kind` payload'а — не ослаблять.
- `Store.moveApp/moveList` + индексная семантика вставки TableTool —
  тесты `RuleToggleOrderUITests`, `StoreEnableMoveTests` зелёные. Прогон №11:
  символ переименован в `dropIndex(proposed:from:rowCount:)`, вычитание
  источника ВОЗВРАЩЕНО (feedback .regular даёт точку вставки .above, а не
  скорректированную строку; прогон №10 снял вычитание зря — G-1); менять
  нельзя ни то ни другое без пере-пина тестов.
- Порядок строк = приоритет (первое совпадение, README/§9.5) — перестановка
  структурная (structuralHash → рестарт ядра), это осознанно.
- Версии после LR-25/26: app 1.1.17/127, daemon-линейка 1.1.6. Drag-фикс —
  только GUI (kit/демона не касается), релизных версий не требует.

## Честная рефлексия (почему тянули)

Два фикса подряд стреляли по гипотезам вместо того, чтобы сначала поставить
диагностику на ВСЕ выходы drag-машины (в т.ч. вход в perform и dump типов).
Правило на будущее для UI-подсистем AppKit: **сначала журнал/замер на каждой
развилке, потом одна гипотеза, потом фикс** — как с LR-14/15 (монитор кликов
сначала, геометрия потом). Знание AppKit-.dragging-подсистемы — слабое место;
там, где оно кончается, должен начинаться журнал, а не догадки.

## Ссылки

- Код: `MainViewController.swift` — «LR-26» (drag-конфигурация таблиц,
  pasteboardWriterForRow, validateDrop/prepare/perform,
  rowDragPayload/adjustedDropIndex), `Store.moveApp/moveList`.
- Тесты: `RuleToggleOrderUITests` (payload/индексы/маски/колонки),
  `StoreEnableMoveTests` (персист).
- Коммиты: RED `1af49dc`+`647c4e8`, GREEN `754ae8c`, промахи `0de5f22`,
  `a88c97e` (история, не решение).
- Логи: `~/Library/Logs/AWGAppRouter/gui.log` (GuiLog), журнал включён
  всегда.
