#!/bin/bash
# LR-29: оракул «полумёртвого туннеля после сна». Запуск СВОИМ пользователем:
#   sudo bash spike/sleep-test.sh
# Предварительно (в GUI): «остальной трафик» = direct; в любой список,
# привязанный к рабочему серверу, добавить домен РОВНО: www.cloudflare.com
# (списки матчатся domain_suffix — берем ОДИН хост, чтобы прямой зонд
# www.gstatic.com ему не принадлежал).
# Цикл 5 с: зонд «из списка» (cloudflare trace: поле ip= показывает, КТО нёс
# трафик — сервер или домашний WAN) и зонд «вне списка» (gstatic 204).
# Каждые 3 цикла — снимок utun/маршрутов/живости clash_api/UDP-сокетов box.
# Затем pmset sleepnow; после пробуждения — РОВНО POST/5 циклов (пост-окно
# считается циклами, НЕ wall-clock: сон жрёт wall-clock). НИЧЕГО не пишет
# в конфиг и не трогает ядро — только наблюдает.
set -u
# G-2 (ревью 02.12): артефакты этого теста ЛИЧНЫЕ (egress-WAN в probes.csv,
# снимки LAN) — spike/out в .gitignore, в git НЕ коммитить (история spike/out
# вычищена filter-branch 02.12 после G-1); box-лог в выход льётся фильтрованным
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LISTS="/etc/awgapprouter/lists.json"
CHOICE="/etc/awgapprouter/global_choice"
SECRET="/etc/awgapprouter/api.secret"
DLOG="/var/log/awgapprouter-daemon.log"
BLOG="/var/log/awgapprouter-box.log"
OUT="$ROOT/spike/out/sleep-$(date +%Y%m%d-%H%M%S)"
[ "${EUID:-$(id -u)}" = 0 ] || { echo "запусти через sudo: sudo bash $0"; exit 1; }
WHO="${SUDO_USER:-$(id -un)}"
mkdir -p "$OUT" && chown "$WHO" "$OUT"
echo "выход: $OUT"

VIA_HOST="www.cloudflare.com"
DIRECT_URL="https://www.gstatic.com/generate_204"
PRE_CYCLES=12     # 12×5 = 60 с базовой линии
POST_CYCLES=60    # 60×5 = 300 с после wake
CYCLE=5

ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
maskip() { perl -pe 's/\b\d{1,3}(\.\d{1,3}){3}\b/[IP]/g'; }   # как diag-dump.sh

probe_via() {   # → "код|мс|ip|-"
    local f=/tmp/.sleep-probe-trace.$$ t0 t1 code ip
    t0=$(ms)
    curl -s -m 6 -o "$f" "https://$VIA_HOST/cdn-cgi/trace"; code=$?
    t1=$(ms)
    ip=$(sed -n 's/^ip=//p' "$f" 2>/dev/null | head -1)
    rm -f "$f"
    echo "$code|$((t1-t0))|${ip:--}"
}
probe_direct() {   # → "код|мс|http"
    local t0 t1 rc code
    t0=$(ms)
    code=$(curl -s -m 6 -o /dev/null -w '%{http_code}' "$DIRECT_URL"); rc=$?
    t1=$(ms)
    echo "$rc|$((t1-t0))|${code:--}"
}

echo "== префлайт"
# питание — свидетели, а не подстраховка: DarkWake-эпизоды (powernap) в pmset
# -g log могут объяснять «самовосстановление», а PreventSystemSleep=1
# (расшаринг экрана) блокирует даже принудительный sleepnow — тест был бы пустым
{
    echo "model=$(sysctl -n hw.model machdep.cpu.brand_string | tr '\n' ' ')"
    pmset -g custom
    echo '--- assertions ---'
    pmset -g assertions
} > "$OUT/power-settings.txt" 2>&1
if pmset -g assertions | grep -qE '^ *PreventSystemSleep +1'; then
    echo "PreventSystemSleep=1 (кто-то прямо блокирует сон — расшаринг?) — sleepnow не уснёт, тест будет пустым; устрани и перезапусти"
    exit 1
fi
grep -q "$VIA_HOST" "$LISTS" \
    || { echo "домен $VIA_HOST не в списках — добавь его в GUI в список с рабочим сервером, перезапусти"; exit 1; }
CHOICE_NOW=$(cat "$CHOICE" 2>/dev/null || echo direct)
[ "$CHOICE_NOW" = "direct" ] \
    || { echo "«остальной трафик» = $CHOICE_NOW, нужен direct (случай коллеги) — переключи в GUI"; exit 1; }
