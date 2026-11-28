#!/bin/zsh
# Восстановление vendor-деревьев из upstream (репозиторий их не содержит).
#
# MAJ-3: ПИНЫ. Без фиксированных коммитов сборка «сама меняется» со временем:
# чужой push в main становится нашей сборкой без ревью/чейнджлога — с риском
# для kill switch и с GPL-риском для лицензии. Пином служит коммит, на котором
# собранный ядро-бинарь реально проверен на живых машинах.
#
# Обновление пина — осознанный шаг: пересобрать, прогнать смоук, поменять SHA
# здесь и в Pinned-разделе README в том же коммите.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p vendor

# проверенные пины (обновлять только вместе со смоук-тестом ядра)
AMNEZIA_BOX_URL=https://github.com/amnezia-vpn/amnezia-box
AMNEZIA_BOX_PIN=16724484cfa00d9b2c14d8280dc055564e2e12ba   # 2026-09-10, merge PR #4 (dev)
AMNEZIAWG_GO_URL=https://github.com/amnezia-vpn/amneziawg-go
AMNEZIAWG_GO_PIN=08fe3d33bbb116be09a6183d02609311b8b0c9e8   # 2026-11-16

fetch_pinned() { # fetch_pinned <dir> <url> <sha>
  local dir="$1" url="$2" pin="$3"
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD)" = "$pin" ]; then
    echo "vendor/$(basename "$dir"): на пине"
    return 0
  fi
  echo "vendor/$(basename "$dir"): checkout $pin"
  if [ ! -d "$dir/.git" ]; then
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" remote add origin "$url"
  fi
  # fetch по SHA (GitHub поддерживает want по sha); глубина 1 — только пин
  git -C "$dir" fetch --depth 1 origin "$pin"
  git -C "$dir" checkout -q FETCH_HEAD
  local got
  got="$(git -C "$dir" rev-parse HEAD)"
  if [ "$got" != "$pin" ]; then
    echo "ОШИБКА: vendor/$(basename "$dir") на $got, ожидался $pin" >&2
    return 1
  fi
}

fetch_pinned vendor/amnezia-box   "$AMNEZIA_BOX_URL"   "$AMNEZIA_BOX_PIN"
fetch_pinned vendor/amneziawg-go  "$AMNEZIAWG_GO_URL"  "$AMNEZIAWG_GO_PIN"
# amnezia-box использует amneziawg-go через go.mod replace/псевдо-версии;
# при расхождении — подгонять go.mod на месте.
echo "vendor OK (пины сверены)"
