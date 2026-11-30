# Живая приёмка под root (закрываем слепые зоны ревью)

Автотесты и `box check` НЕ покрывают: живой TUN + matchDNS под нагрузкой,
Clash API живого демона (секрет под root), реальный per-process матчинг DNS- и
route-правил. Чек-лист выполняет **только человек** с sudo, на боевой машине,
на установленной сборке 1.2.0+. Каждый пункт — команда и ожидаемый факт;
GUI-состояние после каждого шага обязано соответствовать увиденному.

Все запросы к API — только с секретом демона:

```sh
export KEY=$(sudo cat /etc/awgapprouter/api.secret)
alias awgapi='curl -sS -m 5 -H "Authorization: Bearer $KEY"'
```

## 0. Сборка на месте

```sh
shasum -a 256 bin/awgapprouter-box                                   # собранная
sudo shasum -a 256 /usr/local/lib/awgapprouter/awgapprouter-box      # установленная
```

Хэши обязаны совпасть (ядро = amnezia-box pin + оба патча: dns-swap,
process-chain когда появится). Разные — ревью не валидно, переустановить.

## 1. Здоровье демона

```sh
pgrep -xl awgapprouter-box
tail -30 /var/log/awgapprouter-daemon.log   # нет FATAL/петли рестартов
ifconfig | grep -A2 utun                    # TUN поднялся
awgapi http://127.0.0.1:39080/configs | python3 -m json.tool | head
```

Ожидание: один процесс ядра; в логе нет повторных «started» подряд; GUI
показывает «защищено» iff процесс есть.

## 2. Контракт конфига DNS v2 на живом файле

```sh
sudo python3 - <<'PY'
import json
c = json.load(open('/etc/awgapprouter/config.json'))
d = c['dns']
assert d['final'] == 'role-final', d['final']
assert d['independent_cache'] is True
tags = {s['tag'] for s in d['servers']}
assert {'role-final', 'role-ai', 'router-dns'} <= tags, tags
for r in d['rules']:
    if r.get('action') == 'route':
        assert r['server'] in tags, r          # ни одной висячей ссылки
print('dns.rules:', len(d['rules']), '| серверов:', len(tags))
PY
```

## 3. Per-entity DNS вживую (соль шага ③ — то, чего нет в автотестах)

Подготовка: глобальный выбор = **Direct**; в CLI-список добавить `dig`
(/usr/bin/dig) и `curl` с пином на сервер. Тест-вопрос возвращает IP
резолвера, с которого пришёл ответ:

```sh
R() { dig +short TXT whoami.cloudflare ch txt @1.1.1.1; }
```

| № | действие | ожидание |
|---|----------|----------|
| 3.1 | `R` из обычной Terminal | домашний WAN IP (final → router-dns) |
| 3.2 | **пином** по name из CLI (`dig ...`) | **egress-IP сервера** — DNS пина едет через его туннель, несмотря на глобальный direct (утечка закрыта) |
| 3.3 | `curl -s https://ifconfig.co` пин vs без пина | пин — egress сервера; без — домашний |
| 3.4 | глобальный выбор = сервер, приложение без пина | `curl` — egress сервера; с тумблом Direct — домашний |
| 3.5 | **native-резолвер**: пин GUI-приложения на getaddrinfo (напр. Safari), открыть домен; параллельно `sudo tail -f /var/log/awgapprouter-box.log \| grep 'match\['` | трафик — через туннель (route-пакеты принадлежат процессу), а DNS-запросы в логе матчатся процессом **mDNSResponder** и уходят в final — ОЖИДАНИЕ, а не баг (ревью ③ F-2/F-3: per-app DNS принципиален только для процессов со своим UDP-сокетом) |
| 3.6 | **Chromium-кейс**: пин Chrome/Electron-приложения, открыть домен; `grep 'match\['` в том же логе | запросы матчатся самим приложением (built-in resolver) и резолвятся его ролью — egress DNS = сервер пина |

Если 3.2 отдаёт домашний IP, а 3.3 серверный — процессные условия dns.rules
не матчатся — зафиксировать вывод, это блокер модели. Расхождение 3.5 с
ожиданием в другую сторону (mDNSResponder не найден вообще, ProcessInfo nil)
— фиксировать: тогда и финальный DNS слепой.

## 4. PUT /dns/swap на живом API (слепая зона: харнес бился с чистым ядром)

Тело свапа — ПОЛНЫЙ объект dns-сервера (как в config.json): `tag` заменяемого
транспорта + `type` + его опции. Сначала выводим живое тело role-final на
экран (его и вернём в конце):

