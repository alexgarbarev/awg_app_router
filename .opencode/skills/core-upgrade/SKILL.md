---
name: Core upgrade
description: Ритуал обновления ядра (amnezia-box / amneziawg-go) — «вышла новая амнезия/новый AWG»: поднять пин, переложить патч, проверить контракты, смоук-тест, релиз с --daemon. Запускать при выходе новой версии amnezia-box/amneziawg-go или при необходимости поддержать новый протокол.
---

# Core upgrade

Обновление бинаря `awgapprouter-box` = amnezia-box (форк sing-box) + патч +
наши go-теги. Сам протокол AWG живёт в amneziawg-go (её тоже пиним).

Инвентарь (актуальный — всегда сверять с `scripts/fetch-vendor.sh` и README «Pinned»):

| Что | Пин здесь | Наш патч |
|---|---|---|
| amnezia-box | `scripts/fetch-vendor.sh` → `AMNEZIA_BOX_PIN` | `patches/amnezia-box-tun-dns.patch` (поле `dns` awg-outbound → gVisor netstack) |
| amneziawg-go | там же → `AMNEZIAWG_GO_PIN` | — |

## Порядок (по шагам, без «просто стяни main»)

1. **Что вообще вышло.** Смотрим upstream: релиз/лог amnezia-box (и amneziawg-go).
   Выписываем: новые поля конфига awg, изменения clash_api, изменения TUN.
2. **Поднять пин** в `scripts/fetch-vendor.sh` + таблицу «Pinned» в README —
   строго в одном коммите (так требует шапка fetch-vendor.sh).
3. **Патч.** `scripts/build-core.sh` применит его и сам упадёт, если не лёг.
   Варианты при падении:
   - апстрим добавил своё поле `dns` (или сломал наши места) → решить руками:
     либо выбросить патч (и выкинуть `"dns"` из `ConfigBuilder`, если смысл
     поменялся), либо перевыпустить patch поверх нового пина
     (`git -C vendor/amnezia-box diff > patches/amnezia-box-tun-dns.patch`,
     шапку-комментарий сохранить);
   - запрет: собирать «временно без патча» — DNS в TUN ломается ТИХО.
4. **Контракты, которые читает наш Swift** — проверить grep'ом/чтением апстрима:
   - схема конфига: outbounds `awg` (поля: private_key, address, dns, jc/jspawn…,
     server_port, peer_public_key, psk…), route (rules, default_mode?), dns
     (servers/rule-set), `clash_api` (external_controller, secret);
   - REST: `GET /proxies` (`now` у urltest/selector), `PUT /proxies/<tag>`
     `{"name":…}` → 204, Bearer-секрет. Это же и для будущего WS `/proxies`
     (план 1.2.0, событийная модель);
   - поведение TUN: `useIntegratedTun=false` → системный utun от Go-`tun` (наш
     случай) против gVisor — не поехал ли выбор.
   Едет контракт → меняем `ConfigBuilder`/`Supervisor.clashRequest` + тесты
   (Kit) в том же коммите, а не «потом».
5. **Смоук-тест ядра** (без него пин не менять — правило пина):
   - сборка: `scripts/fetch-vendor.sh && scripts/build-core.sh` → бинарь, `go vet` чисто;
   - живой прогон (нужен sudo-доступ): установить демон, включить защиту —
     handшейк AWG (сервер онлайн в GUI), DNS из TUN (`dig @<tun-dns>` и обычный
     резолв из-под защищённого приложения), per-app: трафик приложения идёт
     через туннель (`curl ifconfig.me` из-под него ≠ прямой IP), остальные —
     прямые; переключение сервера в GUI за секунды (clash PUT жив);
     тюремный режим: «Выключить» → прямой трафик молчит;
   - `log show`/NSLog демона без новых ERROR'ников за 5 минут.
6. **Релиз с `--daemon`** (бинарь бандла меняется — без флага живые демоны
   не обновятся): `scripts/release.sh X.Y.Z --daemon`, обычным ритуалом
   release-review (снапшот + ревьюер, особенно если патч менялся).
7. Обновить таблицу «Pinned» в README (если ещё не в том же коммите) и,
   для сугубо core-релизов, секцию CHANGELOG про версию ядра.

## Стоп-сигналы (не обновлять пин)

- amnezia-box требует новых обязательных полей, которых нет в нашем конфиге
  и мы не готовы их писать — сначала фича-коммит в ConfigBuilder+тесты;
- clash_api менял REST-контракт — сначала фикс Supervisor (иначе hot-select
  тихо перестанет переключать);
- патч ложится «с огнём» через fuzz (`git apply -3`) — вручную разрешить и
  перепроверить глазами каждый hunk, fuzz-сборку в релиз не пускать.
