#!/bin/bash
# Живая приёмка, шаг 17.4 (Q-6): чужое правило с route-to без порта 53 — не наше.
# Запускается под sudo целиком, пароль подаётся на stdin один раз.
set -u
cd "$(dirname "$0")"
OUT=results
mkdir -p "$OUT"

MODE=$(tr -d '[:space:]' < /etc/awgapprouter/mode 2>/dev/null || true)
echo "режим демона: ${MODE:-неизвестен}"
[ "$MODE" = off ] || { echo "!! шаг 17.4 требует выключенной защиты (режим off) — останавливаюсь"; exit 1; }

cleanup() {
    pfctl -f /etc/pf.conf >/dev/null 2>&1 || true
}
trap cleanup EXIT

FOREIGN='pass out quick on lo0 route-to (lo0 127.0.0.1) inet proto tcp from any to 192.0.2.1 port 80'
{ cat /etc/pf.conf; printf '%s\n' "$FOREIGN"; } > /tmp/pf-foreign.conf

echo "== 1. загружаю ruleset с чужим правилом (route-to, порт 80, адрес TEST-NET) =="
if ! pfctl -nf /tmp/pf-foreign.conf 2>/tmp/pf-foreign-nf.err; then
    echo "!! правило не прошло проверку:"; cat /tmp/pf-foreign-nf.err; exit 1
fi
pfctl -f /tmp/pf-foreign.conf || { echo "!! ruleset не загружен"; exit 1; }
pfctl -sr 2>&1 | grep -nE 'route-to' > $OUT/17.4-pf-before.txt
cat $OUT/17.4-pf-before.txt

echo "== 2. убиваю демон (SIGKILL) и жду рестарта launchd =="
MARK=$(wc -l < /var/log/awgapprouter-daemon.log | tr -d ' ')
OLD=$(pgrep -x awgapprouterd | head -1)
echo "pid до: ${OLD:-нет}"
[ -n "$OLD" ] && kill -9 "$OLD"
NEW=""
for i in $(seq 1 40); do
    sleep 1
    P=$(pgrep -x awgapprouterd | head -1)
    if [ -n "$P" ] && [ "$P" != "$OLD" ]; then NEW="$P"; break; fi
done
echo "pid после: ${NEW:-не поднялся}"
sleep 5

echo "== 3. снимок pf после рестарта демона =="
pfctl -sr 2>&1 | grep -nE 'route-to' > $OUT/17.4-pf-after.txt
cat $OUT/17.4-pf-after.txt
[ -s $OUT/17.4-pf-after.txt ] || echo "!! чужое правило исчезло из pf"

echo "== 4. лог демона после убийства =="
tail -n +$((MARK + 1)) /var/log/awgapprouter-daemon.log | grep -vE 'xpc (←|⇒) status' | cut -c1-200 | head -40
echo "строк «правила прошлой жизни сняты»: $(tail -n +$((MARK + 1)) /var/log/awgapprouter-daemon.log | grep -c 'правила прошлой жизни сняты')"

echo "== 5. возвращаю родной ruleset =="
pfctl -f /etc/pf.conf
echo "== шаг 17.4 завершён =="
