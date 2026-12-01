#!/bin/zsh
# Честный UI-зонд (LR-8): реальный процесс-приложение — activation, окна,
# NSApp.postEvent через настоящую очередь событий. XCTest этого не даёт (нет
# ранлупа и активации) — его «зелёный» клик-тест врал именно поэтому.
# Выход ≠0 = репро бага. Скриптовый, НЕ XCTest: интеграция в CI — отдельный шаг.
#
# LR-16: запуск через «голый» бинарник из терминала после отказа от runModal
# перестал получать от ОС foreground-права (модалка маскировала: runModal сам
# делал окно key). Честный путь — тот же, что у живого приложения: minimal
# .app-бандл + `open` (LaunchServices). stderr через open не доезжает — зонд
# пишет лог ещё и в файл (--out), он же второй оракул вместе с кодом возврата.
# LSUIElement в бандле СОЗНАТЕЛЬНО нет: agent-приложения `open` не активирует
# (active=false весь прогон), а ключевые чеки проверяют механизмы AppKit
# (key window, responder chain, валидация меню), не иконку в доке.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --build-tests
mkdir -p .build/probe
swiftc -enable-testing \
    -I .build/debug -L .build/debug \
    spike/ui-probe/main.swift \
    .build/debug/AWGAppRouterUI.o \
    .build/debug/AWGAppRouterKit.o \
    -o .build/probe/ui-probe

APP=.build/probe/UIProbe.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/probe/ui-probe "$APP/Contents/MacOS/UIProbe"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>UIProbe</string>
	<key>CFBundleIdentifier</key><string>dev.awg.uiprobe</string>
	<key>CFBundleName</key><string>UIProbe</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0</string>
	<key>CFBundleVersion</key><string>0</string>
</dict>
</plist>
PLIST

LOG=$(mktemp "${TMPDIR:-/tmp}/ui-probe-XXXXXX.log")
rc=0
open -W -n "$APP" --args --out "$LOG" || rc=$?
green=0
grep -q 'ALL OK' "$LOG" && green=1   # без финальной строки (упал/подвис
cat "$LOG"                           # посередине) прогон не зелёный
rm -f "$LOG"
[[ $rc -eq 0 ]] || exit $rc
[[ $green -eq 1 ]] || exit 1
