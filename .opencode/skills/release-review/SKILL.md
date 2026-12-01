---
name: Release review
description: Пре-релизный ритуал: заснапшотить дифф и ключевые файлы, поднять субагента-«зануду» security-reviewer, оттриажить его находки (ложные — норма), завести ledger. Запускать перед КАЖДЫМ scripts/release.sh и после risky-правок установщика/root/XPC/версий.
---

# Release review

Коллега-помощник перед каждым релизом. Задача — поймать класс ошибок
«одно чиню, другое ломаю» (пропавшая строка `install` в v1.0.4), который
не ловит ни компилятор, ни тесты, ни замыленный глаз автора.

## Рабочий процесс

1. **Стагинг материалов:**
   ```bash
   bash .opencode/skills/release-review/scripts/stage-review.sh [range] [ref]
   ```
   По умолчанию: `range = v<prev-tag>..HEAD`, `ref = HEAD`. Скрипт кладёт
   `spike/review/<ts>/diff.patch`, полные копии ключевых файлов и
   `machine-checks.txt` (наличие обязательных операций) + `REVIEW-PROMPT.txt`.

2. **Вызвать ревьюера:** субагент `security-reviewer` (`.opencode/agents/security-reviewer.md`).
   В запрос передать: каталог снапшота, путь к чек-листу
   `references/checklist.md` (проектные риск-зоны) и диапазон диффа.
   Если субагент не обнаружен — вызвать `general`, первыми строками промпта
   вставив содержимое `.opencode/agents/security-reviewer.md`.
   **Строго ОДИН ревьюер за раз** (01.12.2026: два параллельных ревью на локальной
   модели = два префила по ~100 ГБ wired → kernel panic `watchdog timeout: no
   checkins from watchdogd`; oMLX-страховка второй прогон отбила, первый
   придушил систему). Промпт — компактным; огромные файлы (Supervisor.swift)
   ревьюеру читать областями вокруг диффа, а не целиком.

3. **Триаж (это моя работа, не ревьюера):** каждое finding перепроверить
   grep'ом/чтением/тестом и вынести вердикт REAL | FALSE | QUESTION.
   REAL — чинить до релиза. QUESTION — задать пользователю. FALSE — в ledger.

4. **Ledger** `spike/reviews/ledger.md` (gitignored): дата, диапазон, finding,
   вердикт, одна строка обоснования. Если одна ложь повторяется релиз за
   релизом — превращаем её в machine-check в stage-review.sh (и удаляем из
   «кричит попусту»).

5. **Голосование — за пользователем.** Никакого релиза на автомате:
   находки показаны, `--daemon`-флаг решён (демон менялся?), пользователь
   сказал «го» — только тогда `scripts/release.sh`.

## Когда обязательно
- перед КАЖДЫМ запуском `scripts/release.sh`;
- после любой правки в: `install-privileged.sh`, запуске/stop launchd,
  codesign/quarantine, XPC-протоколе/таймаутах, DaemonState-схеме, Version.swift,
  kill-switch/тюрьме.

## Риск-зоны
Полный чек-лист — в `references/checklist.md`. Ревьюер обязан пройтись по нему
целиком, а не «по настроению».
