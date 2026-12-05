# TASK-063: серверный текст квестов (флоучарты) — весь класс, а не один квест

Статус: этапы 1–2 реализованы (05.12.2026), в игре не проверены. Продолжение TASK-061 (ловушка показа `AbsruDisplayTrap`).

## Симптом
В квестах часть реплик остаётся китайской, хотя имя говорящего переведено: «Чак: 也不用担心酒钱，她是这里的老客户，下次我们会连本带利一起收取的。», «賽琳娜夫人：“魔术师”小姐？！？» (боковая строка внизу экрана, `WBP_HUDAside`). То же с облачками NPC над головой: Эдит «麦克斯受什么刺激了，最近疯疯癫癫的。», Макс «啊！啊！血……血！», Эстер, Гильчи, «Таинственный покупатель». `賽琳娜夫人` — ник персонажа игрока, его не переводим.

## Первопричина
**Эти реплики присылает сервер готовым китайским текстом. Их нет ни в одной клиентской базе, поэтому перевести их нечем.** Рантайм к ним подключён, но словаря нет.

Доказательства:
1. **Путь показа (байткод `Gameplay/NetEntities/Comps/FlowchartActionComponent.luac`, выгружен `c7extract save`, константы разобраны `temp/bcdump/bcdump.lua` через `jit.util`).** Серверное сообщение `RetMsgFlowchartSay` (строки 299–354, 13 параметров) вызывает `TableDataManager:GetLangStr`, проверяет `<Empty>` и по типу сообщения зовёт `SayFun`:
   - `ASIDE_TALK` (стр. 48–72) → `TalkSystem:ShowCustomAsideTalk`: боковая строка «Имя: реплика»;
   - `BUBBLE` (стр. 74–77) → `QuestUtils.GetFormatTalkText` → `GossipSystem:PlayBubbleByEidOrUid`: облачко;
   - `BOTTOM_BUBBLE` (стр. 79–92) → `GossipSystem:PlayBottomBubble`.

   Ловушка подтвердила это стеком: облачко Эдит пришло из `FlowchartActionComponent.lua:76` ← `:350`.
