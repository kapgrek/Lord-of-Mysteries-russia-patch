# TASK-053: Гардероб — ложное закрытие панели и не тот актёр

Продолжение [TASK-052](TASK-052-wardrobe-costumes.md). Данные первого запуска: `reference/model_export/raw/2026-11-27_1856/` (`C7_AbsruModel.log`, `wardrobe/index.json`, `wardrobe/scan.json`).

Статус: **исполнено 2026-11-27 (шаги 1–5), ждёт проверки в игре**. Версия патча не менялась, релиза нет.

## Что произошло
Вместо костюмов из превью гардероба выгружены три NPC гильдии (`SK_M_NPC_Ball_Coat`, `SK_F_NPC_Normal_002_Coat`, `SK_M_NPC_Johnson_Coat`). Ни одного костюма игрока.

## Первопричины

### 1. Панель «закрывается» через секунду после каждого открытия
- Лог: 83 пары `wardrobe open` → `wardrobe close` через ~1 с (`index.json`: `opens=83`, `scans=83`, `close_reason = "IsInViewport=false IsVisible=true"`). То есть на каждое открытие приходится ровно один скан.
- `panelOpen` (`AbsruModelProbe.lua:2400-2418`) считает панель закрытой, если **любой** из `IsInViewport`/`IsVisible` вернул false. `IsInViewport` у виджета панели KGUI возвращает false, даже когда панель на экране: панель добавлена не напрямую в viewport (а в слой UIManager), либо `W.panel` — дочерний компонент.
- `wardPanel` (`:2450-2477`) берёт первым любой компонент с uid `Fashion_Main_Panel`, а дочерние компоненты открываются раньше корня и с тем же uid (урок TASK-018, проба 1). Пока `W.open == true`, корень подменяет `W.panel`, но после ложного закрытия следующий дочерний `Open` снова «открывает» гардероб, и выходит цикл open → close.
- Частые `Open` дочерних компонентов (83 за ~5 мин) — это, похоже, перерисовка элементов списка при листании костюмов.

### 2. Выбран актёр NPC, а не превью
- `scan.json` (последнее открытие): превью — `BP_LocalCharacter_C`, `camera_dist=630`, `rendered=true`. Игрок и ~29 `BP_Npc_Monster_C` — на расстоянии ≈350 000 см, `rendered=false`. Есть второй `BP_PlayerCharacter_C` (другой игрок рядом).
- Лог: 18:47:10 — `active=BP_LocalCharacter_C`; 18:47:13 — `via=signature changed` (костюм сменился, это верно); с 18:47:23 и до конца — `active=BP_Npc_Monster_C via=rendered, nearest to camera`.
- `wardChoose` (`:2152-2182`) ищет активного среди тех, у кого есть `changedMs`, а состояние хранится по **пути актёра** (`W.actors[c.path]`). Вывод по данным: при смене костюма `BP_LocalCharacter_C` пересоздаётся с новым путём (или на время перехода `FashionTransition_Panel` пропадает из списка). Новая запись без `changedMs`, и выбор падает на «рендерился и ближе к камере», где в этот момент выигрывает NPC: во время перехода рендерилась сцена гильдии.
- Захват (`:2388`) срабатывает для **любого** активного актёра, чья подпись стабильна `StableSec` и ещё не выгружалась. Новые записи NPC стабильны с первого скана, поэтому каждый новый NPC сразу уходил в выгрузку.

### 3. Texture2DArray (ожидаемо)
По 6 `fail` на костюм — текстуры `*_Array` (`file: no size`), как `RTCTextureArray_FaceControlComponent` в TASK-051. Canvas их не рисует. Не ошибка: пропускать по классу заранее, со статусом `skipped: Texture2DArray`.

## План

### Шаг 1. Открытие и закрытие гардероба
- **Корень панели.** Состояние «гардероб открыт» создаётся только при `Open` компонента, у которого `userWidget` называется как uid (как `isPanelRoot` в TASK-018). Открытия дочерних компонентов с тем же uid при открытом гардеробе только считаются (`child_opens`), при закрытом — игнорируются.
- **Закрытие по событию.** Добавить `M.OnPanelClose(component)` и вызывать его в `Init.lua` в обёртке `Close`/`Destroy`/`OnDestroy`/`Dispose` (`Init.lua:12728-12736`), так же как `OnPanelOpen`, только при `runtimeFixes.ModelProbe`. Закрытие гардероба — когда закрывается **тот же корневой компонент** (сравнение по объекту, не по uid).
- **Опрос как запасной путь.** `panelOpen` проверяет только `IsVisible` корневого `userWidget` и, если доступно, `GetVisibility()` (Collapsed/Hidden = закрыто). `IsInViewport` не использовать для закрытия, только записывать в `open_check`. Закрытие по опросу — только если результат «закрыто» держится 3 скана подряд.
- `index.json`: `opens` — открытия корня, `child_opens`, `close_reason` (`event:<метод>` | `poll:<проверка>` | `timeout`).

