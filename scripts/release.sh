#!/bin/zsh
# Релиз «AWG App Router»: версия в бандл → полная сборка → zip → tag → GitHub Release.
#
#   scripts/release.sh 1.0.0
#
# Требования: gh (brew install gh) + gh auth login; чистое дерево; brew-go для ядра;
# Xcode CLT для Swift. Тег v<version> создаётся автоматически и пушится.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-}"
shift || true
DAEMON_CHANGED=no
[[ "${1:-}" == "--daemon" ]] && DAEMON_CHANGED=yes
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || {
    echo "использование: scripts/release.sh X.Y.Z [--daemon]"; exit 1
}
# F-6 (ревью 28.11): защита от человеческой ошибки — если с прошлого тега
# менялись демон или общий контракт/GUI-клиент, а --daemon не передан,
# живой старый демон не обновится и разойдётся с GUI по протоколу (v15 гейт).
if [ "$DAEMON_CHANGED" != yes ]; then
    LAST_TAG="$(git describe --tags --abbrev=0 HEAD 2>/dev/null || true)"
    if [ -n "$LAST_TAG" ]; then
        if git diff --name-only "$LAST_TAG"..HEAD \
             | grep -qE '^Sources/(awgapprouterd|AWGAppRouterKit)/|^Sources/AWGAppRouterUI/DaemonClient\.swift'; then
            echo "ОШИБКА: с $LAST_TAG менялись демон/контракт (Sources/awgapprouterd, AWGAppRouterKit) —"
            echo "нужен релиз с --daemon, иначе установленные демоны останутся без обновления."
            exit 1
        fi
    fi
fi
command -v gh >/dev/null 2>&1 || { echo "нужен gh: brew install gh"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "сначала: gh auth login"; exit 1; }
# Без секции в CHANGELOG релиз выходит с пустым «Что нового» — не молчим:
grep -qE "^## v$VERSION( |—|-)" CHANGELOG.md || {
    echo "в CHANGELOG.md нет секции '## v$VERSION' — добавь описание и повтори"; exit 1; }
git diff --quiet && git diff --cached --quiet || {
    echo "дерево грязное — сначала закоммить"; exit 1
}
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && {
    echo "тег v$VERSION уже есть — другая версия"; exit 1
} || true
# R2-1/R3-5 (прогоны №2/№3): пуш и тег имеют смысл только с main — иначе тег
# уезжает на коммит рабочей ветки, а origin/main получает старый код. ГЕЙТ ДО
# любых изменений: прежнее место (после commit релиза) оставляло «release: vX»
# на рабочей ветке — двойной коммит при повторе после ff-merge
BRANCH=$(git rev-parse --abbrev-ref HEAD)
if [ "$BRANCH" != "main" ]; then
    echo "!! HEAD в '$BRANCH', а релиз пушится из main. Сделайте:" >&2
    echo "   git checkout main && git merge --ff-only $BRANCH && scripts/release.sh ..." >&2
    exit 1
fi

echo "=== релиз v$VERSION (демон: $([ "$DAEMON_CHANGED" = yes ] && echo 'изменён — bump' || echo 'без изменений — UI-only')) ==="

# версия внутрь бандла (plutil), чтобы скачанный .app показывал честную версию
plutil -replace CFBundleShortVersionString -string "$VERSION" Resources/Info.plist
plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD)" Resources/Info.plist
# appReleaseVersion — всегда за текущим релизом
sed -i '' -E "s/^(public let appReleaseVersion = \")[^\"]*\"/\1$VERSION\"/" Sources/AWGAppRouterKit/Version.swift
# daemonVersion/minDaemonVersion — ТОЛЬКО если демон реально менялся (--daemon):
# иначе рабочий демон прошедшего релиза не будет переустанавливаться зря
if [ "$DAEMON_CHANGED" = yes ]; then
    sed -i '' -E "s/^(public let daemonVersion = \")[^\"]*\"/\1$VERSION\"/" Sources/AWGAppRouterKit/Version.swift
    sed -i '' -E "s/^(public let minDaemonVersion = \")[^\"]*\"/\1$VERSION\"/" Sources/AWGAppRouterKit/Version.swift