```sh
sudo python3 -c "import json;d=json.load(open('/etc/awgapprouter/config.json'));\
print(*[json.dumps(s) for s in d['dns']['servers'] if s['tag']=='role-final'])"

awgapi "http://127.0.0.1:39080/dns/query?name=example.com&type=A" | head -c 200; echo
# hot-замена ТЕЛА роли role-final (тот же tag, новое тело — без рестарта):
awgapi -o /dev/null -w '%{http_code}\n' -X PUT -H 'Content-Type: application/json' \
  -d '{"tag":"role-final","type":"udp","server":"1.1.1.1","detour":"urltest-1"}' \
  http://127.0.0.1:39080/dns/swap          # urltest-1 взять из config.json
awgapi "http://127.0.0.1:39080/dns/query?name=example.com&type=A" | head -c 200; echo
# вернуть исходное тело (PUT тем же содержимым, что напечатали выше)
```

Ожидание: 204, резолв поменял источник, ядро живёт (`pgrep` тот же PID),
`tail /var/log/awgapprouter-box.log` без паник. ВНИМАНИЕ: демон про ручную
замену не знает — любое следующее применение конфига перепечёт роль; эксперимент
только на включённой защите и всегда возвращать тело обратно (или дёрнуть
применение в GUI).

## 5. Страж appliedRoles (до шага ⑥ переключения — рестарт, не hot)

Переключить GUI: Direct → сервер. Ожидание: в логе демона рестарт ядра
(не PUT-селектор), пауза.connect ~1–3 с, после — трафик и DNS переключились
**одновременно** (3.1/3.2 дают ожидаемую пару без окна «трафик там, DNS тут»).

## 6. F-7: мусор в DNS= профиля

В профиль-конфиг добавить `DNS = ns.example.com` (hostname), применить.
Ожидание: демон жив, ядро стартует, в config.json у `dns-<N>` стоит
`1.1.1.1` с `detour` = urltest сервера; в логе нет FATAL.

## 7. Тюрьма (серверов нет)

Удалить все серверы (защита включена). Ожидание: пин-приложения молчат
(curl по таймауту, `dig` — SERVFAIL), остальной трафик живёт по своим
правилам; GUI честно рисует «нет серверов — туннельные сущности заблокированы».

## 8. Списки (v17 — фича 1.2.0)

Завести в GUI «＋ Список»: домен `examplesquatsuffix.invalid` нельзя — брать
реальный домен, на который ходит трафик (например корпоративный сайт), плюс
CIDR `203.0.113.0/24` и `010.0.0.0/8` («битый» — для проверки честности).
Маршрут — конкретный сервер (не «Авто»).

### 8.1 Правила в живом конфиге

`sudo python3 -c "import json;c=json.load(open('/etc/awgapprouter/config.json'));print([r for r in c['route']['rules'] if str(r.get('outbound','')).startswith('list-')])"`
Ожидание: правило `list-0` с `domain_suffix` (нормализованный домен БЕЗ `*.`)
и `ip_cidr` (только валидный CIDR; `010.0.0.0/8` отсутствует); селектор
`list-0` в outbounds; для доменного списка — dns-правило с ролью
`role-list-0`.

### 8.2 Маршрут фактический, не желаемый

В GUI на вкладке «Списки» колонка «Куда» = «туннель · <сервер>» зелёным при
живом сервере; выключить сервер — «молчит (сервер недоступен)» красным,
ВНЕШНЕ трафик списка не уходит в direct; включить обратно.

### 8.3 Персист демона

`sudo ls -l /etc/awgapprouter/lists.json` — root, `0600`. Затем
`sudo sh -c 'echo garbage > /etc/awgapprouter/lists.json'` и любое
применение (тумблер сервера). Ожидание: демон жив, ядро живо, список в GUI
не исчез; любое следующее сохранение GUI возвращает файл (sync пишет только
валидный JSON).

### 8.4 Цепочка через Clash API

Генерировать трафик на домен из списка, затем
`SECRET=$(sudo cat /etc/awgapprouter/api.secret); curl -s -H "Authorization: Bearer $SECRET" http://127.0.0.1:39080/connections | python3 -m json.tool | grep -A3 chains`
Ожидание: у соединения в `chains` стоит `list-0` (приоритет над else/AI).

### 8.5 Тюрьма + список

Удалить все серверы (защита включена), список с маршрутом «конкретный
сервер» остаётся. Ожидание: домен списка МОЛЧИТ (block), не direct;
после возврата сервера список едет в туннель без ручного вмешательства.

## 9. Возврат

Выключить защиту, убедиться: pf-сброс применён, `awgapi /configs` недоступен
(ядро остановлено), GUI = реальный статус.

Прогнанный чек-лист — в ledger ревью как «живая приёмка commit <sha>».
