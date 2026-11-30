#!/bin/zsh
# Go-тесты пропатченного дерева: процесс-цепочка (коллектор/обход/кэш) и
# rule-предмет process_chain_regex — часть продукта, их гоняем до смоука.
# Живые контракты (PUT /dns/swap, цепочка через TUN) — verify-dns-swap.sh и
# утренний смоук (docs/live-verification.md), тут только юниты без root.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -d vendor/amnezia-box ] || scripts/fetch-vendor.sh
cd vendor/amnezia-box
for PATCH in ../../patches/*.patch; do
    if ! git apply --reverse --check "$PATCH" 2>/dev/null; then
        echo "ОШИБКА: $(basename "$PATCH") не в дереве — сначала scripts/build-core.sh" >&2
        exit 1
    fi
done
GOTOOLCHAIN=local GOWORK=off go test ./common/process/ ./route/rule/ ./option/ ./route/
