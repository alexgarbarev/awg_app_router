#!/bin/bash
# Живая приёмка, шаг 17.5 (R-1 + R-3): снятие остатков перехвата DNS на буте.
# Запускается под sudo целиком, пароль подаётся на stdin один раз.
set -u
# дать демону отбутиться после переустановки: его boot не должен снять
# подставное правило раньше шага 3
sleep 3
cd "$(dirname "$0")"
OUT=results
mkdir -p "$OUT"

cp -p /etc/pf.conf /tmp/pf.conf.bak
# Выход в любом случае возвращает машину к исходному состоянию: файл и
# активный ruleset из него (если демон не успел снять подставное правило).
cleanup() {
    cp -p /tmp/pf.conf.bak /etc/pf.conf 2>/dev/null || true
    pfctl -f /etc/pf.conf >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== 1. загружаю ruleset с правилом нашей формы (адрес TEST-NET, трафик не задевается) =="
RULE='pass out quick on en8 route-to (lo0 127.0.0.1) proto { udp, tcp } from any to 192.0.2.1 port 53 user _mdnsresponder'
{ cat /tmp/pf.conf.bak; printf '%s\n' "$RULE"; } > /tmp/awg-17.5.conf
if ! pfctl -nf /tmp/awg-17.5.conf 2>/tmp/awg-17.5-nf.err; then
    echo "!! вариант с lo0 не прошёл проверку:"
    cat /tmp/awg-17.5-nf.err
    IP=$(ipconfig getifaddr en8 2>/dev/null || true)
    if [ -z "$IP" ]; then echo "!! адрес en8 неизвестен — останавливаюсь, ничего не меняя"; exit 1; fi
    RULE="pass out quick on en8 route-to (en8 $IP) proto { udp, tcp } from any to 192.0.2.1 port 53 user _mdnsresponder"
    { cat /tmp/pf.conf.bak; printf '%s\n' "$RULE"; } > /tmp/awg-17.5.conf
    pfctl -nf /tmp/awg-17.5.conf || { echo "!! и вариант с en8 не прошёл — останавливаюсь"; exit 1; }
fi
pfctl -f /tmp/awg-17.5.conf || { echo "!! ruleset не загружен"; exit 1; }
pfctl -sr 2>&1 | grep -nE 'route-to|block drop|port = 53' > $OUT/17.5-pf-before.txt
cat $OUT/17.5-pf-before.txt

echo "== 2. ломаю /etc/pf.conf =="
printf 'garbage\n' > /etc/pf.conf

echo "== 3. перезапускаю демон (boot: снятие остатков) =="
launchctl kickstart -k system/com.awgapprouter.daemon || echo "!! kickstart не удался"
sleep 12
pfctl -sr 2>&1 | grep -nE 'route-to|block drop|port = 53' > $OUT/17.5-pf-broken.txt
cat $OUT/17.5-pf-broken.txt

echo "== 4. возвращаю /etc/pf.conf и жду 80 с (повтор в .off с backoff) =="
cp -p /tmp/pf.conf.bak /etc/pf.conf
sleep 80
pfctl -sr 2>&1 | grep -nE 'route-to|block drop|port = 53' > $OUT/17.5-pf-after.txt
cat $OUT/17.5-pf-after.txt
echo "== 5. лог демона: DNS-перехват (последние строки) =="
grep -E 'DNS-перехват' /var/log/awgapprouter-daemon.log | tail -8 | cut -c1-200
echo "== шаг 17.5 завершён =="
