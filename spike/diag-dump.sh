#!/bin/bash
# Диагностический дамп AWGAppRouter (LR-29): для отчётов вида «после сна
# трафик из списка не идёт, вне списка — идёт». Только ЧИТАЕТ всё; НИЧЕГО
# не меняет, ядро не трогает, серверы не переподключает. Работает на любой
# установленной версии (файлы которых нет — просто пропускаются).
# Запуск на ЗАМЕРШЕМ состоянии (симптом прямо сейчас есть, НИЧЕГО не
# переподключая):   sudo bash diag-dump.sh
#result: архив diag-<дата>.tar.gz на Рабочем столе — прислать его целиком.
# В архив НЕ попадают: приватные ключи серверов, api.secret, конфиг целиком.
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
CYCLES=12; CYCLE=5

echo "выход: $OUT"
echo "== 1/5 мета"
{
    sw_vers; sysctl -n hw.model machdep.cpu.brand_string
    echo "uptime: $(uptime)"
    pkgutil --pkgs 2>/dev/null | grep -i awg || echo "pkg awg не найден (ручная установка?)"
    echo "--- pmset custom ---"; pmset -g custom
    echo "--- сон/пробуждение (последние) ---"
    pmset -g log 2>/dev/null | grep -Ei 'sleep |wake |darkwake' | tail -100
} > "$OUT/meta.txt" 2>&1

# хосты-зонды: по одному домену из каждого ВКЛЮЧЕННОГО списка с доменами
HOSTS_FILE="$OUT/.hosts"
python3 - "$Etc/lists.json" > "$HOSTS_FILE" 2>/dev/null <<'PY'
import json, sys
try:
    for l in json.load(open(sys.argv[1])):
        if l.get("enabled", True) and l.get("domains"):
            d = l["domains"][0].lstrip("*").lstrip(".")
            print(f'{l.get("name","?")}|{d}')
except Exception:
    pass
PY
if [ ! -s "$HOSTS_FILE" ]; then   # python3 нет — грубый regex-фолбэк
    grep -o '"domains" *: *\[ *"[^"]*"' "$Etc/lists.json" 2>/dev/null \
        | sed 's/.*"\([a-z0-9.*-]*\)"$/fallback|\1/; s/^\*\.//' > "$HOSTS_FILE"
    echo "python3 не сработал, хосты подобраны regex'ом — проверь список ниже"
fi
NCOUNT=$(wc -l < "$HOSTS_FILE" | tr -d ' ')
[ "$NCOUNT" -gt 3 ] && { head -3 "$HOSTS_FILE" > "$HOSTS_FILE.t" && mv "$HOSTS_FILE.t" "$HOSTS_FILE"; NCOUNT=3; }
echo "списки к зонду:"; sed 's/^/  список «/; s/|/» → /' "$HOSTS_FILE"
[ "$NCOUNT" -eq 0 ] && echo "ВНИМАНИЕ: ни одного включённого списка с доменами — зонд будет только прямой"

ms() { python3 -c 'import time;print(int(time.time()*1000))' 2>/dev/null || date +%s000; }
probe() {  # $1 url -> "exit|мс|http"
    local t0 t1 rc code
    t0=$(ms); code=$(curl -s -m 6 -o /dev/null -w '%{http_code}' "$1"); rc=$?
    t1=$(ms); echo "$rc|$((t1-t0))|${code:--}"
}
CSV="$OUT/probes.csv"; echo "epoch,probe,curl_exit,lat_ms,http" > "$CSV"
SNAP="$OUT/snapshots.txt"; : > "$SNAP"
snapshot() {
    {
        echo "---- $(date '+%F %T') box_pid=$(pgrep -f awgapprouter-box | head -1)"
        ifconfig -a 2>/dev/null | grep -E '^utun[0-9]+:|inet ' | head -30
        route -n get default 2>/dev/null | awk '/interface:|gateway:/{print "default:", $1, $2}'
        echo "routes_via_utun=$(netstat -rn -f inet 2>/dev/null | grep -c utun)"
        [ -f "$Etc/api.secret" ] && echo "clash_api=$(curl -s -m 2 -H "Authorization: Bearer $(cat "$Etc/api.secret")" http://127.0.0.1:39080/version 2>/dev/null || echo НЕТ_ОТВЕТА)"
        bp=$(pgrep -f awgapprouter-box | head -1)
        [ -n "$bp" ] && lsof -nP -iUDP -a -p "$bp" 2>/dev/null | awk 'NR>1{print $8, $9}' | sort | uniq -c | head -8
        echo "--- awg-строки box-лога (последние 15) ---"
        grep "endpoint/awg" "$BLOG" 2>/dev/null | tail -15
    } >> "$SNAP" 2>&1
}