fi
git add Resources/Info.plist Sources/AWGAppRouterKit/Version.swift
# F-13 (ревью): повтор релиза после упавшей сборки — файл версии уже проставлен,
# коммит пустой, а set -e вешал скрипт на «nothing to commit»
git commit -m "release: v$VERSION" --quiet --allow-empty

scripts/build-core.sh
scripts/build-app.sh

APP="dist/AWG App Router.app"
ZIP="dist/AWG-App-Router-v$VERSION.zip"
NOTES="dist/release-notes-v$VERSION.md"
rm -f "$ZIP" "$NOTES"

# ditto: сохраняет хвосты бандла, симлинки и ad-hoc подпись (zip -r ломает)
ditto -c -k --keepParent "$APP" "$ZIP"
codesign --verify --deep --strict "$APP" && echo "подпись в порядке"

cat > "$NOTES" <<'EOF'
Пер-приложенческий split-tunnel для macOS (Apple Silicon): выбранные приложения
и их дочерние процессы — через AmneziaWG-туннель, остальное — напрямую, минуя туннель.

## Установка

1. Распакуй `AWG App Router.app` в `/Applications`.
2. Gatekeeper (подпись ad-hoc): при первом запуске macOS заругается и предложит
   удалить приложение — закрой это окно. Затем **System Settings → Privacy & Security**
   → в блоке Security найди «AWG App Router был заблокирован» → **«Open Anyway»**.
   Либо в терминале:
   ```sh
   xattr -dr com.apple.quarantine "/Applications/AWG App Router.app"
   ```
3. Запусти — приложение один раз попросит пароль администратора и установит
   LaunchDaemon + бинари. Дальше включение/выключение туннеля — без пароля.

## Удаление

```sh
sudo "/Applications/AWG App Router.app/Contents/Resources/uninstall-privileged.sh"
```

Лицензии: наш код — MIT, бинарь ядра — GPL-3.0 (amnezia-box/sing-box),
полный текст GPL — в бандле (Contents/Resources/GPL-3.0.txt), подробности —
THIRD-PARTY-NOTICES.txt внутри бандла. Патченые исходники ядра лежат рядом
с бинарём в этом же релизе: `amnezia-box-patched-*.tar.gz`, полные исходники
приложения — `*-source.tar.gz`.
EOF

# changelog: секция текущей версии из CHANGELOG.md — в notes релиза
{
    echo
    echo "## Что нового в v$VERSION"
    echo
    awk -v v="## v$VERSION" 'index($0, v)==1 {f=1; next} /^## v[0-9]/ {f=0} f' CHANGELOG.md
} >> "$NOTES"

# (geйт main — в начале скрипта, до релизного коммита; R3-5)
git push origin main
git tag -a "v$VERSION" -m "AWG App Router v$VERSION"
git push origin "v$VERSION"

