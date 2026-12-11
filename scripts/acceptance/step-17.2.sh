#!/bin/bash
# Живая приёмка, шаг 17.2 (F-2 + R-1): снятие перехвата DNS при сломанном /etc/pf.conf.
# Запускается от имени пользователя; пароль sudo берётся из $SUDO_PASSWORD и уходит
# в sudo через stdin — в терминал и в аргументы команд не попадает.
set -u
cd "$(dirname "$0")"
mkdir -p results

echo "== снимок ДО: наше правило перехвата должно быть в pf =="
printf '%s\n' "$SUDO_PASSWORD" | sudo -S -k sh -c 'pfctl -sr 2>&1 | grep -nE "route-to|block drop|port = 53" > results/17.2-pf-before.txt' || { echo "!! sudo отказал"; exit 1; }
cat results/17.2-pf-before.txt
if ! grep -qE "port = (53|domain)" results/17.2-pf-before.txt; then
    echo "!! нашего правила перехвата в pf нет — шаг неприменим, ничего не ломаю"
    exit 1
fi

echo "== ломаю /etc/pf.conf (бэкап: /tmp/pf.conf.bak) =="
printf '%s\n' "$SUDO_PASSWORD" | sudo -S -k sh -c 'cp -p /etc/pf.conf /tmp/pf.conf.bak && printf "garbage\n" > /etc/pf.conf' || { echo "!! sudo отказал"; exit 1; }
head -2 /etc/pf.conf

echo
echo "== ТЕПЕРЬ нажми «Выключить полностью» в приложении (потребуется пароль администратора),"
echo "   дождись сообщения об остановке ядра и нажми Enter здесь =="
read -r _

echo "== снимок ПОСЛЕ выключения: правило должно ОСТАТЬСЯ в pf =="
printf '%s\n' "$SUDO_PASSWORD" | sudo -S -k sh -c 'pfctl -sr 2>&1 | grep -nE "route-to|block drop|port = 53" > results/17.2-pf-broken.txt' || { echo "!! sudo отказал"; exit 1; }
cat results/17.2-pf-broken.txt

echo "== возвращаю /etc/pf.conf и жду 80 с (пауза повтора растёт 5 → 60 с) =="
printf '%s\n' "$SUDO_PASSWORD" | sudo -S -k sh -c 'cp -p /tmp/pf.conf.bak /etc/pf.conf; sleep 80; pfctl -sr 2>&1 | grep -nE "route-to|block drop|port = 53" > results/17.2-pf-after.txt' || { echo "!! sudo отказал"; exit 1; }
echo "== снимок ПОСЛЕ восстановления: нашего правила быть не должно =="
cat results/17.2-pf-after.txt
echo "== шаг 17.2 завершён =="
