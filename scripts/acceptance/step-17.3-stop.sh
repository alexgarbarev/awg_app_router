#!/bin/bash
# Живая приёмка, шаги 17.3 (Q-4) и 17.7 (R-6): остановить ядро (SIGSTOP)
# перед изменением состава.
# Запускается под sudo целиком, пароль подаётся на stdin один раз.
set -u
echo "жду запуска ядра (до 5 минут) — включи защиту в GUI"
P=""
for i in $(seq 1 150); do
    P=$(pgrep -f 'awgapprouter[-]box' | head -1)
    [ -n "$P" ] || P=$(pgrep -x awgapprouter-box | head -1)
    [ -n "$P" ] || P=$(pgrep -x awgapprouter-bo | head -1)
    [ -n "$P" ] && break
    sleep 2
done
[ -n "$P" ] || { echo "ядро не запущено — сначала включи защиту и дождись туннеля"; exit 1; }
echo "ядро pid=$P найдено — останавливаю через 10 с: приготовься нажать «Открыть» в панели GUI"
for n in 10 9 8 7 6 5 4 3 2 1; do
    echo "$n"
    sleep 1
done
kill -STOP "$P" && echo "ядро pid=$P остановлено (SIGSTOP) — СЕЙЧАС нажми «Открыть» в панели GUI"
