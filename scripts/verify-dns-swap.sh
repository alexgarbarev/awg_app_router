#!/bin/zsh
# Контрактная проверка патча awg-dns-swap (PUT /dns/swap в Clash API ядра).
# Автономный прогон bin/awgapprouter-box БЕЗ TUN (не нужен root): два
# фейковых UDP-DNS резолвера, минимальный конфиг, матрица сценариев.
# Матрица — контракт патча; менять вместе с контрактом в core-upgrade.
#
# Использование: scripts/verify-dns-swap.sh   (нужен собранный bin/awgapprouter-box)
set -euo pipefail
cd "$(dirname "$0")/.."

API_PORT="${API_PORT:-39781}"          # не конфликтует с боевым 39080
# F-6 (ревью): порты ниже net.inet.ip.portrange.first (49152) — вне ephemeral-
# пула ядра, иначе рандомный сокет может украсть порт и харнес упадёт флэйком.
DNS_A_PORT="${DNS_A_PORT:-45354}"      # резолвер А: 10.53.0.1
DNS_B_PORT="${DNS_B_PORT:-45355}"      # резолвер Б: 10.53.0.2
IP_A=10.53.0.1
IP_B=10.53.0.2
API="http://127.0.0.1:${API_PORT}"

BIN="${BIN:-bin/awgapprouter-box}"
[ -x "$BIN" ] || { echo "ОШИБКА: нет $BIN — сначала scripts/build-core.sh" >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/awg-dns-swap-XXXXXX")
PIDS=()
cleanup() {
    for p in "${PIDS[@]}" ; do kill "$p" 2>/dev/null || true ; done
    rm -rf "$WORK"
}
# F-5 (ревью): при внешнем SIGTERM/INT голый trap EXIT не срабатывает —
# остаются живой python/ядро и $WORK. Выход по сигналу → cleanup в EXIT-ловушке.
trap 'exit 143' TERM
trap 'exit 130' INT
trap cleanup EXIT

# --- фейковый UDP DNS: на A-запрос отдаёт фиксированный IP ---------------
cat > "$WORK/fake_dns.py" <<'PY'
import socket, struct, sys
port, ip = int(sys.argv[1]), sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
while True:
    data, addr = s.recvfrom(4096)
    if len(data) < 18:
        continue
    i = 12
    while i < len(data) and data[i] != 0:
        i += data[i] + 1
    qend = i + 5                      # нулевой лейбл + qtype(2) + qclass(2)
    question = data[12:qend]
    qtype = struct.unpack("!H", data[qend-4:qend-2])[0]
    tid = data[:2]
    if qtype == 1:                    # IN A — фиксируем ответ
        hdr = tid + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0)
        ans = b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 10, 4) + socket.inet_aton(ip)
        s.sendto(hdr + question + ans, addr)
    else:                             # всё остальное — NOERROR пустой
        hdr = tid + struct.pack("!HHHHH", 0x8180, 1, 0, 0, 0)
        s.sendto(hdr + question, addr)
PY
python3 "$WORK/fake_dns.py" "$DNS_A_PORT" "$IP_A" & PIDS+=($!)
python3 "$WORK/fake_dns.py" "$DNS_B_PORT" "$IP_B" & PIDS+=($!)
sleep 0.3
for p in "${PIDS[@]}"; do
    kill -0 "$p" 2>/dev/null || { echo "ОШИБКА: фейковый DNS не поднялся (баг харнеса)" >&2; exit 2; }
done

# --- конфиг ядра: без TUN, без inbounds, Clash API без секрета -----------
cat > "$WORK/config.json" <<JSON
{
  "log": {"level": "warning"},
  "dns": {
    "servers": [
      {"type": "udp", "tag": "dns-a", "server": "127.0.0.1", "server_port": $DNS_A_PORT}
    ],
    "final": "dns-a"
  },
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "experimental": {"clash_api": {"external_controller": "127.0.0.1:${API_PORT}"}}
}
JSON

"$BIN" run -C "$WORK" -D "$WORK" > "$WORK/core.log" 2>&1 &
CORE_PID=$!
PIDS+=($CORE_PID)

# --- хелперы ---------------------------------------------------------------
FAILS=0
ok()   { echo "  ok: $1"; }
bad()  { echo "  FAIL: $1"; FAILS=$((FAILS + 1)); }

# DNS-запрос через ядро; печатает answer-данные одной строкой
dns_query() {
    curl -sS -m 5 "$API/dns/query?name=$1&type=A" \
      | python3 -c 'import json,sys
d = json.load(sys.stdin)
print(" ".join(x.get("data","") for x in d.get("Answer") or []))' 2>/dev/null || true
}

# dns_query с повторами (защита от флэка, не от отсутствия свапа)
query_is() {  # $1=name $2=ожидаемый-ip
    for _ in 1 2 3 4 5; do
        [[ "$(dns_query "$1")" == *"$2"* ]] && return 0
        sleep 0.3
    done
    return 1
}

# PUT /dns/swap <json> — печатает http-код, тело в $WORK/resp.json
# F-4 (ревью): при curl-таймауте -w печатает «000» И exit!=0 цепляет echo 000 —
# склеивался «000\n000», сравнение не срабатывало; head -n1 — страховка.
swap() {
    { curl -sS -m 5 -o "$WORK/resp.json" -w '%{http_code}' \
        -X PUT -H 'Content-Type: application/json' -d "$1" "$API/dns/swap" 2>/dev/null \
      || echo 000; } | head -n1
}

