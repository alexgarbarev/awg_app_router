#!/usr/bin/env bash
# Готовит материалы для въедливого ревьюера: дифф + ПОЛНЫЕ копии ключевых
# файлов на указанный ref + машинные проверки обязательных операций.
# Использование: stage-review.sh [diff-range] [ref-для-файлов]
# По умолчанию: range=v<prev-tag>..HEAD, ref=HEAD. Результат: spike/review/<ts>/
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

PREV="$(git describe --tags --abbrev=0 HEAD^ 2>/dev/null || echo HEAD~1)"
RANGE="${1:-$PREV..HEAD}"
REF="${2:-HEAD}"
OUT="spike/review/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT/files"

git diff "$RANGE" > "$OUT/diff.patch"

FILES=(
  Resources/install-privileged.sh
  Resources/com.awgapprouter.daemon.plist
  Sources/AWGAppRouterKit/Version.swift
  Sources/AWGAppRouterKit/DaemonState.swift
  Sources/AWGAppRouterKit/XPCProtocol.swift
  Sources/AWGAppRouterKit/ControlKey.swift
  Sources/AWGAppRouterKit/Paths.swift
  Sources/AWGAppRouterKit/ConfigBuilder.swift
  Sources/AWGAppRouterKit/RestartGovernor.swift
  Sources/AWGAppRouter/AppDelegate.swift
  Sources/AWGAppRouterUI/DaemonClient.swift
  Sources/AWGAppRouterUI/Store.swift
  Sources/AWGAppRouterUI/MainViewController.swift
  Sources/AWGAppRouterUI/SettingsWindow.swift
  Sources/AWGAppRouterUI/DiagnosticsWindow.swift
  Sources/awgapprouterd/main.swift
  Sources/awgapprouterd/DaemonXPC.swift
  Sources/awgapprouterd/Supervisor.swift
  Sources/awgapprouterd/PFFirewall.swift
  scripts/release.sh
  scripts/build-app.sh
  scripts/build-core.sh
  scripts/fetch-vendor.sh
  patches/amnezia-box-tun-dns.patch
  patches/awg-dns-swap.patch
  patches/awg-process-chain.patch
  scripts/verify-dns-swap.sh
  scripts/test-core.sh
  Tests/AWGAppRouterKitTests/ConfigReferenceTests.swift
  CHANGELOG.md
)
# F-12 (ревью): ядро чек-листа + ВСЁ изменённое в диапазоне (структурная полнота)
while IFS= read -r f; do FILES+=("$f"); done < <(
    git diff --name-only "$RANGE" | grep -E '\.(swift|sh|plist|md)$' || true)
for f in "${FILES[@]}"; do
  mkdir -p "$OUT/files/$(dirname "$f")"
  if git cat-file -e "$REF:$f" 2>/dev/null; then
    git show "$REF:$f" > "$OUT/files/$f"
  else
    echo "MISSING in $REF" > "$OUT/files/$f.missing"
  fi
done

