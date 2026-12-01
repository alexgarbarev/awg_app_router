#!/bin/zsh
# Честный UI-зонд (LR-8): реальный процесс-приложение — activation, runModal,
# NSApp.postEvent через настоящую очередь событий. XCTest этого не даёт (нет
# ранлупа и активации) — его «зелёный» клик-тест врал именно поэтому.
# Выход ≠0 = репро бага. Скриптовый, НЕ XCTest: интеграция в CI — отдельный шаг.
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
.build/probe/ui-probe
