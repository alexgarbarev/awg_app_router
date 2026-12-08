#!/bin/zsh
# «Куда уходит DNS» — живой разбор симптома «DNS ходит напрямую» + сообщения
# демона «scutil --dns пуст (сбой спавна?) — план DNS не пересматриваем» (D-18).
#
# Только ЧИТАЕТ состояние; НИЧЕГО не меняет: не трогает ядро, маршруты, конфиг.
# Смысл тестов:
#   • КАЖДЫЙ nameserver из системного списка обязан идти в tun — и не-LAN,
#     и LAN-роутер: P-0 держит host-route каждого резолвера намеренно
#     (без этого dns-роли ядра не видят запрос, а на сетях с fakeip-резолвером
#     роутера приложения получают 198.18.x из чужого пула — кейс 1.5.0);
#   • мимо tun по дизайну идут: WG-эндпоинты (петля рукопожатия), loopback/
#     link-local и LAN-адреса, НЕ входящие в nameservers;
#   • произвольный внешний адрес (пробный 8.8.8.8) попадает в tun и без P-0 —
#     auto_route ядра поднимает дефолт через туннель; P-0 — про резолверы;
#   • Keeper перечитывает план не чаще раза в 60 с, и пустой вывод scutil
#     (сбой спавна/хэнг >8 с → вотчдог убивает) ОЗНАЧАЕТ ПРОПУСК цикла:
#     залатать дыру он может не сразу — скрипт отличает «scutil живёт под
#     sudo» от «scutil виснет даже руками» от «fd-голод демона» (EMFILE).
#
# Использование:  sudo zsh scripts/diag-dns-path.sh [NON_LAN [LAN_TARGET]]
#   без аргументов цели берутся из scutil --dns (первый не-LAN / первый LAN);
#   NON_LAN вручную (напр. 8.8.8.8) — учти: если его НЕТ в nameservers системы,
#   прямого пути для него может и не быть в природе (keeper роутит СВОИ).
# Результат: консоль + tar.gz с отчётом на Рабочем столе (НЕ маскирует IP —
# они и есть вывод; в публичные issues архив не выкладывать).
set -u
ROOT=yes; [ "${EUID:-$(id -u)}" = 0 ] || {
    [ "${DIAG_SELFTEST:-}" = 1 ] || { echo "запусти через sudo: sudo zsh $0"; exit 1; }
    ROOT=no; echo "САМОТЕСТ (без root): tcpdump/логи демона будут пропущены"
}
WHO="${SUDO_USER:-$(id -un)}"
HOME_DIR=$(dscl . -read "/Users/$WHO" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
[ -n "$HOME_DIR" ] || HOME_DIR="/Users/$WHO"
TS=$(date +%Y%m%d-%H%M%S)
# RD15-07 (прогон №15): mkdir -p под root на отсутствующем Desktop создал бы
# «Рабочий стол» владельцем root — пользователь теряет запись. Фоллбэк в HOME.
BASE="${DIAG_OUT:-$HOME_DIR/Desktop}"
[ -d "$BASE" ] || BASE="$HOME_DIR"
OUT="$BASE/diag-dns-$TS"
mkdir -p "$OUT" && chown -R "$WHO" "$OUT"
REP="$OUT/report.txt"
Etc=/etc/awgapprouter
DLOG=/var/log/awgapprouter-daemon.log
BLOG=/var/log/awgapprouter-box.log
exec > >(tee "$REP") 2>&1

is_lan() { case "$1" in
    10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|127.*|169.254.*) return 0;;
    *) return 1;; esac; }
rt_if() { /sbin/route -n get "$1" 2>/dev/null | awk '/interface:/ {print $2; exit}'; }

echo "=== 1. контекст ==="
sw_vers -productVersion; echo "uptime: $(uptime)"
DPID=$(pgrep -x awgapprouterd || true); BPID=$(pgrep -x awgapprouter-box || true)
echo "awgapprouterd: pid ${DPID:-НЕТ}  bin $([ -n "$DPID" ] && ps -o comm= -p "$DPID")"
echo "awgapprouter-box: pid ${BPID:-НЕТ}"
[ -f "$Etc/mode" ] && echo "mode: $(cat "$Etc/mode")"
DEFIF=$(rt_if default); echo "маршрут по умолчанию: default via ... ${DEFIF:-НЕТ}"

# tun ядра — интерфейсы utun* с IPv4 (боевой туннель держит адрес ядра)
UTUNS=$(ifconfig | awk '/^utun[0-9]+:/ {ifc=$1} /inet /{if (ifc!="") print ifc}' \
        | sed 's/:$//' | sort -u)
echo "utun с IPv4: ${UTUNS:-нет}"

echo
echo "=== 2. резолверы системы и что говорит маршрут (kernel) ==="
# D-19: где вообще живёт scutil на этой macOS (демон <1.5.2 искал его в
# /usr/bin и не находил -> host-маршруты не применялись никогда)
for c in /usr/sbin/scutil /usr/bin/scutil; do
    [ -x "$c" ] && echo "scutil: ЕСТЬ $c" || echo "scutil: нет $c"
