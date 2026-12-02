#!/bin/zsh
# Полное удаление привилегированной части + снятие всех наших pf-артефактов.
set -euo pipefail
launchctl bootout system/com.awgapprouter.daemon 2>/dev/null || true
launchctl bootout system/com.approuter.daemon 2>/dev/null || true   # следы до ренойма
rm -f /Library/LaunchDaemons/com.awgapprouter.daemon.plist
rm -f /Library/LaunchDaemons/com.approuter.daemon.plist
rm -rf /usr/local/lib/awgapprouter
rm -rf /usr/local/lib/approuter
# tun может остаться до смерти процесса — убираем маршруты штатно
pkill -x awgapprouter-box 2>/dev/null || true
pkill -x approuter-box 2>/dev/null || true
# если наш аварийный блок всё ещё активен — вернуть родной ruleset
if pfctl -sr 2>/dev/null | grep -q "block drop out quick inet"; then
  pfctl -f /etc/pf.conf
  echo "pf: снят аварийный блок, загружен родной /etc/pf.conf"
fi
rm -f /etc/awgapprouter/pf-active.rules /etc/awgapprouter/enabled
# в profile.conf — приватный ключ: не оставлять нигде
rm -rf /etc/awgapprouter
rm -rf /etc/approuter 2>/dev/null || true                      # до ренойма
rm -f /var/log/awgapprouter-daemon.log /var/log/awgapprouter-box.log
rm -f /var/log/approuter-daemon.log /var/log/approuter-box.log 2>/dev/null || true
# R2-15 (прогон №2): флаг диагностики и gui.log — наследие прогонов-отладок:
# при «чистом удалении» не должны пережить приложение и включить debug-болтовню
# следующему установщику (ядро печатает каждое соединение с доменом)
rm -f /etc/awgapprouter/diagnostics
for d in /Users/*; do
  rm -f "$d/Library/Logs/AWGAppRouter/gui.log" 2>/dev/null || true
  # R3-6 (прогон №3): «полное удаление» не должно оставлять приватные ключи:
  # profiles/*.conf, state.json (в нём тоже ключи), ctl.key и копии
  # state.json.corrupt-* жили в домашнем каталоге вечно, тогда как gui.log
  # и defaults вычищались — несогласованный умысел; чистим каталог целиком
  rm -rf "$d/Library/Application Support/AWGAppRouter" 2>/dev/null || true
  uid=$(stat -f %u "$d" 2>/dev/null) || continue
  [ "$uid" -gt 0 ] && launchctl asuser "$uid" sudo -u "#$uid" \
    defaults delete com.awgapprouter.app diag.trace 2>/dev/null || true
done
echo "AWG App Router: демон удалён, /etc/awgapprouter (включая ключ) удалён"
