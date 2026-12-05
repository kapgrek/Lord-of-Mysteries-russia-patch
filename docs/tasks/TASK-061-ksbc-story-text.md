# TASK-061: сюжетный текст из таблиц KSBC не переведён (кат-сцены, диалоги, нижние пузыри)

## Симптом
Сессия 05.12.2026 (лог `C7.log` 16:20–16:59, диагностика `absru-s4-*`, патч 3.1.10-RU, билд игры 2356988). Квест в баре «Злой дракон» (пьяная Форс, потом разговор с Чаком). Реплики на экране целиком по-китайски, переведено только имя говорящего:
- `Чак: 也不用担心酒钱，她是这里的老客户，下次我们会连本带利一起收取的。`
- `Чак: 毕竟，你知道的，恶龙酒吧并不是普通的酒吧。`
- `昔蘭尼加：“魔术师”小姐？！？` — здесь говорящий «昔蘭尼加» это **ник персонажа игрока** (диагностика видела его на экране выбора героя: `WBP_CreateRoleChooseItem/Text_RoleNameTitle` = «昔蘭尼加我們», «昔蘭尼加加»). Имена игроков не переводятся. Сама реплика «“魔术师”小姐？！？» тоже не найдена ни в одном источнике.

Тот же класс в диагностике: нижний пузырь `GossipSystem.PlayBottomBubble.argument1.text` = `Себастьян……克莉丝汀……《调教的艺术》是谁的？谁还有这种爱好啊……找人问问吧！` (имя переведено фрагментом, остальное нет).

## Первопричина (подтверждено)
1. **Этих строк нет ни в одном нашем источнике.** Поиск подстрок `也不用担心酒钱`, `老客户`, `普通的酒吧`, `找人问问吧`, `这种爱好` дал 0 в `reference/stringdb_offline/2356988/stringdb.json` (все 39 модулей StringDB) и 0 во всех `source/translation_batches/*.json`. Перевести их рантайму нечем.
2. **Почему TASK-060 этого не увидел:** он сверял только StringDB (`StringDB_CN_Data*.luac`). Сюжетные строки кат-сцен и части диалогов лежат прямо в таблицах данных `C7/Content/ScriptOPCode/Data/Excel/ksbc/TableData.ksbc` (52 МБ, зашифрован: ни одного читаемого CJK в файле). 40 842 строки ⚪ в отчёте TASK-060 — это как раз старый перевод такого текста (от CPDD), а нового или изменённого текста из KSBC мы никогда не выгружали целиком.
3. **Откуда кат-сцена берёт реплику** (байткод игры, выгружен c7extract): `Gameplay/CinematicSystemV2/CutScene/MovieSceneCustomActionDialog.luac` → `Game.TableData.GetCutSceneDialogDataRow(DialogID)` → `GetFormatTalkText` → `Sequence_Panel` / `NPCSequence_Panel`. Диалоги DialogueV2 грузятся `DialogueLoader.luac` через `LoadKSBCAsset` с префиксом `Data.Config.Dialogue` (отдельные KSBC-ассеты, в списке файлов пака их нет).
4. **Рантайм эти пути не переводит:**
   - `GetCutSceneDialogDataRow` нет в `generatedRowRepairAllowlist` (`Init.lua:6924-6973`) и нет в `managerRowRepairTables` (`Init.lua:7092-7101`).
   - Надписи `talkcontent` в `Sequence_Panel` пропускаются намеренно (`Init.lua:5518-5526`, печать по буквам, TASK-024). Args-хук `Sequence_Panel.ShowDialoguePanel` (`Init.lua:11054-11058`) переводит только то, что есть в шардах, а этих строк там нет.
5. **Почему диагностика их не записала:** обход панели идёт при открытии и не больше `PanelWalksPerUid = 3` раз. В `Sequence_Panel` он поймал только заготовки макета (`占位文本…`, `vis=False`), живые субтитры появляются позже. `src=data` пишется только для хелперов из allowlist, а `GetCutSceneDialogDataRow` туда не входит. В 32 тыс. записей `absru-s3/s4-untranslated-*.jsonl` нет ни одной реплики Чака.
6. Из лога: последний сюжетный диалог сессии — `NoCameraDialogueInstance [10038034]` в 16:57:10 (участники Actor1, Actor2), затем кат-сцена `SeqAssetID 1000514` (`/Game/Arts/Cinematics/SubPlot/JTXT/JHWR/JHWR`) в 16:58:30. Какая из них показала реплики Чака, по логу точно не установлено.

