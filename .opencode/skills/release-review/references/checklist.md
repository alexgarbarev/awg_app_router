# Чек-лист риск-зон (проект AWG App Router)

Ревьюер проходит по разделам и по каждому даёт строку PASS/FAIL с file:line
по ПОЛНЫМ файлам снапшота (не только диффу).

## 1. Установщик (`Resources/install-privileged.sh`)
- [ ] бинари КОПИРУЮТСЯ: `install -m 0755` на awgapprouterd И awgapprouter-box
- [ ] plist ставится в /Library/LaunchDaemons, root:wheel, режимы 0644/0755
- [ ] `bootout` + ожидание фактического исчезновения сервиса — ДО перезаписи бинарей
- [ ] `bootstrap` — после копирования и подписи
- [ ] карантин снимается с целевых путей (xattr -d com.apple.quarantine) и с бандла
- [ ] codesign: `--verify || resign` — НЕ безусловная переподпись
- [ ] `set -euo pipefail` на месте; `|| true` только там, где шаг реально опционален
- [ ] каждая `osascript ... with administrator privileges` — единственные root-ворота
- [ ] сбой любого шага → скрипт падает с текстом, GUI показывает текст

## 2. Версии и обновление
- [ ] `Sources/AWGAppRouterKit/Version.swift`: appReleaseVersion / daemonVersion / minDaemonVersion
- [ ] демон штампует daemonVersion в КАЖДЫЙ DaemonState (computeState)
- [ ] GUI «устарел» = daemonVersion < minDaemonVersion (числовой semver, не md5)
- [ ] пустая версия (старый демон) → «устарел» без паники; декод не падает
- [ ] release.sh `--daemon` bump-ит daemonVersion+minDaemonVersion; без флага — UI-only
- [ ] в UI видно «app X · демон Y» (при устаревании — «нужен ≥»)
- [ ] АПГРЕЙД ПОВЕРХ ЖИВОГО ЯДРА: boot подбирает осиротевший box — он может
      жить СТАРЫМ секретом clash_api → упорный отказ API должен приводить к
      bounce (scheduleSelections attempt≥10 и tick-watchdog apiReject), оба
      троттлятся governor; structural-галочка при bounce обнуляется.
      Иначе v1.0.5→v1.0.6 = потеря контроля навсегда (баг, найден в бою 28.11)

## 3. Тюремный режим / kill-switch
- [ ] «Выключить» = 0 enabled серверов; приложения без сети; состояние переживает
      закрытие GUI и reboot; само ничего не включается
- [ ] «Выключить полностью» запрашивает admin-пароль, снимает сервис с диска
- [ ] автостарт после включения не включает серверы вопреки тюрьме

## 4. XPC и отзывчивость GUI
- [ ] все вызовы GUI→демон с guardXPC-дедлайном; зависший = offline-стэйт
- [ ] button «Обновить демон» доступна когда демон молчит
- [ ] дочерние процессы: readDataToEndOfFile() до waitUntilExit(), оба конца закрыты
- [ ] снимки (push/pull) прилетают только на main; кэш daemonVersion обновляется на обоих путях

## 5. Restart/селектор
- [ ] structuralHash решает restart vs hot-select; перезапуски через RestartGovernor
- [ ] краш-воотч и бэкофф не сломаны; reset на tun-up edge

## 6. Публичность
- [ ] нет личных путей/email/имён/упоминаний AI/приватных хостов
- [ ] CHANGELOG секция `## v<version>` есть и честная; release-notes не пусты
- [ ] README в релизе совпадает с фактическим поведением кнопок