# ждём API
for _ in {1..60}; do
    code=$(curl -sS -m 2 -o /dev/null -w '%{http_code}' "$API/proxies" 2>/dev/null || echo 000)
    [[ "$code" == "200" ]] && break
    kill -0 $CORE_PID 2>/dev/null || { echo "ОШИБКА: ядро упало при старте:" >&2; tail -20 "$WORK/core.log" >&2; exit 2; }
    sleep 0.25
done
if [[ "$code" != "200" ]]; then echo "ОШИБКА: Clash API не поднялся" >&2; tail -20 "$WORK/core.log" >&2; exit 2; fi

echo "== S0: API жив, ядро без TUN =="
CUR=$IP_A   # какой резолвер должен отвечать прямо сейчас (обновляется только при 204)
kill -0 $CORE_PID 2>/dev/null && ok "ядро работает" || bad "ядро мертво"

echo "== S1: до свапа final=dns-a резолвит через резолвер А =="
query_is swap.example.test "$IP_A" && ok "ответ $IP_A" || bad "ожидался $IP_A, получено: $(dns_query swap.example.test)"

echo "== S2: PUT /dns/swap легальный — 204 =="
code=$(swap "{\"tag\":\"dns-a\",\"type\":\"udp\",\"server\":\"127.0.0.1\",\"server_port\":$DNS_B_PORT}")
if [[ "$code" == "204" ]]; then ok "204"; CUR=$IP_B; else bad "ожидался 204, получено $code: $(cat "$WORK/resp.json" 2>/dev/null)"; fi

echo "== S3: после свапа тот же имя резолвится через Б (доказательство hot-swap + ClearCache) =="
query_is swap.example.test "$IP_B" && ok "ответ $IP_B" || bad "ожидался $IP_B, получено: $(dns_query swap.example.test)"

echo "== S4: своп несуществующего tag — 404, окружение не тронуто =="
code=$(swap '{"tag":"ghost","type":"udp","server":"127.0.0.1","server_port":53999}')
[[ "$code" == "404" ]] && ok "404" || bad "ожидался 404, получено $code"
query_is swap.example.test "$CUR" && ok "резолвер цел ($CUR)" || bad "резолвер сломан после 404!"

echo "== S5: неизвестный type — 400, цел =="
code=$(swap '{"tag":"dns-a","type":"nonsense","server":"127.0.0.1","server_port":5353}')
[[ "$code" == "400" ]] && ok "400" || bad "ожидался 400, получено $code"
query_is swap.example.test "$CUR" && ok "резолвер цел ($CUR)" || bad "резолвер сломан после 400!"

echo "== S6: type=fakeip запрещён — 400, цел =="
code=$(swap '{"tag":"dns-a","type":"fakeip"}')
[[ "$code" == "400" ]] && ok "400" || bad "ожидался 400, получено $code"
query_is swap.example.test "$CUR" && ok "резолвер цел ($CUR)" || bad "резолвер сломан!"

echo "== S7: пустой tag / битый JSON — 400 =="
code=$(swap '{"tag":"","type":"udp","server":"127.0.0.1","server_port":5353}')
[[ "$code" == "400" ]] && ok "пустой tag -> 400" || bad "пустой tag: ожидался 400, получено $code"
code=$(swap '{это не json')
[[ "$code" == "400" ]] && ok "битый JSON -> 400" || bad "битый JSON: ожидался 400, получено $code"
query_is swap.example.test "$CUR" && ok "резолвер цел ($CUR)" || bad "резолвер сломан!"

echo "== S8: атомарность — detour на несуществующий outbound: ошибка, СТАРЫЙ резолвер жив =="
code=$(swap "{\"tag\":\"dns-a\",\"type\":\"udp\",\"server\":\"127.0.0.1\",\"server_port\":$DNS_A_PORT,\"detour\":\"ghost-outbound\"}")
[[ "$code" == 4* || "$code" == 5* ]] && ok "код $code" || bad "ожидался 4xx/5xx, получено $code"
query_is swap.example.test "$CUR" && ok "старый резолвер уцелел (атомарность)" || bad "CREATE-fail снёс рабочий резолвер!"

echo "== S9: обратный свап — снова А =="
code=$(swap "{\"tag\":\"dns-a\",\"type\":\"udp\",\"server\":\"127.0.0.1\",\"server_port\":$DNS_A_PORT}")
[[ "$code" == "204" ]] && ok "204" || bad "ожидался 204, получено $code"
query_is swap.example.test "$IP_A" && ok "ответ $IP_A" || bad "ожидался $IP_A, получено: $(dns_query swap.example.test)"

echo "== S10: после всей матрицы API и GET /dns/query живы (нет паник) =="
code=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' "$API/proxies")
[[ "$code" == "200" ]] && ok "/proxies 200" || bad "/proxies вернул $code"
kill -0 $CORE_PID 2>/dev/null && ok "ядро живо" || bad "ядро упало за матрицей"

echo
if (( FAILS > 0 )); then
    echo "ПРОВАЛЕНО ПРОВЕРОК: $FAILS"
    echo "--- последние строки core.log ---"
    tail -30 "$WORK/core.log" || true
    exit 1
fi
echo "ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ (dns-swap контракт)"