**Почему не офлайн (проверено 05.12):** AES-ключ TASK-056 снимает шифрование контейнера IoStore, `TableData.ksbc` им и достали. Внутри файла второй слой — собственный формат NetEase: нет сигнатуры, энтропия 7,8–7,9 бит/байт по всему файлу. Его разбирает не Lua, а нативная функция движка: `Framework/Ksbc/KsbcMgr.luac` вызывает `ksbc_load` (плюс `ksbc_set_i18n_callback`, `ksbc_set_custom_userdata_callback`), и только потом поля доступны через `RawGetRow`/`GetData`. Офлайн это возможно только реверсом `ksbc_load` в exe игры — отдельная большая задача с неизвестным исходом. Дамп из игры использует родной декодер, поэтому выбран он. В `Framework/Ksbc/KsbcReader.luac` у игры есть свои помощники `ksbc2TableDeeply`, `dumpKsbcTable`, `ksbcpairs` — дамперу использовать их вместо своего обхода userdata.

**Не установлено (нужна выгрузка из игры):** сколько всего таких строк, в каких именно таблицах они лежат (кроме `CutSceneDialogData`), лежит ли текст NoCamera-диалогов в `DialogueTalkData`/`NoCameraDialogueGossipData` или в ассетах `Data.Config.Dialogue.*`, откуда берётся текст `PlayBottomBubble`.

## Второстепенное: английский и китайский в интерфейсе (из той же диагностики, `vis=True`)
- **Не переводится, это игроки:** ники, названия клубов (`破晓`, `晓`, `浮`…), комментарии и «Моменты» игроков, подписи профиля, чат набора групп. Ничего не делать.
- **Английский, кандидаты в перевод** (через `StringDbGaps.ps1 -EmitList`): `POTION RECIPE`, `LORD OF MYSTERIOUS`, `LORD OF MYSTERIES`, `THEFOOL`/`HE FOOl` (декоративные подписи; решить, переводить ли), `Plot Overview`, `Punctuation Filter`, `One-Click Assist`, `Home Coin`, `Reward Preview`, `You haven't joined a Family.`, `Mother Tree of Desire.` (`WBP_Sequence_BottomText/small_lua`), строки `SequencePromotion_Explain_Panel/Text_Content` (`insight and imagination`, …).
- **Китайский в интерфейсе:** `HUD_Panel/Text_Object_lua` «愚者牌», `NewMap_Panel/Load` «地图加载中», `Comment_Panel/WBP_FirstBigText` «留言——», `AutoChess_Hud_Panel/Text_Title` «莫什·哈顿».

## План

### Этап 1 — выгрузка текста KSBC из игры (dev-only, код)
1. Новый модуль `AbsruKsbcDump.lua` (рядом с `AbsruDiagnostics.lua`), флаг `KsbcTextDump = true` в `absoluteru_dev.lua`. В обычном режиме не грузится и ничего не делает.
2. Источник списка таблиц: сначала проба — можно ли перечислить `Game.KsbcMgr.entry` (`pairs` в `pcall`, тип, число ключей). Если нельзя — список из 1346 имён таблиц по файлам `Data/Excel/Annotation/Anno_*.luac` (взять из `D:\gameDev\c7extract\out\all_files.txt`, положить в модуль или в `source/ksbc/table_names.json`). В выгрузку записать, какой способ сработал.
3. Для каждой таблицы `Game.TableDataManager:GetData(name)` (в `pcall`), обход строк **порциями по кадрам** с бюджетом (как `FrameBudgetMs`, ≤ 2 мс): рекурсивно по полям (глубина ≤ 4), собирать строковые значения с CJK (`[\228-\233][\128-\191][\128-\191]`). Писать `{table, row, field, text}` без дублей текста внутри таблицы.
4. Ассеты диалогов: проба перечисления ключей `Data.Config.Dialogue.*` в `KsbcMgr.entry`. Если перечислить нельзя — обёртка `DialogueLoader` (тот же `LoadKSBCAsset`), которая при каждой загрузке диалога записывает CJK-строки ассета вместе с ID диалога (так набираются хотя бы сыгранные диалоги).
5. Вывод только файлами через `SaveStringContentToFile` в `Saved/Mods/logs/ksbc/`: `ksbc_text-NNN.jsonl` частями, `ksbc_progress.txt` (возобновление после перезапуска), `ksbc_done.txt` со сводкой (таблиц, строк, CJK-строк, ошибок). Никакого `io.open`, никаких путей разработчика, никакого синхронного обхода всех таблиц в одном кадре (LESSONS, TASK-005). `report()` на верхнем уровне Init не работает (память: Init load-time) — запуск по своему таймеру после входа в мир, как у ModelProbe/KeyRead.
6. Мок-прогон на `temp/luacheck/LuaRun.exe` (LuaJIT из OBS): поддельный `TableDataManager` с 3 таблицами, проверка порционности, возобновления и формата. `tools/VerifyPatch.ps1` зелёный. Раздел в `docs/DIAGNOSTICS.md` (как включить, где файлы, как выключить).
7. `tools/KsbcTextAudit.ps1`: копирует `logs/ksbc/` ИЗ игры в `reference/ksbc_dump/<билд>/`, сверяет тексты с батчами той же семантикой, что `StringDbOffline.ps1` (точно / `\r\n` / обрезка / без обёртки тегов / пунктуация; близость ≥ 0.85 как 🟠), пишет `summary.json`, `REPORT.md` по таблицам и `groups/red.json`. Режим `-Emit <батч>` — новые строки в батч `{id, source_cn, ref_en:"", target_ru:""}`.
8. Коммит. Релиз не нужен: модуль dev-only, пользователю нужен только zip данных или ручная копия файла (решить в чате исполнения, как доставить модуль в игру; сам агент в папку игры не пишет).

