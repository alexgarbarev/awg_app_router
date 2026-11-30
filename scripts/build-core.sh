#!/bin/zsh
# Go-ядро: amnezia-box -> bin/awgapprouter-box
set -euo pipefail
cd "$(dirname "$0")/.."
[ -d vendor/amnezia-box ] || scripts/fetch-vendor.sh
cd vendor/amnezia-box
# Наши патчи — часть complete corresponding source по GPL.
# Идемпотентно: не применён — применить; уже применён — молчать;
# не ложится (апстрим уехал) — падать, а не собирать без него:
# бинарь без tun-dns ломает DNS в TUN тихо (ConfigBuilder пишет e["dns"],
# апстрим его игнорит); без dns-swap daemon не сможет делать hot-переключение
# резолверов (PUT /dns/swap -> 404); без process-chain конфиг с правилами
# «включая дерево процессов» падает на загрузке (unknown field process_chain_regex).
for PATCH in ../../patches/amnezia-box-tun-dns.patch ../../patches/awg-dns-swap.patch ../../patches/awg-process-chain.patch; do
    if git apply --check "$PATCH" 2>/dev/null; then
        git apply "$PATCH"
        echo "патч $(basename "$PATCH") применён"
    elif git apply --reverse --check "$PATCH" 2>/dev/null; then
        echo "патч $(basename "$PATCH") уже в дереве"
    else
        echo "ОШИБКА: $(basename "$PATCH") не ложится на текущий пин —" >&2
        echo "апстрим изменил эти места (или добавил своё). Не обновлять пин вслепую:" >&2
        echo "смотри скилл core-upgrade (проверка контрактов + смоук)." >&2
        exit 1
    fi
done
# F-8 (ревью): побайтовая воспроизводимость (обещание README + GPL CSS)
# держится только на том же Go: GOTOOLCHAIN=local запрещает авто-скачивание,
# но версию не сверяет. Пин тут — предупреждение, не блок (собирать другим Go
# можно, просто sha не совпадёт с релизным).
GO_PIN=go1.27.4
go version | grep -q "$GO_PIN " || \
    echo "ПРЕДУПРЕЖДЕНИЕ: Go не $GO_PIN — побайтовая сходимость с релизным бинарём не гарантирована" >&2
GOTOOLCHAIN=local GOWORK=off go build \
  -tags "with_gvisor,with_awg,with_quic,with_utls,with_clash_api,with_dhcp,with_wireguard" \
  -o ../../bin/awgapprouter-box ./cmd/sing-box
codesign --force --sign - ../../bin/awgapprouter-box
ls -l ../../bin/awgapprouter-box
