#!/bin/zsh
# Go-ядро: amnezia-box -> bin/awgapprouter-box
set -euo pipefail
cd "$(dirname "$0")/.."
[ -d vendor/amnezia-box ] || scripts/fetch-vendor.sh
cd vendor/amnezia-box
# Наш патч (tun dns) — часть complete corresponding source по GPL.
# Идемпотентно: не применён — применить; уже применён — молчать;
# не ложится (апстрим уехал) — падать, а не собирать без него:
# бинарь без патча ломает DNS в TUN тихо (ConfigBuilder пишет e["dns"],
# апстрим его игнорит).
PATCH=../../patches/amnezia-box-tun-dns.patch
if git apply --check "$PATCH" 2>/dev/null; then
    git apply "$PATCH"
    echo "патч tun-dns применён"
elif git apply --reverse --check "$PATCH" 2>/dev/null; then
    echo "патч tun-dns уже в дереве"
else
    echo "ОШИБКА: patches/amnezia-box-tun-dns.patch не ложится на текущий пин —" >&2
    echo "апстрим изменил эти места (или добавил своё dns). Не обновлять пин вслепую:" >&2
    echo "смотри скилл core-upgrade (проверка контрактов + смоук)." >&2
    exit 1
fi
GOTOOLCHAIN=local GOWORK=off go build \
  -tags "with_gvisor,with_awg,with_quic,with_utls,with_clash_api,with_dhcp,with_wireguard" \
  -o ../../bin/awgapprouter-box ./cmd/sing-box
codesign --force --sign - ../../bin/awgapprouter-box
ls -l ../../bin/awgapprouter-box