### Этап 2 — после выгрузки (отдельный аналитический проход по `REPORT.md`)
1. Перевод красных строк — отдельный чат `/translate-pack` по пачкам (не в чате кода).
2. Рантайм: добавить хелперы таблиц, где нашёлся сюжетный текст, в `generatedRowRepairAllowlist` (минимум `GetCutSceneDialogDataRow`; остальные — по `REPORT.md`, не на удачу) или в `managerRowRepairTables`, если строки идут мимо `Data.Excel.TableData`. Перевод на уровне строки таблицы, до печати по буквам, поэтому исключение `talkcontent` в `Init.lua:5518` не трогать.
3. Для ассетов диалогов — ремонт при загрузке в обёртке `DialogueLoader` по точному ключу шарда.
4. Английский и китайский интерфейс из раздела выше — `-EmitList`, одной небольшой пачкой.

## Проверка
- Автоматическая: мок-прогон дампера (п. 1.6), `VerifyPatch.ps1`, после этапа 2 — `VerifyBatch.ps1`, `ShardCompiler.exe`.
- Чек-лист для пользователя (этап 1):
  1. В `Saved\Mods\lua\absoluteru_dev.lua` добавить `KsbcTextDump = true`, остальное как сейчас.
  2. Войти в мир и постоять 5–15 минут (обход идёт в фоне, игра не должна подлагивать заметно).
  3. Должны появиться `Saved\Mods\logs\ksbc\ksbc_text-001.jsonl` и, в конце, `ksbc_done.txt`. Если `ksbc_done.txt` нет — перезайти, обход продолжится по `ksbc_progress.txt`.
  4. В `C7.log` строк с ошибками `AbsruKsbc` быть не должно.
  5. Агент сразу после этого проверяет, что файлы появились (`tools/KsbcTextAudit.ps1`), и ищет в выгрузке `连本带利` — реплика Чака обязана там быть. Если её нет — значит, текст в ассете диалога, а не в таблице, и нужен п. 1.4.
- Чек-лист (этап 2): пройти любую кат-сцену с репликами (или «Обзор истории»): реплики и имена на русском. Квест в баре: «Чак: Не беспокойтесь о выпивке…».

## Промпт для чата исполнения
> Выполни этап 1 из `docs/tasks/TASK-061-ksbc-story-text.md`: dev-only дампер текста таблиц KSBC `AbsruKsbcDump.lua` (флаг `KsbcTextDump`), пробы перечисления `Game.KsbcMgr.entry` и ассетов `Data.Config.Dialogue.*`, порционный обход с бюджетом кадра, вывод файлами через `SaveStringContentToFile` в `Saved/Mods/logs/ksbc/` с возобновлением, мок-прогон на `temp/luacheck/LuaRun.exe`, `VerifyPatch.ps1`, раздел в `docs/DIAGNOSTICS.md`, и `tools/KsbcTextAudit.ps1` (копирование из игры в `reference/ksbc_dump/<билд>/`, сверка с батчами по семантике `StringDbOffline.ps1`, `REPORT.md`, `-Emit`). Список имён таблиц — из `D:\gameDev\c7extract\out\all_files.txt` (файлы `Data/Excel/Annotation/Anno_*.luac`, 1346 шт.). Рантайм-перевод и сам перевод строк (этап 2) не делать. Папку игры только читать; в конце дать пользователю чек-лист из раздела «Проверка» и закоммитить.

