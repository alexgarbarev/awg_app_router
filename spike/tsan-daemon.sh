#!/bin/bash
# LR-28: прогон демона под ThreadSanitizer. Запуск СВОИМ пользователем:
#   bash spike/tsan-daemon.sh
# Что делает: собирает ОТЛАДОЧНЫЙ демон с -sanitize=thread, ставит его
# (туннель упадёт ~на 15 с), ждёт пока ты прокликаешь GUI-мутации, сам
# убивает ядро (симуляция смерти box), собирает TSan-отчёты из
# /var/log/awgapprouter-daemon.log и ОБЯЗАТЕЛЬНО возвращает боевой бинарник
# (trap на любой выход). TSan-отчёты симовленируются офлайн (atos) — здесь
# сырые адреса, это нормально.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"   # G-2: без личных путей в репо
BIN="$ROOT/.build/debug/awgapprouterd"
LIVE="/usr/local/lib/awgapprouter/awgapprouterd"
OUT="$ROOT/spike/out/tsan-$(date +%Y%m%d-%H%M%S)"
LOG="/var/log/awgapprouter-daemon.log"
mkdir -p "$OUT"
echo "выход: $OUT"

[ -f "$LIVE" ] || { echo "боевой демон не найден — странный бокс"; exit 1; }
sudo -v || exit 1
BACKUP="$OUT/awgapprouterd.release"
sudo cp "$LIVE" "$BACKUP"

restore() {
    echo "== ВОЗВРАТ БОЕВОГО ДЕМОНА"
    sudo rm -f "$LIVE" && sudo cp "$BACKUP" "$LIVE" \
        && sudo launchctl kickstart -k system/com.awgapprouter.daemon \
        && echo "боевой возвращён; проверь туннель (иконка/трафик)" \
        || echo "ВНИМАНИЕ: верни вручную: sudo cp $BACKUP $LIVE && sudo launchctl kickstart -k system/com.awgapprouter.daemon"
}
trap restore EXIT

echo "== сборка демона с TSan (debug)"
(cd "$ROOT" && swift build --product awgapprouterd --sanitize=thread) \
    || { echo "сборка не удалась"; trap - EXIT; exit 1; }
cp "$BIN" "$OUT/awgapprouterd.tsan"

echo "== установка TSan-демона (tunnel упадёт ~15 с)"
sudo rm -f "$LIVE" && sudo cp "$BIN" "$LIVE" \
    && sudo launchctl kickstart -k system/com.awgapprouter.daemon || exit 1
sleep 75   # старт ядра, tun, прогрев
pgrep -x awgapprouterd >/dev/null || { echo "TSan-демон не живёт — смотри log"; exit 1; }
BASE=$(sudo wc -l < "$LOG" | tr -d ' ')
echo "лог: baseline $BASE строк"

echo
echo "СЕЙЧАС ТЫ в GUI (окно открыто), по порядку, между действиями ~10 с:"
echo "  1) выключить защиту полностью -> включить"
echo "  2) переключить сервер у одного приложения"
echo "  3) выключить и включить сервер в списке серверов"
echo "  4) «обновить» (принудительный refresh)"
echo "  5) переключить «остальной трафик»"
echo "Сделал — жми Enter."
read -r < /dev/tty

echo "== симуляция смерти ядра (kill box) + 30 с на реанимацию"
BOXPID=$(pgrep -x awgapprouter-box)
[ -n "$BOXPID" ] && sudo kill "$BOXPID"
sleep 45

echo "== ещё 30 с работы в покое (вотчдоги, heartbeat под TSan)"
sleep 30

sudo tail -n +"$((BASE + 1))" "$LOG" > "$OUT/tsan-raw.txt"
N=$(grep -c "ThreadSanitizer" "$OUT/tsan-raw.txt" || true)
echo "==== ИТОГ: TSan-рапортов: $N"
grep -m 6 -A 25 "WARNING: ThreadSanitizer" "$OUT/tsan-raw.txt" | head -160
echo "полный лог: $OUT/tsan-raw.txt (скажи «готово» — рассимволизирую через atos)"