2. **Текста нет на клиенте.** Побайтный поиск по всем 38 модулям `StringDB_CN_Data*.luac` (выгружены в `D:\gameDev\c7extract\out\raw\...\LanguageData\`) не нашёл ни одной из 8 пойманных реплик. Поиск проверен на известных строках: `都是一群神秘学疯子，神经兮兮的。` → `StringDB_CN_Data`, `“魔术师”小姐？您还好吗？` → `_talkother`. В выгрузке таблиц KSBC (TASK-061, 1395 таблиц, `AsideTalkData` 1755 строк без CJK) этих реплик тоже нет. Нет и близких вариантов в батчах. Единственный похожий случай: в батче `…神经兮兮的。`, а на экране `…神经兮兮的……`. Серверная версия текста отличается от клиентской.
3. **Квестовых флоучартов на клиенте нет.** `Data/Flowchart/` содержит 101 файл: только `Flowchart_ClientAI_*` (поведение NPC) и `Flowchart_ClientGamePlay_*` (мини-игры).
4. **Рантайм к ним уже подключён.** Наш `TableDataManager:GetLangStr` (`Init.lua:6877`) отдаёт сырой китайский в `repairLiveString(..., "RawText", index)` (`Init.lua:6904-6913`). Облачка проходят через ремонт `GossipSystem.PlayBubbleByEidOrUid` (`Init.lua:11077`). Если строка попадёт в шарды, перевод на экране, по коду, появится без новых хуков. В игре это не проверено.
5. **Английский патч этот класс не решает.** В squid 2.8.4 и Lani27 нет обработки `RetMsgFlowchartSay` / `ShowCustomAsideTalk`, нет и этих строк (`reference/cpdd-english`).

Другие серверные сообщения с текстом в том же компоненте (тот же класс, тоже не покрыты):
- `PlaySingleBlackScreenSubtitles` / `PlayMultiBlackScreenSubtitles` (стр. 736–753, поле `Text`): титры на чёрном экране;
- `OnMsgChangeTaskStepDescription` (стр. 636): описание шага задания;
- `OnMsgPlayNoCutDialog` (стр. 693).

## Почему нельзя выгрузить всё разом
Полный корпус есть только на сервере. Офлайн его нет: ни в паках, ни в KSBC, ни в кеше хотфиксов (хотфиксы — сжатые патчи кода, `display_trap_hotfix.txt`). Поэтому полный список берётся только **сбором на стороне клиента в момент прихода сообщения**, плюс внешние источники (см. этап 5).

## План

### Этап 1. Сборщик серверного текста (dev, `AbsruServerText.lua`, флаг `ServerTextCorpus`)
- Обернуть методы класса `FlowchartActionComponent`: `RetMsgFlowchartSay`, `PlaySingleBlackScreenSubtitles`, `PlayMultiBlackScreenSubtitles`, `OnMsgChangeTaskStepDescription`, `OnMsgPlayNoCutDialog`. Модуль `Gameplay.NetEntities.Comps.FlowchartActionComponent`, класс-компонент через `DefineComponent`. Как достать класс, проверить в игре по `self.__cname` и статусу хука, как в `AbsruDisplayTrap`.
- Писать **все** строки с CJK из аргументов, не только непереведённые. Поля: текст, тип сообщения (`ASIDE_TALK`/`BUBBLE`/…), `templateID`/имя говорящего, текущий квест (`QuestSystem`: ID активного квеста и шага), `inShards`, время.
- Корпус **копится между сессиями**: `Saved/Mods/logs/server_text/corpus-NNN.jsonl` плюс `seen.txt` (хэши), чтобы повторы не писались. Бюджет и лимиты как у ловушки. Без флага ничего не ставится.
- Отдельно проверить, что `GetLangStr` получает именно сырой текст, а не ID: записать `index` и `result` один раз на сообщение.

### Этап 2. Сбор корпуса
- Флаг держится включённым всё время, пока пользователь играет (квесты, Тинген, Бэкленд, побочки). Корпус растёт сам.
- `tools/ServerTextHarvest.ps1`: копирует корпус из игры в `reference/server_text/<билд>/`, дедуп, сверка с батчами по семантике `StringDbOffline.ps1`, отчёт `REPORT.md` (сколько новых, по квестам и говорящим), `-Emit` новых строк в батч для `/translate-pack` с контекстом (говорящий, квест, соседние реплики).

### Этап 3. Перевод
- Отдельный чат `/translate-pack` пачками по мере роста корпуса. Ник игрока не трогаем. Канон имён — TASK-062.

### Этап 4. Рантайм
- После `ShardCompiler.exe` строки попадают в шарды. Проверить в игре, что перевод появляется по уже существующим путям (`GetLangStr` RawText, ремонт облачков).
- Если боковая строка или титры собирают «Имя: текст» до перевода или идут мимо `GetLangStr`, добавить ремонт в обёртке `RetMsgFlowchartSay` по точному ключу до вызова `SayFun`. Решать по логам, не наугад.
- Отличия серверной версии от клиентской («。» против «……»): только точный ключ, без нечёткого поиска (правило AGENTS.md §4).

### Этап 5. Полнота сверх своей игры (исследование, не проверено)
- Китайские вики игры (biligame/huijiwiki «诡秘之主手游») могут содержать тексты квестов. Если там есть полные сценарии, их можно добавить в корпус как источник `source_cn`. Сначала проверить, совпадают ли строки дословно с пойманными.
- Спросить у сообщества английского патча, собирали ли они серверный текст.

## Проверка
- Мок (`temp/luacheck/LuaRun.exe`): библиотека как userdata, класс-компонент с `RetMsgFlowchartSay`, результаты не меняются, дедуп между сессиями, лимит.
- `VerifyPatch.ps1`: `Test-LuaModule` для нового модуля.
- Чек-лист для пользователя (этап 1): скопировать `Init.lua` и `AbsruServerText.lua`. Флаг ставит агент. Поиграть в любой квест с репликами. Должны появиться `logs/server_text/server_text_state.txt` (хук `RetMsgFlowchartSay` в состоянии `installed`, `calls` > 0) и `corpus-001.jsonl`. Агент сразу проверяет, что пойманы реплики, которые пользователь видел по-китайски.
- После этапа 4: те же квесты или похожие облачка показывают русский текст. Квест в баре разовый, поэтому проверять на любых облачках NPC (Эдит, Макс, «Таинственный покупатель» повторяются).

## Итоги исполнения (этапы 1–2, 05.12.2026)
- Код: `AbsruServerText.lua` (dev-only, флаг `ServerTextCorpus`), подключение в `Init.lua` (dev-блок после `DisplayTrap`, `OnPanelOpen`), `VerifyPatch.ps1` проверяет модуль, раздел «ServerTextCorpus (TASK-063)» в `docs/DIAGNOSTICS.md`, `tools/ServerTextHarvest.ps1`.
- Параметры `RetMsgFlowchartSay` в байткоде без имён (13 с `self`), поэтому пишутся все скалярные аргументы, а тип реплики определяется сопоставлением с `SAY_TEXT_TYPE`. Говорящий — `NpcInfo.Name` числового аргумента. Квест — скалярные поля `Game.QuestSystem` с Quest/Ring/Step/Task в имени; байткода `QuestSystem` в выгрузке нет, поэтому раз за сессию пишется `server_text_quest_keys.txt` для выбора точных полей.
- Отклонение от плана: если `LoadFile` не прочитал прошлое состояние, часть корпуса называется `corpus-001-<дата-время>.jsonl` (а не `corpus-001.jsonl`), чтобы не затереть прошлые сессии. Чтение через `LoadFile` в игре ещё не проверялось.
- Контекст для перевода (говорящий, квест, соседние реплики) `-Emit` кладёт в `reference/server_text/<билд>/emit_<батч>.tsv`: в батч его положить нельзя (строгий формат, `ref_en` идёт в ключи шардов). `/translate-pack` этот файл пока не читает.
- Проверено: мок 41/0 (noflag, nolib, main — две сессии с дедупом, limit, error, noload, latelang), `VerifyPatch.ps1` зелёный, `Init.lua` компилируется LuaJIT, `ServerTextHarvest.ps1 -Emit` на поддельной папке игры из мока (known/new, отчёт, батч, контекст). В игре не проверено.

## Промпт для чата исполнения
> Выполни этапы 1–2 из `docs/tasks/TASK-063-server-flowchart-text.md`. Нужен dev-only сборщик серверного текста `AbsruServerText.lua` (флаг `ServerTextCorpus`). Он оборачивает методы `FlowchartActionComponent`: `RetMsgFlowchartSay`, `PlaySingleBlackScreenSubtitles`, `PlayMultiBlackScreenSubtitles`, `OnMsgChangeTaskStepDescription`, `OnMsgPlayNoCutDialog` (байткод в `D:\gameDev\c7extract\out\raw\C7\Content\ScriptOPCode\Gameplay\NetEntities\Comps\FlowchartActionComponent.luac`, разбор констант: `temp/bcdump/bcdump.lua`). Каждую строку с CJK писать с типом сообщения, говорящим, активным квестом и `inShards` в накопительный корпус `Saved/Mods/logs/server_text/` через `SaveStringContentToFile`. Нужны дедуп между сессиями и бюджет. `LuaFunctionLibrary` в игре — userdata, проверять только наличие функций (LESSONS.md). Подключение — dev-блок в `Init.lua`, как у `AbsruDisplayTrap`. Затем мок на `temp/luacheck/LuaRun.exe`, `VerifyPatch.ps1`, раздел в `docs/DIAGNOSTICS.md`, `tools/ServerTextHarvest.ps1` (копия в `reference/server_text/<билд>/`, сверка с батчами, `REPORT.md`, `-Emit`). Перевод не делать. Папку игры только читать, исключение — `absoluteru_dev.lua` и `Saved\Mods\logs\` (AGENTS.md §1). В конце дать пользователю чек-лист из раздела «Проверка» и закоммитить.