## Исполнение этапа 1 (05.12.2026)
- Код: `AbsruKsbcDump.lua` + `AbsruKsbcTables.lua` (сгенерированный список 1346 таблиц), подключение в `Init.lua` (dev-блок и `OnPanelOpen`), раздел «KsbcTextDump» в `docs/DIAGNOSTICS.md`, `tools/KsbcTextAudit.ps1`, `VerifyPatch.ps1` проверяет новые модули.
- Из байткода (строки `KsbcMgr.luac`, `KsbcReader.luac`, `DialogueLoader.luac`): ассеты диалогов лежат в `Game.KsbcMgr.entry.KSBC_Dialogue` (`DialogueLoader` берёт их оттуда по `DIALOGUE_ASSET_PATH_PREFIX .. имя`), а не в отдельных `Data.Config.Dialogue.*`. Дампер обходит `KSBC_Dialogue` последним и дополнительно пишет каждый загруженный во время игры ассет (обёртка `LoadKSBCAsset`).
- Отступление от плана: строки и поля перебираются игровым `ksbcpairs` (глобальная функция `KsbcReader`) с явным стеком, а не через `ksbc2TableDeeply`/`dumpKsbcTable`: те разворачивают всё за один вызов и не делятся на кадры.
- Проверено: мок-прогон (`temp/ksbc_mock/run.lua`, LuaJIT из OBS): прерывание посреди таблицы и возобновление без потерь, список из `entry` (60 таблиц) и из `AbsruKsbcTables.lua`, сбой итератора не валит обход, строка на глубине 12, экранирование `"` `\` `\n` `\t` разбирается `ConvertFrom-Json`, обёртка `LoadKSBCAsset` возвращает все результаты без изменений. `VerifyPatch.ps1` зелёный, все три файла компилируются LuaJIT. `KsbcTextAudit.ps1` проверен на мок-выгрузке (группы, маркер, `REPORT.md`, `-Emit`).
- **Не проверено в игре:** перечисляется ли `entry`, итерируются ли строки `ksbcpairs`, нагрузка на кадр, где лежит реплика Чака. Это покажут `ksbc_probe.txt` и `ksbc_done.txt` после первого запуска.
- Доставка: релиза нет. В игру нужно скопировать `Init.lua` (релиз 3.1.10 + dev-блоки; отличается только строкой `VERSION = "3.1.9-RU"`), `AbsruKsbcDump.lua`, `AbsruKsbcTables.lua`. Флаг `KsbcTextDump = true` агент добавил в `absoluteru_dev.lua` сам (разрешено AGENTS.md §1 с 05.12).

## Первый прогон в игре (v1, 05.12.2026 17:39–17:43) и v2
- Итог v1 (`reference/ksbc_dump/2356988/v1_REPORT.md`, `raw_v1/`): 1395 таблиц перечислены из `entry`, 39 075 записей, 36 285 уникальных, из них 99,7% уже есть в батчах (red 52, orange 38, yellow 24). Реплики обычных диалогов лежат открытым текстом в `KSBC_Dialogue …ActionSections.#.SectionName` и уже переведены.
- **Маркеры (`连本带利`, `普通的酒吧`, `找人问问吧`) не найдены.** В `CutSceneDialogData`, `BubbleData`, `GossipData`, `NoCameraDialogueGossipData` ноль строк с CJK: текст хранится не строкой. Фоновая сценка в баре — NoCamera-диалог `10038034` (`SceneDialogueTrigger`, повтор каждые 25 с), её строк в выгрузке нет.
- Ошибки v1: таблица = `{data = {строки}}`, весь `data` считался одной строкой (10 таблиц обрезаны лимитом узлов, в т.ч. `DialogueTalkData`); `KSBC_SpaceData` оборвалась на `invalid userdata`.
- v2 (см. DIAGNOSTICS.md, «KsbcTextDump»): обход `data`, чтение `obj[key]` через аксессор (`@idx`), восстановление после `invalid userdata`, `ksbc_rows.txt` (типы полей, `GetRow`, `GetCutSceneDialogDataRow`, ассет `10038034`), хуки `Load`/`LoadKSBCAsset`/`LoadLuaAsset`. Проверено моком (все 4 сценария), `VerifyPatch.ps1` зелёный; в игре не проверено.

## Прогон v2 (05.12.2026 18:32–18:42), выводы
- `ksbc_done.txt`: 1395 таблиц, 232 872 строки (v1: 13 959), 39 350 записей, `truncated_rows=0`, `errors=0`, `idx_hits=0`. `recovered=49815`: восстановление после `invalid userdata` работает, но в `KSBC_SpaceData` 16 605 уровней так и не восстановились (обход этой таблицы неполный).
- Аудит (`reference/ksbc_dump/2356988/REPORT.md`): 35 903 уникальных, green 99,7%, red 52, orange 38, yellow 24 — как в v1. **Маркеры не найдены.**
- `ksbc_rows.txt`: строковые поля KSBC приходят **уже по-русски** (`CutSceneDialogData.Title`, `DialogueTalkData.*.Text`): игра пропускает их через i18n-колбэк, и наш рантайм переводит их раньше дампера. Значит, китайский в выгрузке = то, что рантайм не перевёл; в `CutSceneDialogData` (1723 строки), `BubbleData`, `GossipData`, `NoCameraDialogueGossipData`, `CutsceneData` таких строк нет вообще. В `DialogueTalkData` китайский только в служебных `Note`; `TalkData` — 1 строка.
- Ассет `KSBC_Dialogue[10038034]` содержит только треки анимации и камеры; строки `DialogueTalkData` для `10038034` нет. Хук загрузчика: `10038034` через `LoadKSBCAsset`/`Load`, CJK = 0.
- В сессии с Чаком (лог `C7-backup-2026.12.05-13.59.05.log`) был только один диалог, NoCamera `10038034` (16:57:10), затем кат-сцена загрязнения `1000514` (16:58:30, `PollutionCutscene`). `Get Dialog Data Failed` в логах нет. В логе есть серверные хотфикс-скрипты (`hotfix_liufeng_…`).
- **Вывод:** реплик Чака нет в данных KSBC в том виде, в каком их видит Lua. Остаются гипотезы (не проверены): (1) необойдённая часть `KSBC_SpaceData` (ambient-NPC `LocalClientVibeNpc 1000514`); (2) строки из серверного хотфикса; (3) текст подставляется на этапе показа из источника, который не является таблицей. Следующий шаг — ловушка на этапе показа: хук `Sequence_Panel`/`NPCSequence_Panel.ShowDialoguePanel`, `GossipSystem.PlayBottomBubble` и т.п., который пишет китайский текст вместе с `debug.traceback()` и ID диалога/кат-сцены.