BV=$(probe_via)
VIA_CODE=${BV%%|*}; rest=${BV#*|}; VIA_MS=${rest%%|*}; VIA_IP=${rest##*|}
DIR_IP=$(curl -s -m 6 https://api.ipify.org || echo '?')
BD=$(probe_direct)
echo "базово: список → curl=$VIA_CODE ip=$VIA_IP (${VIA_MS}ms); прямой WAN=$DIR_IP; gstatic=${BD##*|}"
if [ "$VIA_IP" = "-" ] || [ "$VIA_IP" = "$DIR_IP" ]; then
    echo "СПИСОК НЕ РАБОТАЕТ ДО СНА (trace не грузится или идёт тем же IP, что direct) — сон тестировать бессмысленно; почини список и перезапусти"
    exit 1
fi
BOXPID=$(pgrep -f awgapprouter-box | head -1)
[ -n "$BOXPID" ] || echo "внимание: box не найден"

CSV="$OUT/probes.csv"; echo "epoch,phase,curl_exit,lat_ms,ip_state,d_exit,d_ms,d_http" > "$CSV"
SNAP="$OUT/snapshots.txt"; : > "$SNAP"
snapshot() {
    {
        echo "---- $(date '+%F %T') фаза=$1 box_pid=$(pgrep -f awgapprouter-box | head -1)"
        ifconfig -a 2>/dev/null | grep -E '^utun[0-9]+:|inet ' | head -24
        route -n get default 2>/dev/null | awk '/interface:|gateway:/{print "default:", $1, $2}'
        echo "routes_via_utun=$(netstat -rn -f inet 2>/dev/null | grep -c utun)"
        api=$(curl -s -m 2 -H "Authorization: Bearer $(cat "$SECRET" 2>/dev/null)" http://127.0.0.1:39080/version 2>/dev/null)
        echo "clash_api=${api:-НЕТ ОТВЕТА}"
        bp=$(pgrep -f awgapprouter-box | head -1)
        [ -n "$bp" ] && lsof -nP -iUDP -a -p "$bp" 2>/dev/null | awk 'NR>1{print $8, $9}' | sort | uniq -c | head -6
    } >> "$SNAP" 2>&1
}
cycle() {   # $1 = фаза
    local v d ve vm vip st de dm dh
    v=$(probe_via); d=$(probe_direct)
    ve=${v%%|*}; local r1=${v#*|}; vm=${r1%%|*}; vip=${r1##*|}
    case "$ve" in
        0) if    [ "$vip" = "$VIA_IP"  ]; then st="VIA"
           elif [ "$vip" = "$DIR_IP"   ]; then st="LEAK-DIRECT"
           else st="OTHER-$vip"; fi ;;
        6) st="DEAD-DNS";;
        7|28) st="DEAD";;
        *) st="ERR-$ve";;
    esac
    de=${d%%|*}; local r2=${d#*|}; dm=${r2%%|*}; dh=${r2##*|}
    echo "$(date +%s),$1,$ve,$vm,$st,$de,$dm,$dh" >> "$CSV"
}

summary() {
    pmset -g log 2>/dev/null | grep -Ei 'sleep|wake' | tail -150 > "$OUT/pmset-log.txt"
    tail -c 400000 "$DLOG" 2>/dev/null | maskip > "$OUT/daemon-log.tail"
    # G-1: box-логinfo-уровня содержит посещённые домены и пути процессов —
    # в артефакт только сетевая механика (awg/bind/ошибки), IPv4.masked
    grep -aE 'endpoint/awg|udp bind|ERROR|WARN|FATAL|panic' "$BLOG" 2>/dev/null \
        | tail -c 400000 | maskip > "$OUT/box-log.tail"
    chown -R "$WHO" "$OUT"
    echo; echo "===== СВОДКА ====="
    awk -F, 'NR>1{ n[$2]++; w[$2";"$5]++ }
        END { for (k in n) { printf "%s: %d циклов\n  ", k, n[k];
                  for (j in w) { split(j, a, ";"); if (a[1]==k) printf "%s=%d  ", a[2], w[j] }
                  printf "\n" } }' "$CSV"
    local WAKE
    WAKE=$(awk -F, 'NR>1{ if ($1-prev>90 && prev) print $1; prev=$1 }' "$CSV" | head -1)
    if [ -n "${WAKE:-}" ]; then
        echo "wake ≈ $(date -r "$WAKE" '+%T'). Первые 40 с после wake (DEAD<30с = шум реассоциации Wi-Fi):"
        awk -F, -v w="$WAKE" '$1>=w && $1<w+40 {printf "  +%ds список=%s direct=%s\n", $1-w, $5, $8}' "$CSV"
        echo "Последние 40 с наблюдения (самовосстановление?):"
        tail -8 "$CSV" | awk -F, -v w="$WAKE" '{printf "  +%ds список=%s direct=%s\n", $1-w, $5, $8}'
    else
        echo "разрыва в 90+ с нет — МАШИНА НЕ СПАЛА (или спала <90 с): тест недействителен"
    fi
    echo "артефакты: $OUT (probes.csv, snapshots.txt, pmset-log.txt, *-log.tail)"
}
trap 'echo "прервано на $(date +%T)"; summary; exit 130' EXIT

echo "== базовая линия $((PRE_CYCLES*CYCLE)) с: закрой GUI, ничего не кликай"
for i in $(seq 1 $PRE_CYCLES); do
    cycle PRE
    [ $((i % 3)) -eq 0 ] && snapshot PRE
    sleep "$CYCLE"
done

echo "== СПЛЮМ через 12 с (pmset sleepnow). Будить — крышкой/кнопкой."
for i in 12 9 6 3; do echo "   ...$i"; sleep 3; done
pmset sleepnow
# поток продолжится после пробуждения; разрыв таймстампов в CSV = окно сна
echo "== ПРОСНУЛИСЬ (по часам $(date '+%T')): наблюдаю $((POST_CYCLES*CYCLE)) с, НИЧЕГО не трогая"
for i in $(seq 1 $POST_CYCLES); do
    cycle POST
    [ $((i % 3)) -eq 0 ] && snapshot POST
    sleep "$CYCLE"
done
trap - EXIT
summary