# ── GPL-3.0 «complete corresponding source» (LR-47): рядом с бинарем в ТОМ
# же месте (релизе) лежат патченые исходники ядра и полные исходники приложения.
# Релизный поток выше уже гонял build-core.sh — значит vendor/ в состоянии
# «пин + применённые патчи», т.е. это источник ровно собранного бинаря.
APP_SRC="dist/AWG-App-Router-v$VERSION-source.tar.gz"
CORE_SRC="dist/amnezia-box-patched-v$VERSION.tar.gz"
rm -f "$APP_SRC" "$CORE_SRC"
git archive --format=tar.gz -o "$APP_SRC" "v$VERSION"
[ -d vendor/amnezia-box ] || { echo "ОШИБКА: нет vendor/amnezia-box (scripts/fetch-vendor.sh)" >&2; exit 1; }
# G-5 (ревью 1.3.0): без .git команда diff упала бы с 128 и `&&`-гейт молча
# пропустил бы НЕпатченое дерево в «ALREADY APPLIED»-архив
[ -d vendor/amnezia-box/.git ] || { echo "ОШИБКА: vendor/amnezia-box не git-клон — нечем проверить применение патчей" >&2; exit 1; }
git -C vendor/amnezia-box diff --quiet && {
    echo "ОШИБКА: vendor/amnezia-box чист — патчи не применены, corresponding source будет лживым" >&2
    exit 1; }
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/awg-csrc.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
cp -R vendor/amnezia-box "$STAGE/amnezia-box"
cp -R vendor/amneziawg-go "$STAGE/amneziawg-go"
rm -rf "$STAGE/amnezia-box/.git" "$STAGE/amneziawg-go/.git"
mkdir -p "$STAGE/patches" && cp patches/*.patch "$STAGE/patches/"
cp Resources/GPL-3.0.txt "$STAGE/"
BOX_PIN=$(grep -m1 '^AMNEZIA_BOX_PIN=' scripts/fetch-vendor.sh | cut -d= -f2 | awk '{print $1}')
WG_PIN=$(grep -m1 '^AMNEZIAWG_GO_PIN=' scripts/fetch-vendor.sh | cut -d= -f2 | awk '{print $1}')
# G-5: переименование переменной в fetch-vendor.sh не должно тихо писать «@ ,»
# в CORRESPONDING-SOURCE — пины обязаны быть hex sha
case "$BOX_PIN" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;; *)
    echo "ОШИБКА: AMNEZIA_BOX_PIN не извлечён ($BOX_PIN)" >&2; exit 1 ;; esac
case "$WG_PIN" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;; *)
    echo "ОШИБКА: AMNEZIAWG_GO_PIN не извлечён ($WG_PIN)" >&2; exit 1 ;; esac
cat > "$STAGE/CORRESPONDING-SOURCE.txt" <<EOF
Complete corresponding source for awgapprouter-box (AWG App Router v$VERSION).

amnezia-box (GPL-3.0): https://github.com/amnezia-vpn/amnezia-box @ $BOX_PIN,
with our patches from patches/ ALREADY APPLIED to the tree shipped here
(diff against the pinned clean upstream reproduces exactly those patches).
amneziawg-go (MIT): https://github.com/amnezia-vpn/amneziawg-go @ $WG_PIN.

Rebuild: take AWG-App-Router-v$VERSION-source.tar.gz (app repo at the release
tag), place these trees under vendor/ and run scripts/build-core.sh — it
reapplies patches idempotently and pins the Go toolchain; the resulting
binary is byte-for-byte reproducible (documented in README "Pinned").

GPL-3.0 license text: ./GPL-3.0.txt.
EOF
tar -czf "$CORE_SRC" -C "$STAGE" amnezia-box amneziawg-go patches GPL-3.0.txt CORRESPONDING-SOURCE.txt
rm -rf "$STAGE"

# gh release create: при обрыве загрузки на полпути остаётся релиз с битым/
# отсутствующим ассетом — повтор тогда чинит ассет, а не создаёт дубль
if ! gh release create "v$VERSION" "$ZIP" "$APP_SRC" "$CORE_SRC" \
        --title "AWG App Router v$VERSION" \
        --notes-file "$NOTES"; then
    sleep 3
    if gh release view "v$VERSION" >/dev/null 2>&1; then
        echo "релиз уже есть — докачиваю ассеты"
        gh release upload "v$VERSION" "$ZIP" "$APP_SRC" "$CORE_SRC" --clobber
    else
        echo "релиза нет — повторяю создание"
        gh release create "v$VERSION" "$ZIP" "$APP_SRC" "$CORE_SRC" \
            --title "AWG App Router v$VERSION" \
            --notes-file "$NOTES" --verify-tag
    fi
fi

echo "готово: https://github.com/alexgarbarev/awg_app_router/releases/tag/v$VERSION"
