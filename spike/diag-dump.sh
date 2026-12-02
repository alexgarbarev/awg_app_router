#!/bin/bash
# Диагностический дамп AWGAppRouter (LR-29): для отчётов вида «после сна
# туннель мёртв, трафик не идёт». Только ЧИТАЕТ; НИЧЕГО не меняет, ядро
# не трогает, серверы не переподключает. ВЕРСИОННО НЕЗАВИСИМ: работает и
# на старых сборках без списков (1.1.1) — главный зонд там спрашивает у
# самого ядра (clash API /proxies delay: проходит ли трафик ЧЕРЕЗ СЕРВЕР),
# он не зависит ни от списков, ни от приложений, ни от настроек.
# Запуск на ЗАМЕРШЕМ симптоме (проблема есть прямо сейчас, НИЧЕГО не
# переподключая):   sudo bash diag-dump.sh      (~1.5-5 мин)
# Результат: архив diag-<дата>.tar.gz на Рабочем столе — прислать целиком.
# В архив НЕ попадают: приватные ключи, api.secret, конфиг, посещённые домены;
# все IPv4 (адрес сервера, LAN, gateway) в снимках и логах заменены на [IP].
set -u
WHO="${SUDO_USER:-$(id -un)}"
HOME_DIR=$(dscl . -read "/Users/$WHO" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
[ -n "$HOME_DIR" ] || HOME_DIR="/Users/$WHO"
TS=$(date +%Y%m%d-%H%M%S)
OUT="${DIAG_OUT:-$HOME_DIR/Desktop}/diag-$TS"
[ "${EUID:-$(id -u)}" = 0 ] || { echo "запусти через sudo: sudo bash $0"; exit 1; }
mkdir -p "$OUT" && chown -R "$WHO" "$OUT"
Etc=/etc/awgapprouter
DLOG=/var/log/awgapprouter-daemon.log
BLOG=/var/log/awgapprouter-box.log
API=http://127.0.0.1:39080
SECRET=$(cat "$Etc/api.secret" 2>/dev/null || echo "")
CYCLES=10; CYCLE=5

echo "выход: $OUT"
echo "== 1/5 мета"
{
    sw_vers; sysctl -n hw.model machdep.cpu.brand_string
    echo "uptime: $(uptime)"
    for p in $(pkgutil --pkgs 2>/dev/null | grep -i awg); do pkgutil --pkg-info "$p"; done
    echo "clash_api=$(curl -s -m 3 -H "Authorization: Bearer $SECRET" "$API/version" 2>/dev/null || echo НЕТ_ОТВЕТА)"
    echo "--- pmset custom ---"; pmset -g custom
    echo "--- сон/пробуждение (последние) ---"
    pmset -g log 2>/dev/null | grep -Ei 'sleep |wake |darkwake' | tail -100
} > "$OUT/meta.txt" 2>&1

# --- зонды: (а) туннельные — ядро само гоняет тест через каждый сервер ---
TUN_FILE="$OUT/.tunnels"; : > "$TUN_FILE"   # строк: имя|urlenc-имя
if [ -n "$SECRET" ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$API" "$SECRET" > "$TUN_FILE" 2>/dev/null <<'PY'
import json, sys, urllib.request, urllib.parse
try:
    req = urllib.request.Request(sys.argv[1] + "/proxies",
                                 headers={"Authorization": "Bearer " + sys.argv[2]})
    d = json.load(urllib.request.urlopen(req, timeout=3))
    for name, p in d.get("proxies", {}).items():
        if str(p.get("type", "")).lower() in ("awg", "wireguard"):
            print(f'{name}|{urllib.parse.quote(name, safe="")}')
except Exception:
    pass
PY
fi
NT=$(wc -l < "$TUN_FILE" | tr -d ' ')
if [ "$NT" -gt 0 ]; then
    echo "туннельные зонды (через сервер, запросом ядру): $(cut -d'|' -f1 "$TUN_FILE" | tr '\n' ' ')"
else
    echo "ВНИМАНИЕ: туннельный зонд недоступен (нет API/секрета/python3) — судим по спискам/direct/логам"
fi
# --- (б) доменные зонды: по первому домену включённого списка (новых версий)
HOSTS_FILE="$OUT/.hosts"; : > "$HOSTS_FILE"
if command -v python3 >/dev/null 2>&1; then
    python3 - "$Etc/lists.json" > "$HOSTS_FILE" 2>/dev/null <<'PY'
import json, sys
try:
    for l in json.load(open(sys.argv[1])):
        if l.get("enabled", True) and l.get("domains"):
            print(f'{l.get("name","?")}|{l["domains"][0].lstrip("*.").strip()}')
except Exception:
    pass
PY
fi
[ -s "$HOSTS_FILE" ] || grep -o '"domains" *: *\[ *"[^"]*"' "$Etc/lists.json" 2>/dev/null \
    | sed 's/.*"\([a-z0-9.*-]*\)"$/fallback|\1/; s/^\*\.//' > "$HOSTS_FILE"
NC=$(wc -l < "$HOSTS_FILE" | tr -d ' ')
[ "$NC" -gt 3 ] && { head -3 "$HOSTS_FILE" > "$HOSTS_FILE.t" && mv "$HOSTS_FILE.t" "$HOSTS_FILE"; }
if [ -s "$HOSTS_FILE" ]; then
    echo "доменные зонды:"; sed 's/^/  список «/; s/|/» → /' "$HOSTS_FILE"
else
    echo "списков с доменами нет (старая версия без списков?) — доменных зондов не будет"
fi

ms() { python3 -c 'import time;print(int(time.time()*1000))' 2>/dev/null || date +%s000; }
maskip() { perl -pe 's/\b\d{1,3}(\.\d{1,3}){3}\b/[IP]/g'; }
probe() {  # $1 url [header...] -> "exit|мс|http"
    local t0 t1 rc code
    t0=$(ms); code=$(curl -s -m 6 "$@" -o /dev/null -w '%{http_code}'); rc=$?
    t1=$(ms); echo "$rc|$((t1-t0))|${code:--}"
}
row() {  # epoch,probe + разбор "exit|мс|http" в отдельные колонки
    local name=$1 r=$2 rest
    rest=${r#*|}
    echo "$(date +%s),$name,${r%%|*},${rest%%|*},${rest##*|}"
}
CSV="$OUT/probes.csv"; echo "epoch,probe,curl_exit,lat_ms,http" > "$CSV"
SNAP="$OUT/snapshots.txt"; : > "$SNAP"
snapshot() {
    {
        echo "---- $(date '+%F %T') box_pid=$(pgrep -f awgapprouter-box | head -1)"
        ifconfig -a 2>/dev/null | grep -E '^utun[0-9]+:|inet ' | head -30
        route -n get default 2>/dev/null | awk '/interface:|gateway:/{print "default:", $1, $2}'
        echo "routes_via_utun=$(netstat -rn -f inet 2>/dev/null | grep -c utun)"
        [ -n "$SECRET" ] && echo "clash_api=$(curl -s -m 2 -H "Authorization: Bearer $SECRET" "$API/version" 2>/dev/null || echo НЕТ_ОТВЕТА)"
        bp=$(pgrep -f awgapprouter-box | head -1)
        [ -n "$bp" ] && lsof -nP -iUDP -a -p "$bp" 2>/dev/null | awk 'NR>1{print $8, $9}' | sort | uniq -c | head -8
        echo "--- awg-строки box-лога (последние 15) ---"
        grep "endpoint/awg" "$BLOG" 2>/dev/null | tail -15
    } | maskip >> "$SNAP" 2>&1
}

echo "== 2/5 зонды ${CYCLES}x (ничего не переподключай в это время)"
i=0
while [ "$i" -lt "$CYCLES" ]; do
    i=$((i+1))
    while IFS='|' read -r tname tenc; do   # туннель: ядро шлёт generate_204 через сервер
        [ -n "${tenc:-}" ] || continue
        r=$(curl -s -m 8 -H "Authorization: Bearer $SECRET" \
            "$API/proxies/$tenc/delay?url=http://clients3.google.com/generate_204&timeout=4000")
        case "$r" in
            *'"delay"'*) row "tun:$tname" "0|$(grep -oE '[0-9]+' <<<"$r" | head -1)|OK" >> "$CSV" ;;
            *)            row "tun:$tname" "90|-|FAIL" >> "$CSV" ;;
        esac
    done < "$TUN_FILE"
    while IFS='|' read -r name host; do    # домен списка: обычный клиентский путь
        [ -n "${host:-}" ] || continue
        row "list:$name" "$(probe "https://$host/")" >> "$CSV"
    done < "$HOSTS_FILE"
    row "direct-gstatic" "$(probe "https://www.gstatic.com/generate_204")" >> "$CSV"   # «вне всяких правил»
    [ $((i % 3)) -eq 0 ] && snapshot
    sleep "$CYCLE"
done

echo "== 3/5 конфигурация (обезвреженная)"
{
    for f in mode global_choice enabled off-ack autoconnect; do
        [ -e "$Etc/$f" ] && echo "$f = $(cat "$Etc/$f" 2>/dev/null | head -1)"
    done
    echo "--- списки (имена/вкл/кол-во записей; без содержимого) ---"
    python3 - "$Etc/lists.json" 2>/dev/null <<'PY'
import json, sys
try:
    for l in json.load(open(sys.argv[1])):
        print(f'{l.get("name","?")}: enabled={l.get("enabled",True)} domains={len(l.get("domains",[]))} cidrs={len(l.get("cidrs",[]))} server={l.get("serverID","")}')
except Exception as e:
    print("нет lists.json или не разобрал:", e)
PY
    echo "--- серверы (только имена/вкл; ключи и адреса НЕ выгружаем) ---"
    python3 - "$Etc/servers.json" 2>/dev/null <<'PY'
import json, sys
try:
    for s in json.load(open(sys.argv[1])):
        print(f'name={s.get("name","?")} enabled={s.get("enabled","?")}')
except Exception as e:
    print("нет servers.json или не разобрал:", e)
PY
} > "$OUT/config-safe.txt" 2>&1

echo "== 4/5 логи"
tail -c 2000000 "$DLOG" 2>/dev/null | maskip > "$OUT/daemon-log.tail"
# box-лог — только сетевая механика (awg/bind/ошибки): посещённые домены и
# пути процессов в архив не едут; все IPv4 (адрес сервера, LAN) -> [IP]
grep -aE 'endpoint/awg|udp bind|ERROR|WARN|FATAL|panic' "$BLOG" 2>/dev/null \
    | tail -c 500000 | maskip > "$OUT/box-log.tail"
rm -f "$HOSTS_FILE" "$TUN_FILE"

echo "== 5/5 сводка"
awk -F, 'NR>1{ n[$2]++; ok[$2]+=($5=="OK" || $3==0) } END{ for (k in n)
    printf "  %s: %d/%d успешных\n", k, ok[k], n[k] }' "$CSV"
echo "  трактовка: tun:* падают при живом direct-gstatic = мёртвый туннель"
echo "  (если всё живо — симптом сейчас НЕ воспроизводится, так и напиши)"

ARCH="${DIAG_OUT:-$HOME_DIR/Desktop}/diag-$TS.tar.gz"
chown -R "$WHO" "$OUT" && tar -C "$(dirname "$OUT")" -czf "$ARCH" "diag-$TS" \
    && rm -rf "$OUT" && chown "$WHO" "$ARCH" \
    && echo "готово: пришли файл $ARCH" \
    || echo "ВНИМАНИЕ: архив не собрался, каталог $OUT — пришли его целиком"
