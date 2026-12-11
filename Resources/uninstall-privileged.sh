#!/bin/zsh
# Полное удаление привилегированной части + снятие всех наших pf-артефактов.
set -euo pipefail
launchctl bootout system/com.awgapprouter.daemon 2>/dev/null || true
launchctl bootout system/com.approuter.daemon 2>/dev/null || true   # следы до ренойма
# P-12 (DNS-перехват): живой демон при SIGTERM сам снимает pf-правила
# перехвата DNS, но bootout не ждёт выхода, а мёртвый демон (crash/kill -9)
# не снимает ничего. Дожидаемся выхода; оставшиеся правила снимает сброс pf
# ниже (он же снимает аварийный блок).
for i in {1..30}; do pgrep -x awgapprouterd >/dev/null 2>&1 || break; sleep 0.1; done
rm -f /Library/LaunchDaemons/com.awgapprouter.daemon.plist
rm -f /Library/LaunchDaemons/com.approuter.daemon.plist
rm -rf /usr/local/lib/awgapprouter
rm -rf /usr/local/lib/approuter
# tun может остаться до смерти процесса — убираем маршруты штатно
pkill -x awgapprouter-box 2>/dev/null || true
pkill -x approuter-box 2>/dev/null || true
# если наш аварийный блок или правила перехвата DNS (P-12) всё ещё
# активны — вернуть родной ruleset. Q-6 (ревью PR #1): перехват узнаём по
# форме НАШЕГО правила, а не по голому `route-to`: чужой pf-конфиг с
# route-to не должен приводить к сбросу ruleset к стоку. R-4: шаблон
# зеркалит DNSRedirectPlan.hasStaleRedirect — строка начинается с
# `pass out quick on `, цель route-to — имя интерфейса (символы BSD-имён,
# до 15 байт), порт — токен `port` со значением 53/domain (с `=` или без).
# Шаблон не должен быть строже матчера демона: иначе наши остатки после
# удаления не нашлись бы и перехват DNS остался бы в pf.
if pfctl -sr 2>/dev/null | grep -qE 'block drop out quick inet|^[[:space:]]*pass out quick on .*route-to \([A-Za-z0-9._-]{1,15}([^A-Za-z0-9._-]|$).*[[:space:]]port[[:space:]]+(=[[:space:]]*)*[[:space:]]*(53|domain)([[:space:]]|$)'; then
  pfctl -f /etc/pf.conf
  echo "pf: сняты наши правила, загружен родной /etc/pf.conf"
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