## Этап 1b — ловушка на этапе показа (план, 05.12.2026)
Цель: поймать китайскую строку в момент, когда она попадает на экран, и узнать, кто её туда передал (стек, ID диалога или кат-сцены, имя панели). Ещё одна выгрузка таблиц KSBC её не найдёт (см. вывод выше).

### Где ставить
1. **Хуки аргументов показа**, dev-only, рядом с уже обёрнутыми методами из `dataRepairSpecs` (`Init.lua:11068`, регистрация в `Init.lua:11210`):
   - `GossipSystem.PlayBubbleByEidOrUid` / `PlayBottomBubble` (`Init.lua:11077`);
   - `HeadInfoBubble.ShowCustomBubble` (`Init.lua:11082`);
   - `HUDAside_Bubble.Refresh` (`Init.lua:11087`);
   - `Sequence_Panel.ShowDialoguePanel` / `OnSetBottomText` (`Init.lua:11092`);
   - дополнительно `NPCSequence_Panel` и панель DialogueV2 (имя класса найти в `D:\gameDev\c7extract\out\all_files.txt`, а не угадывать).
   Ловушка встаёт **поверх** обёртки ремонта (порядок `AfterLoad` выше), чтобы видеть то, что пришло после нашего перевода. Аргументы обходить рекурсивно, до глубины 4 и не больше 200 узлов. Записывать каждую строку с CJK.
2. **Виджет, который печатает по буквам.** В ветке пропуска `talkcontent` (`Init.lua:5556-5561`) в `C7.log` уже пишется `NoteTextSkip`, но только для текста, который есть в шардах (`Init.lua:5548-5549`). Ловушке нужен обратный случай: CJK есть, ключа в шардах нет. Записывать путь виджета и `debug.traceback("", 2)`. Образец того, как снять стек, лежит в `Init.lua:8222-8223`.
3. **Серверный хотфикс.** После `HotfixUtils.PostHotfix` (`Init.lua:6432`) переписать в файл имена модулей, которые изменил хотфикс. Если хотфикс подменяет обработчик диалога или сам текст, имя модуля появится здесь.
4. **`KSBC_SpaceData`.** Записывать ID всех `LocalClientVibeNpc` и NoCamera-диалогов, запущенных в сессии (в логе это `SceneDialogueTrigger` / `1000514`). Ловушка покажет, какой ID стоит за репликой Чака, и потом `ksbc_rows.txt` (`KsbcProbeIds`) можно будет направить на этот ID.

### Как устроить
- Новый модуль `AbsruDisplayTrap.lua` рядом с `AbsruKsbcDump.lua`. Флаг `DisplayTrap = true` в `absoluteru_dev.lua`. Без флага модуль не загружается и ничего не оборачивает, в обычном режиме лог молчит. Подключить его через dev-блок в `Init.lua`, как `KsbcDump`.
- Вывод: `Saved/Mods/logs/display/display_trap-NNN.jsonl` через `SaveStringContentToFile`. Поля: время, хук, ID (диалог, кат-сцена, eid/uid, если есть в аргументах или `self`), путь к строке внутри аргументов, сам текст, `inShards` (нашёлся ли ключ), стек. Дополнительно `display_trap_state.txt` со счётчиками по хукам, чтобы было видно, что хуки встали, даже если CJK не попалось.
- Дедупликация по паре (хук, текст), лимит 2000 записей на сессию, файл дописывается не чаще раза в 2 с. Один вызов хука не дольше 1 мс: если превысил, бросить обход аргументов.
- Всё внутри `pcall`. Результат оригинального метода возвращается без изменений (`unpack` всех результатов, как в `Init.lua:6433-6443`).

### Проверка
- Мок на `temp/luacheck/LuaRun.exe` (образец `temp/ksbc_mock/run.lua`): все хуки возвращают результаты без изменений; строка с CJK на глубине 3 попадает в файл; повтор не дублируется; лимит срабатывает; без флага модуль не ставит ни одного хука.
- `VerifyPatch.ps1`: добавить `Test-LuaModule` для `AbsruDisplayTrap.lua`.
- Раздел «DisplayTrap (TASK-061)» в `docs/DIAGNOSTICS.md`.
- Чек-лист для пользователя:
  1. Скопировать `Init.lua` и `AbsruDisplayTrap.lua`. Флаг `DisplayTrap = true` агент добавляет в `absoluteru_dev.lua` сам и говорит, какие флаги включены. `KsbcTextDump` выключить: выгрузка уже есть.
  2. Зайти в бар «Злой дракон», дождаться фоновой сценки и реплики Чака (минимум два повтора, около 1 минуты), открыть разговор с Чаком, если он доступен.
  3. Должны появиться `Saved\Mods\logs\display\display_trap_state.txt` (счётчики больше нуля) и `display_trap-001.jsonl`.
  4. Агент сразу ищет в выгрузке `连本带利` / `普通的酒吧` / `找人问问吧` и по стеку и хуку определяет источник.
