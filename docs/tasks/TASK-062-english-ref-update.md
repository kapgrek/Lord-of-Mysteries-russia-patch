# TASK-062: обновить ref_en из продолжения английского патча и сверить имена с каноном

## Контекст
Английский патч CPDD (Lani27) закончился на 2.7.6 (13.11.2026). Наши `ref_en` в `source/translation_batches/batch_*.json` взяты оттуда (`tools/SyncCpdd.ps1`, `Repo = Lani27/...`, `SyncCpdd.ps1:18`). Обновлений с этой стороны больше не будет. Появились два новых источника (оба 05.12.2026, лежат в `reference/`, не в git):

1. **Продолжение сообщества** [mystery-squid/lom-english-patch](https://github.com/mystery-squid/lom-english-patch) 2.8.4 → `reference/cpdd-english/squid-v2.8.4/unpacked/` (zip релиза; установщик .exe не скачивали). Формат отличается от CPDD, поэтому `SyncCpdd.ps1` к нему неприменим.
   - `files/Saved/Mods/lua/mods/dialogue_text/LineText.lua` (13 130 пар), `ExtraText.lua` (2 752), `NumberText.lua` (12 653 шаблона, `#` в CN ↔ `{1}`…`{n}` в EN), `LetterText.lua` (331 письмо `{id, cn без пробелов/тегов, en}`). Это обычный текст Lua: `["cn"] = "en",`. В LineText многострочные записи разрезаны **по строкам**.
   - `RuntimeRules.lua`, раздел `TermFixes` (строки 3–110): 106 замен EN→EN по канону новеллы (Lua-паттерны `%f[%a]`, `%d`).
2. **Исходники Lani27** (передал пользователь, `Downloads/Public-Patcher-Kit.zip`) → `reference/cpdd-english/lani27-patcher-kit/Public-Patcher-Kit/`. Это срез 2.7.6, то есть те же 149 282 строки, что уже лежат у нас в `ref_en`. Новое в нём:
   - `source/data/glossary/`: `lom_official_terms.json` (67), `pathways_and_sequences.json` (92), `runtime_reviewed_terms.json` (65), `mmo_terms.json` (15): **CN→EN с ключом `zh`**, проверенные по новелле. Из 224 CN-терминов в нашем `source/glossary/*.json` есть только 89.
   - `source/data/adaptive_catalog/translation_catalog.jsonl.gz` (102 394 записи `Chinese_source`/`approved_English`/`known_locations`) и `collision_groups.json` (3 250 групп, где один и тот же CN переводится по-разному в зависимости от контекста).
   - `translation-diagnostics/CorpusScanner.lua` (их обход KSBC/StringDB) и `source/tool/src/c7_*.py` (разбор PAK, IoStore, StringDB `0x82`). Это справочный материал, код к нам не переносить.

**Лицензии нет ни у одного источника.** Используем только как ориентир (`ref_en`, глоссарий). Код, картинки и Lua в `patch_payload/` не копируем.

## Что уже проверено (05.12.2026, скрипты в scratchpad, итоги в `reference/cpdd-english/squid-v2.8.4/compare/`)
- Сверка 4 словарей squid (28 866 записей) с `source_cn` батчей (152 254), с нормализацией: без `\n`, тегов, пробелов; числа и `{{先生|女士}}` → `#`.
  - есть у нас целиком ≈ 3 100; входят в нашу многострочную запись как строка ≈ 25 000;
  - есть в нашей выгрузке KSBC (TASK-061), но нет в батчах: 53 (`compare/new_vs_batches_v2.json`, `cls = in_game_dump_not_batch`);
  - нет нигде у нас ≈ 290: служебный мусор редактора (`"击倒": "HitDown"`) и варианты наших же строк с подставленным полом. **Нового сюжетного текста нет.**
  - **EN squid отличается от нашего `ref_en` ≈ у 2 400 записей** (`compare/en_differs.json`: LineText 514, ExtraText 806, NumberText 820, LetterText 246).
- Красные и оранжевые строки TASK-061 (`reference/ksbc_dump/2356988/groups_v1/`): английский у squid находится для 32/52 red, 24/38 orange, 24/24 yellow. Короткие строки могли совпасть как подстрока, поэтому оценка сверху.
- Реплик Чака из TASK-061 (`也不用担心酒钱`, `恶龙酒吧并不是普通的酒吧`) у squid **нет**. Пункт 1.4 TASK-061 (ассеты `Data.Config.Dialogue.*`) остаётся в силе.
- `TermFixes` против наших `ref_en`: старые написания (Xiga, Luo Yao, Gofsiac, Fire Stealer…) почти все уже исправлены. Затронуто всего 150 записей, из них 118 с `Riel Bieber`.
- **Расхождение в русском:** 比伯 в `target_ru` то «Райэль Бибер» (55), то «Рэй Бибер» (34) / «Рэя Бибера» (20). В `source/glossary/` записи нет. По канону squid: Ray Bieber.

## Решения пользователя (нужны до этапа 2)
1. ✅ **Решено 05.12.2026: 比伯 → «Рэй Бибер»** (склоняется: Рэя Бибера, Рэю Биберу), вариант «Райэль» запрещён. Исключение по squid: «Dear Riel» в письме Эллы — другой персонаж, его не трогать (проверить CN этого письма через `cn_exclude`).
2. После отчёта этапа 1.3: канон для остальных имён, где у нас несколько русских вариантов.

## План

### Этап 1 — код (чат исполнения)
1. **`tools/RefEnSync.ps1`** (PowerShell 5.1, UTF-8 с BOM, без Python). По умолчанию только отчёт, `-Apply` пишет. Меняет **только `ref_en`**, `target_ru` не трогает никогда.
   - Чтение squid: разбор строк `["cn"] = "en",` и `{ "id", "cn", "en" },`, снятие экранирования Lua (`\n`, `\"`, `\\`, `\ddd`). Сверить на 10 строках вручную: в части записей squid есть артефакт `\n\` (перевод строки + обратный слеш) — разобраться, это их данные или наш разбор.
   - Сопоставление с батчем, по приоритету: (a) точный `source_cn` (с учётом того, что в батче `\n` записан как `\\n`); (b) ExtraText/LetterText по нормализованному ключу; (c) NumberText: шаблон `#` ↔ числа в `source_cn`, в EN подставить числа на места `{1}`…`{n}`; (d) **многострочная запись**: если каждая строка `source_cn` есть в LineText, собрать EN построчно, соединив через `\n`. Если не хватает хоть одной строки, запись не трогать.
   - Не менять `ref_en`, если новый EN теряет теги или плейсхолдеры исходника (`%s`, `{0}`, `<Highlight>`, `</>`, `\n`) или в нём остался CJK. Такие записи в отчёт отдельно.
   - Отчёт `reference/cpdd-english/squid-v2.8.4/REFEN_REPORT.md` + `refen_changes.json` (`file, id, source_cn, old_en, new_en, rule`): сколько по каждому правилу, сколько отклонено и почему, 30 примеров.
   - Запись батча тем же форматом, что `Write-BatchFile` в `SyncCpdd.ps1:188` (`ConvertTo-JsonString` `SyncCpdd.ps1:171`): вынести обе функции в общий файл или скопировать; LF, без BOM. После `-Apply` запустить `tools/VerifyBatch.ps1` и `tools/ShardCompiler.exe` (`ref_en` в шарды не идёт, но так проверяется, что батчи читаются).
2. **`KsbcTextAudit.ps1 -Emit`** (TASK-061, этап 2): при выгрузке новых строк в батч заполнять `ref_en` из словарей squid (тот же разборщик, вынести в общий модуль `tools/lib/EnglishRef.ps1`). Сейчас `ref_en` там `""` (TASK-061, план 1.7).
3. **Отчёт по именам `tools/NameVariants.ps1`** (только отчёт): для CN-терминов из `lani27-patcher-kit/.../data/glossary/{lom_official_terms,pathways_and_sequences,runtime_reviewed_terms,mmo_terms}.json` (поле `zh`/`en`) и для имён из `TermFixes` (CN определить по записям батчей, где `ref_en` содержит новое написание) посчитать варианты русских слов с заглавной буквы в `target_ru` тех записей, где встречается CN. Вывод `reference/cpdd-english/NAME_VARIANTS.md`: термин CN, EN канон, есть ли в `source/glossary/`, топ русских вариантов с числами. Сортировка: сначала термины с ≥ 2 заметными вариантами.
4. Коммит (`RefEnSync.ps1`, `NameVariants.ps1`, `tools/lib/*`, изменённые батчи после `-Apply`, отчёты в `reference/` не коммитятся).

### Этап 2 — канон имён (после решений пользователя)
1. Внести выбранные пользователем каноны в `source/glossary/names_canon.json` (формат: `cn`, `en`, `ru`, `ru_match`, `forbidden`, `cn_exclude`). Первая запись (можно сделать сразу, не дожидаясь отчёта 1.3): `{ "cn": "比伯", "en": "Ray Bieber", "ru": "Рэй Бибер", "ru_match": "рэ[йяюе]\\s+бибер", "forbidden": ["райэл", "риэл", "рейэл"], "cn_exclude": [] }`. Перед этим найти записи батчей, где 比伯 стоит рядом с другим именем (письмо Эллы, «Dear Riel»), и решить, нужен ли `cn_exclude`.
2. `/glossary-check`, потом `/translate-chunk` для корзин B/C. Это отдельный чат перевода, правку `target_ru` делают субагенты `ru-translator`, основной агент сам не переводит.
3. Недостающие CN-термины из глоссария Lani27 (135 шт., которых нет у нас) добавлять в наш глоссарий только с русским каноном от пользователя или по уже устоявшемуся у нас варианту (если по отчёту 1.3 он один и встречается ≥ 90 %).

## Проверка
- Автоматическая: `RefEnSync.ps1` без `-Apply` ничего не пишет в `source/` (сверить `git status`); после `-Apply` меняется только поле `ref_en` (дифф батчей: ни одной строки `target_ru` или `source_cn`); `VerifyBatch.ps1` зелёный; `ShardCompiler.exe` exit 0 и шарды побайтно не изменились (`ref_en` в них не входит, проверить `git diff --stat patch_payload/`).
- Ручная выборка: 20 случайных записей из `refen_changes.json` по правилу (d) — EN собран в правильном порядке строк, теги на месте.
- Пользователю в игре проверять нечего (этап 1 не меняет русский текст). Этап 2 даёт чек-лист: открыть диалог/квест с Рэем Бибером (Тинген, охотники на драконов), имя везде одинаковое.

## Промпт для чата исполнения
> Выполни этап 1 из `docs/tasks/TASK-062-english-ref-update.md`. Сделай `tools/RefEnSync.ps1`: обновление только `ref_en` в `source/translation_batches/batch_*.json` из словарей squid 2.8.4 (`reference/cpdd-english/squid-v2.8.4/unpacked/files/Saved/Mods/lua/mods/dialogue_text/{LineText,ExtraText,NumberText,LetterText}.lua`) по правилам a–d, с проверкой тегов и плейсхолдеров, отчёт по умолчанию, запись с `-Apply`. Разборщик вынеси в `tools/lib/EnglishRef.ps1` и подключи его к `KsbcTextAudit.ps1 -Emit` для заполнения `ref_en`. Сделай отчёт `tools/NameVariants.ps1` по глоссарию Lani27 (`reference/cpdd-english/lani27-patcher-kit/Public-Patcher-Kit/source/data/glossary/`) и `TermFixes` из `RuntimeRules.lua`. PowerShell 5.1, без Python, `.ps1` в UTF-8 с BOM, батчи LF без BOM. `target_ru` не трогать, ничего не переводить, код и картинки из обоих источников в `patch_payload/` не копировать (лицензии нет). Запусти отчёт, покажи цифры, затем `-Apply`, `VerifyBatch.ps1`, `ShardCompiler.exe`, проверь, что в диффе изменилось только `ref_en`, и закоммить. Пользователю показать топ из `NAME_VARIANTS.md` и спросить канон для 比伯 и остальных спорных имён.