done
SDNS=$(scutil --dns 2>/dev/null || true)
[ -n "$SDNS" ] || echo "!! scutil --dns ПУСТ даже вручную под sudo — системная проблема (mDNSResponder?), не демона"
SRV=$(echo "$SDNS" | awk '/nameserver\[0\]/ {print $3}' | awk '!seen[$0]++')
SRV4=$(echo "$SRV" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)
echo "nameservers: ${SRV4:-НЕТ НИ ОДНОГО}"
for r in ${=SRV4}; do
    lan=no; is_lan "$r" && lan=LAN || lan=не-LAN
    R=$(rt_if "$r")
    exp=В_TUN; case "$r" in 169.254.*|127.*) exp=мимо;; esac
    ok="✘(P-0 не применён?)"
    case "$R" in utun*) [ "$exp" = В_TUN ] && ok=✔;; *) [ "$exp" != В_TUN ] && ok=✔;; esac
    printf '  %-16s [%-5s] route → %-9s ждём:%-6s %s\n' "$r" "$lan" "${R:-НЕТ}" "$exp" "$ok"
done
[ -f "$Etc/dns-routes.json" ] \
    && echo "applied-срез keeper: $(cat "$Etc/dns-routes.json")" \
    || echo "applied-срез keeper: (dns-routes.json нет — ноль роутов)"

echo
echo "=== 3. живость scutil (руками) + fd-голод демона ==="
# тайминг без `timeout` (его нет в macOS): фон + контроль; висящий scutil сам
# объясняет D-18 (вотчдог демона убивает его на 8 с и получает "")
(scutil --dns >/dev/null 2>&1 & P=$!; i=0
 while [ $i -lt 20 ]; do kill -0 $P 2>/dev/null || break; sleep 0.5; i=$((i+1)); done
 kill -9 $P 2>/dev/null; wait $P 2>/dev/null; R=$?
 # RD15-02 (прогон №15) — FALSE по замеру: zsh 5.9 репит детей по SIGCHLD,
 # kill -0 на завершённом процессе НЕ зомби-врёт (/bin/true = 1 итерация)
 echo "scutil: $([ $R = 0 ] && echo "жив, ≤$i×0.5с" || echo "НЕ завершился за 10 с (хэнг! — вотчдог демона бьёт его на 8 с, capture даёт пустоту) rc=$R")") 2>/dev/null
pgrep -x mDNSResponder >/dev/null && echo "mDNSResponder: жив" || echo "!! mDNSResponder НЕ найден"
if [ -n "$DPID" ]; then
    FD=$(lsof -p "$DPID" 2>/dev/null | wc -l | tr -d ' ')
    echo "дескрипторы демона: $FD (ulimit-обычный порог 256 — близко? EMFILE ломает ВСЕ спавны, включая scutil)"
    echo "лимит launchd: $(launchctl limit maxfiles)"
fi

echo
echo "=== 4. прошлое демона: частота D-18 и соседи ==="
if [ -f "$DLOG" ]; then
    echo "scutil-пусто (файл-лог, последние): $(grep -c 'scutil --dns пуст' "$DLOG" 2>/dev/null || echo 0)"
    grep 'scutil --dns пуст' "$DLOG" | tail -3
    echo "dns-резолверы в tun (последние применения плана):"
    grep 'dns-резолверы' "$DLOG" | tail -4
    # RD15-03 (прогон №15): фикс D-19 печатает КИРИЛЛИЦУ («спавн … невозможен»,
    # «не найден») — прежний латиница-grep главное новое свидетельство не ловил
    echo "сбои спавна/EMFILE/ENOENT (все формулировки лога):"
    grep -iE 'too many open files|spawn|fork|спавн|невозможен|не найден' "$DLOG" \
        | grep -v 'scutil --dns пуст' | tail -6
else
    [ "$ROOT" = yes ] && echo "(файл-лога нет — смотрим os_log)"
fi
if [ "$ROOT" = yes ] && command -v log >/dev/null; then
    N18=$(log show --predicate 'process == "awgapprouterd" && eventMessage CONTAINS "scutil --dns пуст"' --last 2h 2>/dev/null | grep -c awgapprouterd); N18=${N18:-0}
    echo "D-18 за 2 часа (os_log): $N18 шт"
fi

echo
echo "=== 5. живой эксперимент (tcpdump + nslookup) ==="
NL="${1:-}"; LT="${2:-}"
for r in ${=SRV4}; do
    [ -n "$NL" ] || { is_lan "$r" || NL=$r; }
    [ -n "$LT" ] || { is_lan "$r" && LT=$r; }
done
[ -n "$NL" ] || { NL=8.8.8.8; echo "!! в системе нет не-LAN резолвера — беру 8.8.8.8 КАК ПРОБУ (он может быть НЕ в плане keeper по определению)"; }
[ -n "$LT" ] || LT=$(/sbin/route -n get default 2>/dev/null | awk '/gateway:/ {print $2; exit}')
echo "цели: не-LAN=$NL  LAN=${LT:-нет}"