### Шаг 2. Какой актёр показывает костюм
- **Ключ — «слот превью», а не путь актёра.** Превью — актёр класса из списка `PreviewClasses` (по умолчанию `{ "BP_LocalCharacter_C" }`). Все такие актёры считаются одним слотом: состояние подписи (`sig`, `sinceMs`, `changedMs`) хранится по слоту, а при смене пути актёра сравнивается подпись. Если подпись та же — продолжаем таймер стабильности, иначе — смена костюма.
- Если актёров класса превью несколько — брать ближайший к камере из рендерившихся; если не рендерился ни один — ближайший к камере.
- **NPC и чужих игроков не брать.** Кандидаты только из `PreviewClasses` плюс персонаж самого игрока (`GetPlayerCharacter`), и последний — только если актёров превью нет весь сеанс гардероба (на случай, если превью окажется на самом персонаже). `BP_Npc_Monster_C` и другие `BP_PlayerCharacter_C` в `scan.json` записывать (для диагностики), но не выбирать и не захватывать.
- **Захват только с активного слота.** Подпись слота держится `StableSec` и ещё не выгружалась → захват.
- Если за 10 с после открытия корня не найден ни один актёр превью — строка `[AbsruModel] wardrobe no preview actor classes=<список классов с camera_dist ≤ 2000>`. Это подсказка, если класс превью окажется другим.
- Лог: при каждой смене активного актёра или его пути — `[AbsruModel] wardrobe active=<класс> path_changed=<yes|no> via=<причина> dist=<см> rendered=<bool>`.
- `scan.json` писать при первом открытии корня, а при каждой смене костюма дописывать запись в `wardrobe/scans.jsonl` (время, активный слот, путь, подпись в сокращении, топ-5 кандидатов по расстоянию). Это нужно для разбора, если снова пойдёт не так.

### Шаг 3. Texture2DArray
В стадии текстур (общий код TASK-051/052) класс `Texture2DArray` (и `TextureCube`, `TextureRenderTarget*`) пропускать до создания RT: `status = "skipped"`, `reason = "<класс>"`. Учитывать отдельно от `failed` в логе и `README.md`.

### Шаг 4. Сбор
`ModelExport.ps1 -Wardrobe` без изменений по смыслу. Добавить в `index.md` раздел «Диагностика»: `opens`, `child_opens`, `close_reason`, классы превью, сколько раз менялся путь актёра превью. Костюмы NPC из прошлого запуска (`raw/2026-11-27_1856`) в `reference/model_export/wardrobe/` не тащить: если они там уже есть, вынести в `wardrobe/_npc_2026-11-27_1856/` (не удалять).

### Шаг 5. Документы
`docs/DIAGNOSTICS.md` (новые флаги `PreviewClasses`, строки лога, `scans.jsonl`), ход исполнения в этом файле, `ROADMAP.md`. Урок в `docs/LESSONS.md`: «`IsInViewport` у панелей KGUI — false при видимой панели; дочерние компоненты открываются с uid корня; актёр превью гардероба пересоздаётся при смене костюма». Версию не поднимать.

## Проверка
**Автоматическая:** `VerifyPatch.ps1`; моки TASK-050/051/052 без регресса; новые моки: (а) дочерние `Open` с uid корня при открытом и закрытом гардеробе; (б) `IsInViewport=false`, `IsVisible=true` → гардероб не закрывается; закрытие по `Close` корня; (в) актёр превью пересоздаётся с новым путём и той же подписью → нет захвата повторно, с новой подписью → один захват; (г) 30 NPC рендерятся ближе, чем превью → не выбираются; (д) `Texture2DArray` → `skipped`.

**Чек-лист для пользователя:**
1. Переустановить пакет (игра закрыта): `build\Lord-of-Mysteries-Russian-Patch.exe --payload D:\gameDev\AbsoluteRU\patch_payload`.
2. `absoluteru_dev.lua` не менять (`ModelExport = { Wardrobe = true, Textures = true, GeometryMeshes = 0 }`).
3. Зайти в мир, открыть гардероб, листать **по 10–15 с на костюм**, закрыть гардероб, выйти. В C7.log: `wardrobe open` — один раз на открытие гардероба, `costume #n name=…` с именами костюмов игрока, не NPC.
4. `tools\ModelExport.ps1 -Wardrobe`, открыть `reference/model_export/wardrobe/index.md`.