- Если маркер не пойман ни одним хуком, а на экране он виден, значит, текст ставится мимо Lua (C++ или UMG-биндинг). Это проверяется по `NoteTextSkip`/пути виджета из п. 2.

### Промпт для чата исполнения
> Выполни этап 1b из `docs/tasks/TASK-061-ksbc-story-text.md`. Нужна dev-only ловушка показа `AbsruDisplayTrap.lua` (флаг `DisplayTrap`). Она оборачивает методы показа из списка «Где ставить»: `GossipSystem.PlayBubbleByEidOrUid`/`PlayBottomBubble`, `HeadInfoBubble.ShowCustomBubble`, `HUDAside_Bubble.Refresh`, `Sequence_Panel.ShowDialoguePanel`/`OnSetBottomText`, `NPCSequence_Panel` и панель DialogueV2 (имена классов взять из `D:\gameDev\c7extract\out\all_files.txt`). Обёртка ставится поверх ремонта, рекурсивно обходит аргументы и пишет каждую строку с CJK вместе с ID, путём, `inShards` и `debug.traceback` в `Saved/Mods/logs/display/` через `SaveStringContentToFile`. Нужны дедупликация, лимиты и бюджет 1 мс. Ещё: запись непереведённого CJK в ветке пропуска `talkcontent` (`Init.lua:5556`), список модулей после `PostHotfix` (`Init.lua:6432`) и ID запущенных NoCamera/VibeNpc-диалогов. Без флага ничего не ставится. Затем мок на `temp/luacheck/LuaRun.exe`, `VerifyPatch.ps1`, раздел в `docs/DIAGNOSTICS.md`. Перевод не делать. Папку игры только читать, исключение — `absoluteru_dev.lua` и `Saved\Mods\logs\` (AGENTS.md §1). В конце дать пользователю чек-лист из раздела «Проверка» этапа 1b и закоммитить.

## Исполнение этапа 1b (05.12.2026)
- Код: `AbsruDisplayTrap.lua` (dev-only, флаг `DisplayTrap`), подключение в `Init.lua` (dev-блок, `OnPanelOpen`, вызов `NoteTalkSkip` в ветке пропуска `talkcontent`, `runtimeFixes.lookupGeminiText` для `inShards`), `VerifyPatch.ps1` проверяет модуль, раздел «DisplayTrap (TASK-061)» в `docs/DIAGNOSTICS.md`.
- Имена методов взяты из байткода (выгружен `c7extract save` в `D:\gameDev\c7extract\out\raw\`). Панель DialogueV2 — это `Gameplay.DialogueV2.DialoguePanelInterface` (`ShowContent(title, talkerName, content, …)`, `ShowOptions`) поверх `Gameplay.LogicSystem.NPC.Dialogue.Dialogue_Panel`. `NPCSequence_Panel` сам берёт строку по `dialogid` (`OnRefresh` → `GetCutSceneDialogDataRow` → `GetFormatTalkText` → `SetText`), поэтому у него после вызова читаются виджеты `title_lua`/`subtitle_lua`/`small_lua`. Печать по буквам в кат-сцене идёт через `SequenceTalk.ShowContent`, его тоже обернули.
- Отступление от плана: хотфикс обёрнут из модуля (свой `AfterLoad` на `Framework.DoraSDK.HotfixUtils`, приоритет 3000000), а не правкой `Init.lua:6432`. Записываются имена, CJK из содержимого, маркеры и списки `GetAppliedHotfixList`/`GetRecvHotfixNameList`. ID NoCamera/VibeNpc снимаются хуками `DialogueManagerV2.PlayDialogue`, `NoCameraDialogueInstance`, `SceneDialogueTrigger`, `LocalClientVibeNpc.AfterEnterWorld`, `CinematicManager.StartPlayCinematic`.
- Слой: хуки показа стоят с приоритетом 999000, ниже ремонта (1000000), и видят аргументы уже после перевода (`layer=inner`). Если ремонт встал раньше, ловушка оказывается снаружи и обходит аргументы после вызова (`layer=outer`).
- Проверено моком (`temp/display_mock/run.lua`, LuaJIT из OBS): `noflag` (без флага ни одной регистрации и ни одного файла), `main` (26 проверок: результаты не меняются, включая `nil`; строка на глубине 3 записана; повтор не дублируется; inner/outer; бюджет и лимит узлов; печать по буквам даёт одну запись; TableData; хотфикс с маркером; `ctx`=10038034), `limit` (5 из 10). JSONL разбирается `ConvertFrom-Json`. `VerifyPatch.ps1` зелёный, `Init.lua` и модуль компилируются LuaJIT.
- **Не проверено в игре:** встают ли хуки на живые классы (статусы в `display_trap_state.txt`), вызывается ли `DialogueManagerV2.PlayDialogue` через метод класса, читаются ли тексты виджетов через `GetText`, нагрузка.
- Флаги: агент выставил в `absoluteru_dev.lua` `DisplayTrap = true` и `KsbcTextDump = false`, остальное не трогал.

## Первый прогон ловушки (05.12.2026 21:42–21:53): файлов нет
- В игре стоят новые `Init.lua` и `AbsruDisplayTrap.lua` (хэши совпадают с репозиторием), в `absoluteru_dev.lua` включён `DisplayTrap = true`. Игра прочитала модуль: `LastAccessTime` 21:42:09, сессия началась в 21:41:53. Сценка `10038034` в сессии была (`C7.log`: `PlayDialogue SeqAssetID: 10038034 successed`).
- Папки `Saved\Mods\logs\display\` нет. Нет даже `display_trap_load.txt`, который `Start` пишет сразу после регистрации. В `C7.log` нет ни одной строки про ловушку.
- **Причина (по коду):** `AbsruDisplayTrap.lua:1027` выключает модуль без записи в файл, если `type(library) ~= "table"` для `import("LuaFunctionLibrary")`. Модули, которые в игре пишут файлы, этого не требуют: им достаточно, чтобы у результата была функция `SaveStringContentToFile` (`AbsruDiagnostics.lua:3161-3162`, `AbsruKsbcDump.lua:1171-1172`). Значит, в игре библиотека приходит не таблицей (userdata). Косвенное подтверждение: `ksbc_load_init.txt` из `Init.lua:1680` (там та же проверка `type(lib) == "table"`) не появился ни разу, а `ksbc_load.txt` из модуля появился (17:37:50). Тип библиотеки напрямую не проверен.
- Исправление:
  1. В `AbsruDisplayTrap.lua:1027` заменить `type(library) ~= "table"` на `library == nil`.
  2. Ту же проверку убрать из записи `*_load_init.txt` во всех dev-блоках `Init.lua` (usmap, toc, mesh, ksbc, display).
  3. Каждый ранний `return false` в `Start` должен оставлять причину в `runtimeFixes`, чтобы её было видно в `*_load_init.txt`.
  4. В мок добавить сценарий, где библиотека приходит как userdata (`newproxy`).
  5. Записать урок в `docs/LESSONS.md`.
- Исправлено (05.12.2026): `AbsruDisplayTrap.Start` проверяет только наличие функций (поле читается внутри `pcall`), причина отключения хранится в `State.disabledReason` и пишется в `display_trap_load_init.txt`; в `display_trap_load.txt` добавлено `library=<тип>`. В `Init.lua` записи `*_load_init.txt` больше не требуют таблицу. Мок: библиотека — userdata, новый сценарий `nolib`; noflag/nolib/main/limit без FAIL, `VerifyPatch.ps1` зелёный. В игре не проверено.

## Прогон ловушки v1 после исправления (05.12.2026 22:02–22:06), выводы
- Ловушка работает: `display_trap_load_init.txt` → `startOk=true`, `library=userdata` (подтверждена причина первого провала), `errors=0`, 32 записи, `max_ms` ≤ 1. Пользователь говорил с NPC (диалоги `10028003`, `10028006`); сценка в баре `10038034` (NoCamera) тоже была (22:03:26). Чака повторить нельзя: этот квест разовый.
- **Обычные диалоги (`DialoguePanelInterface.ShowContent` / `Dialogue_Panel.ShowContent`) приходят на экран переведёнными:** `arg2` (имя) и `arg3` (реплика) по-русски. Китайский только в служебном `arg9` (`SectionName`, `TalkerName`), и все эти строки есть в шардах (`inShards=true`). Обходить его не нужно, если панель не берёт оттуда текст напрямую (не проверено).
- Качество: `伊索` → `изо` (строчная, похоже на машинный мусор). Имя нужно сверить с каноном (TASK-062).
- **Китайские имена в UI** (`absru-s3-untranslated`, `Text_Name`/`Text_PlayerName`/`Text_Title`, 128+31+27 записей) — в основном ники игроков и гильдий (`夜幕星轨`, `浪遏飞舟`, `帝王丨天行`). Их не переводим. Под вопросом `莫什·哈顿`, `賽琳娜夫人`, `卡莉·弗莱彻`: похожи на имена персонажей, но стоят в тех же списках игроков, а `賽琳娜` написано традиционными иероглифами, значит, скорее всего, это тоже ники (не проверено). `装备名称七个字` — заглушка разработчиков.
- **Непереведённый текст NPC на экране — облачка `GossipSystem.PlayBubbleByEidOrUid`**, источник `FlowchartActionComponent.lua:76/350` (действие флоучарта сущности). Пример: `麦克斯受什么刺激了，最近疯疯癫癫的。` (говорит Эдит), ещё `打架咯！源宝人遭打咯！` и `团长又在捣鼓他那破数字了…`. Этих строк нет ни в батчах, ни в выгрузке KSBC (`inShards=false`). Остальные китайские облачка — чат игроков (вербовка в группы, болтовня), их не переводим.
- Хотфиксы: 73 события, 17+ модулей `hotfix_*`, содержимое сжато (zlib), маркеров нет. Связи с текстом диалогов не видно.
- Маркеры Чака (`连本带利` и др.) ни один хук не поймал. Сценка `10038034` прошла без единого вызова хуков текста с CJK. Значит, либо её реплики сейчас уже по-русски, либо она показывается мимо обёрнутых методов (не проверено, повторить нельзя).
- **Следующий шаг (план):** найти, откуда `FlowchartActionComponent` берёт текст облачка (байткод `FlowchartActionComponent.luac` выгрузить через `c7extract save`, таблица флоучартов или серверные данные), затем выгрузить такие строки, перевести пачкой и подключить ремонт по точному ключу. Ловушку оставить включённой: она собирает облачка NPC по ходу игры.

## Квест 99001402 (05.12.2026 22:09–22:10): ловушка поймала «“魔术师”小姐？！？»
- Скриншот пользователя: `賽琳娜夫人：“魔术师”小姐？！？`. `賽琳娜夫人` — **ник персонажа игрока**: его подставляют и в переведённые реплики (`WBP_NPCTalk_Text`: «賽琳娜夫人, ты пришел в нужное время…»). Ник не переводим. Не переведена только реплика после `：`.
- Запись маркера (`display_trap_markers.txt`): хук `Init.talkcontent_skip`, виджет `WBP_HUDAside….RTB_TalkContent_lua`, `inShards=false`. Строку `“魔术师”小姐？！？` нет ни в одном батче: есть только соседние `“魔术师”小姐`, `“魔术师”小姐？您还好吗？`.
- Ловушка увидела **только первую** реплику: она попала в обход панели после `Refresh` (стек `Init.lua:12970` → `walkWidgetDescendants`). Следующие реплики ставятся в `RTB_TalkContent_lua` напрямую, мимо обёрнутых методов. Пользователь говорит, что непереведённых реплик в квесте было несколько. Хук `HUDAside_Bubble.Refresh` в состоянии `pending`: этот класс не загружался, панель ведёт другой класс (кандидаты: `Gameplay.LogicSystem.HUD.HUD_Aside.HUDAside_Base` / `HUDAside_Special`, `Gameplay.LogicSystem.Talk.HUDCommonAside`, `Gameplay.LogicSystem.NPC.Dialogue.Dialogue_Aside`; не проверено).
- В той же сцене облачка NPC через `FlowchartActionComponent` → `GossipSystem.PlayBubbleByEidOrUid` (Макс, Эстер, Эдит, Гильчи, «Таинственный покупатель»): `啊！啊！血……血！`, `《我与格尔曼·斯帕罗二三事》到了吗？我必须第一个读！`, `尤里卡的圣夜粉…` и др. Все `inShards=false`. В батчах только близкие варианты (например, `都是一群神秘学疯子，神经兮兮的。`, а на экране `……`).
- `AsideTalkData` в выгрузке KSBC: 1755 строк, ни одной с CJK. `StringDB_CN_Data_asidetalk` в этой сессии не загружался (`C7.log`). Значит, эти реплики берутся не из `AsideTalkData`.
- **Гипотеза (не проверена):** боковые реплики квеста и облачка NPC присылает **сервер** (квестовый флоучарт). На клиенте только `Data/Flowchart/Flowchart_Client*` (101 файл: клиентский ИИ и мини-игры), квестовых флоучартов нет. Поэтому этих строк нет ни в StringDB, ни в KSBC, ни в батчах, и офлайн их не выгрузить.
- **План:**
  1. В ловушку добавить хуки на обработчики `FlowchartActionComponent` (`.lua:74/299`, имена методов взять из байткода `c7extract save`) и на класс боковой панели (найти по байткоду `HUD_Aside`/`HUDCommonAside`, проверить по `self.__cname` в игре). Писать сырой текст, ID квеста или флоучарта, говорящего.
  2. Пользователь играет с ловушкой, корпус копится в `display_trap-*.jsonl`. `tools/KsbcTextAudit.ps1` или новый скрипт выгружает из него уникальные строки `inShards=false` в пачку.
  3. Перевод пачкой (`/translate-pack`). Ник игрока в начале строки (`<ник>：`) не трогать.
  4. Рантайм: перевод в обработчике `FlowchartActionComponent` и в боковой панели по точному ключу. Для `<ник>：<реплика>` отделять префикс до `：` и искать реплику.