CAP=()
ifaces=()
# RD15-01 (прогон №15): tcpdump без trap — класс F-5 (выучен на verify-dns-swap):
# Ctrl-C/kill оставляли root-снизёров писать на диск вечно. CAP объявлен выше.
cleanup() { [ ${#CAP[@]} -gt 0 ] && kill "${CAP[@]}" 2>/dev/null; true; }
trap 'exit 143' TERM
trap 'exit 130' INT
trap cleanup EXIT
for i in ${(f)UTUNS} $(ifconfig | awk '/^en[0-9]+:/ {ifc=$1} /inet /{if (ifc!="") print ifc}' | sed 's/:$//'); do
    [ -n "$i" ] && ifaces+=("$i")
done
if [ "$ROOT" = yes ] && [ ${#ifaces[@]} -gt 0 ]; then
    for i in "${ifaces[@]}"; do
        /usr/sbin/tcpdump -ni "$i" -nn -l 'udp port 53' > "$OUT/cap.$i.txt" 2>&1 &
        CAP+=($!)
    done
    sleep 1
fi
BOFF=0; [ -f "$BLOG" ] && BOFF=$(wc -c < "$BLOG" | tr -d ' ')
probe() { # $1=target $2=label
    [ -n "$1" ] || return 0
    echo "--- nslookup github.com $1 ($2) ---"
    nslookup -timeout=4 -retry=1 github.com "$1" 2>&1 | sed 's/^/    /' | tail -6
    sleep 1
}
probe "$NL" "должен войти в tun"
probe "$LT" "LAN-резолвер — тоже обязан в tun (P-0)"
first=$(echo "$SRV4" | head -1); [ "$first" != "$NL" ] && [ "$first" != "$LT" ] && probe "$first" "основной резолвер системы"
sleep 1
[ ${#CAP[@]} -gt 0 ] && kill "${CAP[@]}" 2>/dev/null

for T in "$NL" "$LT"; do
    [ -n "$T" ] || continue
    hit=""
    for f in "$OUT"/cap.*.txt(N); do
        grep -q " > $T\.53" "$f" 2>/dev/null && { i=$(basename "$f" .txt); hit="$hit ${i#cap.}"; }
    done
    inlist=no; for r in ${=SRV4}; do [ "$r" = "$T" ] && inlist=yes; done
    note=""
    if [ "$inlist" = no ] && [ "$T" = "$NL" ]; then
        note=" (цель НЕ из nameservers — её путь определяет auto_route, не P-0)"
    fi
    if [ -n "$hit" ]; then
        for i in ${(z)hit}; do
            case "$i" in
                utun*) echo "ВЫВОД: запрос к $T замечен на $i — в tun ПОПАДАЕТ ✔$note" ;;
                en*)   echo "ВЫВОД: запрос к $T уходит через $i — НАПРЯМУЮ ✘$note" ;;
            esac
        done
    elif [ "$ROOT" = yes ]; then
        echo "запросов к $T не видно (nslookup не дошёл до сети? вывод пробы выше)"
    fi
done
for f in "$OUT"/cap.*.txt(N); do
    n=$(grep -c ' > ' "$f" 2>/dev/null)   # tcpdump-строки пакетов НЕ содержат 'udp'
    [ "${n:-0}" -gt 0 ] && echo "$(basename "$f" .txt): $n пакетных строк"
done
[ -f "$BLOG" ] && { echo "--- awgapprouter-box.log, дельта прогона ---"; tail -c +$((BOFF+1)) "$BLOG" | grep -iE 'dns|query|github|error|warn' | tail -20; echo "(уровень ядра warning; с включённой «Диагностикой» видны сами DNS-запросы)"; }

echo
echo "=== 6. как читать ==="
cat <<'EOF'
• Каждый nameserver системы (п.2) обязан иметь route → utun* — это P-0,
  ВКЛЮЧАЯ LAN-роутер: запрос обязано видеть ядро (dns-роли/хайджек), иначе
  на сетях с fakeip-резолвером роутера приложения получают 198.18.x из
  чужого пула. Если резолвер на en* ✘ — applied-срез пуст? смотри п.4
  (частота D-18, сбои спавна) и п.3 (хэнг scutil, fd-голод). До v1.5.2
  хост-маршрутов не было ВООБЩЕ (битый путь scutil — D-19) — обнови сборку.
• Мимо tun по дизайну: WG-эндпоинты (петля рукопожатия), loopback/link-local
  и всё, чего нет в nameservers системы.
• Проба «в лоб» к внешнему адресу вне списка идёт путём auto_route (дефолт
  через туннель) — это проверка туннеля как такового, а не P-0.
• Ответ 198.18.0.x + строки «dns: exchange» в дельте box-лога (п.5) —
  главный доказательный след: запрос реально обработало ядро.
EOF

cd "$(dirname "$OUT")" && tar -czf "diag-dns-$TS.tar.gz" "diag-dns-$TS" && chown "$WHO" "diag-dns-$TS.tar.gz"
echo "архив: $(pwd)/diag-dns-$TS.tar.gz — пришли его целиком"