## Ход исполнения (2026-11-27)
- **Шаг 1** (`AbsruModelProbe.lua`): `wardPanel` открывает гардероб только корнем (`userWidget` == uid), дочерние `Open` → `child_opens` / `child_opens_closed`, при 5 дочерних без корня — строка `wardrobe no root`. Новый `M.OnPanelClose(component, method)` вызывается из обёртки `Close`/`Destroy`/`OnDestroy`/`Dispose` в `Init.lua` (одна строка, новых локальных нет); закрытие только по тому же объекту корня, `close_reason = event:<метод>`. `panelOpen` — `IsVisible` + `GetVisibility` (1/2 = закрыто), `IsInViewport` только в `open_check`; закрытие опросом — 3 скана подряд (`poll:…`). Цепочка тиков привязана к номеру открытия (`W.gen`): повторное открытие не плодит параллельные тики. Строка `wardrobe close` получила `reason=`.
- **Шаг 2:** `PreviewClasses` (флаг, по умолчанию `{ "BP_LocalCharacter_C" }`). `wardChoose` выбирает только актёра превью (несколько — рендерившийся и ближе к камере), игрока — пока превью не видели с открытия корня. Состояние подписи — один слот `W.slot` (путь, подпись, таймер): новый путь с той же подписью таймер не сбрасывает (`path_changed=yes`, `preview_path_changes`). Актёры превью и игрок подписываются каждый скан вне `FrameBudgetMs` и лимита 32 кандидатов (в прошлом прогоне кандидатов было ровно 32); NPC подписываются раз в 10 сканов и только для диагностики. `scan.json` — первый скан первого открытия; `scans.jsonl` — строка на каждую смену слота/подписи (топ-5 по расстоянию); строка `wardrobe no preview actor classes=…` через 10 с без превью; `index.json` + `child_opens`, `preview_classes`, `preview_path_changes`, `signature_changes`.
- **Шаг 3:** `texSkipClass` — `Texture2DArray`, `TextureCube`, `TextureCubeArray`, `VolumeTexture`, `TextureRenderTarget*` → `status = "skipped"`, `reason = <класс>` до RT; `summary.unsupported`, `skipped=` в строках `textures done=…` и `costume #…`.
- **Шаг 4** (`ModelExport.ps1`): раздел «Диагностика последней сессии» в `index.md`, копия `last_scans.jsonl`, в README костюма строка «Пропущены (класс не рисуется Canvas)» отдельно от «Не выгружены». Костюмы NPC из `raw/2026-11-27_1856` вынесены в `reference/model_export/wardrobe/_npc_2026-11-27_1856/` (не удалены, реестр новых сборок начинается с нуля).
- **Шаг 5:** `DIAGNOSTICS.md` (гардероб: корень, закрытие, `PreviewClasses`, слот, `scans.jsonl`, новые строки лога), урок в `LESSONS.md`, `ROADMAP.md` (строки 13–14).
- **Проверка без игры:**
  - `ward_mock.lua` (панель с `IsInViewport=false` во всех сценариях): a — 3 костюма превью, `T_Head_Array` → `skipped`, закрытие `poll:` после 3 сканов; b — превью нет, 2 костюма игрока (`player (no preview actor)`); c — S1/S2 пропущены, S0/S3 выгружены; d — общая текстура один раз, `_2`; **е (а+б)** — дочерние `Open` до/после корня: `opens=2`, `child_opens=2`, `child_opens_closed=3`, закрытие `event:Close` (дочерний `Close` игнорирован), повторное открытие, закрытие `event:Destroy`; **f (в)** — актёр превью пересоздан с той же подписью → нет захвата, с новой → один захват, `preview_path_changes=2`; **g (г)** — 35 рендерящихся NPC ближе превью, превью последний в списке: выбран и захвачен только `BP_LocalCharacter_C` (`candidates=33`), `scans.jsonl` пишется.
  - Регресс TASK-050/051: моки пробы a–e совпадают с дампами TASK-052; t отличается только новым `unsupported` в `summary` и `skipped=0` в строке `textures done=`; `asset_regress` probe/retainer/full, plain и rich — без отличий (rich — после нормализации адресов `table: 0x…`).
  - `ModelExport.ps1 -Wardrobe` на поддельной игре (сценарии g и a): костюмы превью, раздел «Диагностика», `T_Head_Array` в «Пропущены».
  - `VerifyPatch.ps1`: OK (`Init.lua` 182/190, `AbsruModelProbe.lua` 113/180).
- **Не проверено:** что `BP_LocalCharacter_C` — действительно превью во всех режимах гардероба и что `Close`/`Destroy` корня `Fashion_Main_Panel` реально вызываются при закрытии; если нет — сработает опрос (`poll:`), а при чужом классе превью — строка `wardrobe no preview actor`.