C="$OUT/machine-checks.txt"
chk() { # chk <что> <файл-в-снапшоте> <ERE> <мин-кол-во>
  local n
  n=$(grep -cE "$3" "$OUT/files/$2" 2>/dev/null) || true
  if [ "${n:-0}" -ge "$4" ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1 (найдено ${n:-0}, нужно ≥$4)"
  fi
}
chk_abs() { # chk_abs <что> <файл-в-снапшоте> <ERE-анти-паттерн> — PASS если 0 вхождений
  local n
  n=$(grep -cE "$3" "$OUT/files/$2" 2>/dev/null) || true
  if [ "${n:-0}" -eq 0 ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1 (найдено $n, нужно 0)"
  fi
}
{
  echo "== машинные проверки обязательных операций (ref: $REF) =="
  chk "установщик копирует awgapprouterd"  Resources/install-privileged.sh 'install -m 0755 .*/awgapprouterd\b'      1
  chk "установщик копирует awgapprouter-box" Resources/install-privileged.sh 'install -m 0755 .*/awgapprouter-box\b'   1
  chk "установщик ставит plist"             Resources/install-privileged.sh 'com\.awgapprouter\.daemon\.plist'          1
  chk "установщик снимает карантин"         Resources/install-privileged.sh 'com\.apple\.quarantine'                    1
  chk "установщик делает bootout"           Resources/install-privileged.sh 'launchctl bootout'                           1
  chk "установщик делает bootstrap"         Resources/install-privileged.sh 'launchctl bootstrap'                         1
  chk "установщик: strict mode"             Resources/install-privileged.sh 'set -euo pipefail'                           1
  chk "установщик сверяет подпись (verify)" Resources/install-privileged.sh 'codesign --verify'                           2
  chk "демон штампует версию"               Sources/awgapprouterd/Supervisor.swift  'daemonVersion:'                          1
  chk "Version.swift: три версии"           Sources/AWGAppRouterKit/Version.swift   '^public let (appReleaseVersion|daemonVersion|minDaemonVersion)' 3
  chk "GUI: порог minDaemonVersion"       Sources/AWGAppRouterUI/DaemonClient.swift 'daemonVersionOlderThan\('              1
  chk "release.sh: флаг --daemon"          scripts/release.sh                        '\-\-daemon'                            1
  # anti-patterns: плохое отсутствие обязательно (0 вхождений)
  chk_abs "staging НЕ в общий /tmp"        Sources/AWGAppRouterUI/DaemonClient.swift '"/tmp/awgapprouter-install'
  chk "fetch-vendor: пины по SHA"          scripts/fetch-vendor.sh                 '_PIN=[0-9a-f]{40}'                     2
  chk "DaemonXPC: гейт authenticated"      Sources/awgapprouterd/DaemonXPC.swift   'guard authenticated'                   4
  chk "демон: post-checks"                 Resources/install-privileged.sh          'post-check|ПОСТ-ПРОВЕРКА'            1
  # v1.0.7 (баг в бою 28.11): bounce осиротевшего ядра со старым секретом —
  # обе точки (chain-selection + tick-watchdog) обязаны быть
  chk "апгрейд: bounce ядра-зомби (2 точки)" Sources/awgapprouterd/Supervisor.swift 'bounce: API ядра|bounce: ядро не признаёт секрет' 2
  # GPL-воспроизводимость: наш патч к ядру обязан лежать в репо и применяться
  # сборкой (иначе «complete corresponding source» — вранье, а чистая сборка
  # даёт бинарь с тихо сломанным DNS в TUN)
  chk "ядро: наш патч в репо"               patches/amnezia-box-tun-dns.patch      '^diff --git'                 4
  chk "ядро: dns-swap патч в репо"          patches/awg-dns-swap.patch             '^diff --git'                 2
  chk "ядро: process-chain патч в репо"     patches/awg-process-chain.patch        '^diff --git'                 5
  chk "ядро: юниты пропатченного дерева"    scripts/test-core.sh                   'go test'                     1
  chk "ядро: контракт-харнес dns-swap"      scripts/verify-dns-swap.sh             'dns/swap'                    3
  chk "ядро: сборка применяет патч"         scripts/build-core.sh                  'git apply'                   2
  chk "конфиг: страж ссылок на теги (F-2)"  Tests/AWGAppRouterKitTests/ConfigReferenceTests.swift 'висячий'      5
  chk "конфиг: independent_cache включён"   Sources/AWGAppRouterKit/ConfigBuilder.swift '"independent_cache": true' 1
  chk "демон: hot-пара свап→селектор (⑥)"     Sources/awgapprouterd/Supervisor.swift  'roleSwapPlan'             1
  chk "демон: PUT /dns/swap вызывается"       Sources/awgapprouterd/Supervisor.swift  '/dns/swap'                  1
} > "$C"

# N-5 (ревью): поведенческая проверка — python-блок сидов установщика должен
# компилироваться (ast.parse). Присутствие строк ещё ничего не значит.
SEED_PY="$(awk "/<<'PY'/{f=1;next} /^PY\$/{f=0} f" Resources/install-privileged.sh)"
if [ -n "$SEED_PY" ] && printf '%s' "$SEED_PY" | python3 -c 'import ast,sys; ast.parse(sys.stdin.read())' 2>/dev/null; then
  echo "PASS  python-сид: компилируется (ast.parse)" >> "$C"
else
  echo "FAIL  python-сид: не компилируется или блок не найден" >> "$C"
fi

# F-8 (ревью ⑨): grep-naleпки не доказывают, что тесты зелёные — реальные
# прогоны с логом рядом с machine-checks. Дорого по времени — и правильно,
# ритуал перед ревью, не в цикле правок.
if [ -d vendor/amnezia-box ]; then
  if scripts/test-core.sh > "$OUT/test-core.log" 2>&1; then
    echo "PASS  прогон: go-юниты пропатченного дерева (test-core.log)" >> "$C"
  else
    echo "FAIL  прогон: go-юниты пропатченного дерева — см. $OUT/test-core.log" >> "$C"
  fi
else
  echo "SKIP  прогон: go-юниты (нет vendor/amnezia-box — fetch-vendor+build-core)" >> "$C"
fi
if swift test --filter 'AWGAppRouterKitTests' > "$OUT/swift-kit.log" 2>&1; then
  echo "PASS  прогон: swift Kit-набор (swift-kit.log)" >> "$C"
else
  echo "FAIL  прогон: swift Kit-набор — см. $OUT/swift-kit.log" >> "$C"
fi
# G-2 (финальное ревью 1.3.0): swift test --filter до UI-таргета не доводит
# («Executed 0 tests» выглядел зелёным) — UI обязателен отдельным прогоном
swift build --build-tests > "$OUT/swift-build.log" 2>&1
if xcrun xctest "$(swift build --show-bin-path 2>/dev/null)/AWGAppRouterUITests.xctest" \
     > "$OUT/swift-ui.log" 2>&1 \
   && grep -qE 'Executed [1-9][0-9]* tests, with 0 failures' "$OUT/swift-ui.log"; then
  echo "PASS  прогон: swift UI-набор непустой и зелёный (swift-ui.log)" >> "$C"
else
  echo "FAIL  прогон: swift UI-набор — см. $OUT/swift-ui.log" >> "$C"
fi

# REVIEW-PROMPT: то, что основной агент передаёт субагенту одним куском
cat > "$OUT/REVIEW-PROMPT.txt" <<EOF
Проведи въедливый ревью по снапшоту каталога $OUT (файлы — полная версия на ref $REF).
Диапазон диффа: $RANGE. Чек-лист риск-зон: .opencode/skills/release-review/references/checklist.md
(пройтись по всем разделам). Дифф: $OUT/diff.patch. Машинные-чеки (подсказка): $OUT/machine-checks.txt
Реальные прогоны тестов (не греп): $OUT/test-core.log и $OUT/swift-kit.log, если есть.
Формат ответа — по твоей системе: чек-лист PASS/FAIL, таблица находок, «чего я не увидел».
EOF

echo "снапшот: $OUT"
echo "диапазон: $RANGE (файлы на $REF)"
grep -c '^FAIL' "$C" | xargs -I{} echo "машинные-чеки FAIL: {} (детали: $C)"