echo "== 2/5 зонды ${CYCLES}x${CYCLE}с (ничего не переподключай в это время)"
i=0
while [ "$i" -lt "$CYCLES" ]; do
    i=$((i+1))
    while IFS='|' read -r name host; do
        [ -n "${host:-}" ] || continue
        r=$(probe "https://$host/")
        echo "$(date +%s),list:$name,${r%%|*},${r#*|}" >> "$CSV"
    done < "$HOSTS_FILE"
    r=$(probe "https://www.gstatic.com/generate_204")
    echo "$(date +%s),direct-gstatic,${r%%|*},${r#*|}" >> "$CSV"
    [ $((i % 3)) -eq 0 ] && snapshot
    sleep "$CYCLE"
done

echo "== 3/5 конфигурация (обезвреженная)"
{
    for f in mode global_choice enabled off-ack autoconnect; do
        [ -e "$Etc/$f" ] && echo "$f = $(cat "$Etc/$f" 2>/dev/null | head -1)"
    done
    echo "--- списки (имена/вкл/кол-во доменов; без содержимого) ---"
    python3 - "$Etc/lists.json" 2>/dev/null <<'PY'
import json, sys
try:
    for l in json.load(open(sys.argv[1])):
        print(f'{l.get("name","?")}: enabled={l.get("enabled",True)} domains={len(l.get("domains",[]))} cidrs={len(l.get("cidrs",[]))} server={l.get("serverID","")}')
except Exception as e:
    print("не разобрал lists.json:", e)
PY
    echo "--- серверы (имена/вкл/тип; ключи и адреса НЕ выгружаем) ---"
    python3 - "$Etc/servers.json" 2>/dev/null <<'PY'
import json, sys
try:
    for s in json.load(open(sys.argv[1])):
        print(f'name={s.get("name","?")} enabled={s.get("enabled","?")}')
except Exception as e:
    print("не разобрал servers.json:", e)
PY
} > "$OUT/config-safe.txt" 2>&1

echo "== 4/5 логи"
tail -c 2000000 "$DLOG" > "$OUT/daemon-log.tail" 2>/dev/null
tail -c 2000000 "$BLOG" > "$OUT/box-log.tail" 2>/dev/null
rm -f "$HOSTS_FILE"

echo "== 5/5 сводка"
awk -F, 'NR>1{ n[$2]++; ok[$2]+=($3==0) } END{ for (k in n)
    printf "  %s: %d/%d успешных\n", k, ok[k], n[k] }' "$CSV"
echo "  (симптом коллеги = «list:*» падают, direct-gstatic живой;"
echo "   если всё живо — симптом в данный момент НЕ воспроизводится, так и напиши)"

ARCH="${DIAG_OUT:-$HOME_DIR/Desktop}/diag-$TS.tar.gz"
chown -R "$WHO" "$OUT" && tar -C "$(dirname "$OUT")" -czf "$ARCH" "diag-$TS" \
    && rm -rf "$OUT" && chown "$WHO" "$ARCH" \
    && echo "готово: пришли файл $ARCH" \
    || echo "ВНИМАНИЕ: архив не собрался, каталог $OUT — пришли его целиком"
