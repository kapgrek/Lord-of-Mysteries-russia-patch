# Диагностика для разработки (AbsruDiagnostics)

Одна сборка для всех. Без файла флагов разработчика патч работает как обычно: в `C7.log` три строки после старта, все пишутся в `after_main` (`[CPDDRuntimeFix] cyrillic font mode=…`, `text fit mode=… early_nested=…` и `v2.9.9-RU active hooks_installed=N`; в режимах `cap` / `measure`, если проба `ForceLayoutPrepass` к этому моменту ещё не прошла, позже добавится `text fit prepass=ok|missing`), модуль диагностики не загружается, в горячих путях `Init.lua` добавлена одна проверка `runtimeFixes.Diag ~= nil`. С файлом флагов сборка собирает данные для следующих этапов:

- **этап 4** (шрифт через CompositeFont): какие FontObject/Typeface реально рисуют кириллицу;
- **этап 5** (подгонка текста по измерению, удаление мёртвых костылей): какие хуки, спеки и ветки ремонта ни разу не сработали или ни разу не изменили текст, где текст не помещается;
- **этап 8** (русификация картинок): какие текстуры показываются на каких экранах.

Диагностика **только наблюдает**: не вызывает `SetText`, `SetFont`, `ForceLayoutPrepass`, не меняет `LetterSpacing` и не трогает виджеты. Замеры до перевода (`need_pre`), результаты подгонки (`fit`) и пробу `ForceLayoutPrepass` ей передаёт `Init.lua` (`runtimeFixes.TextFit`, TASK-011) через `D.PreMeasure`, `D.NoteFit`, `D.NoteApi`. План и обоснование: [tasks/TASK-005-diagnostics.md](tasks/TASK-005-diagnostics.md).

| Что | Где |
|---|---|
| Модуль | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruDiagnostics.lua` (в пакете, но загружается только при файле флагов; в `manifest.lua` его нет) |
| Точки вызова | `Init.lua`: чтение флагов (строки 2–12), запуск модуля после `local runtimeFixes = {}` (~1409), `Attach` после `walkWidgetDescendants` (~2163), вставки `runtimeFixes.diagWrap(...)` / `runtimeFixes.Diag` из TASK-005 §4 |
| Файл флагов (в игре) | `…\C7\Saved\Mods\lua\absoluteru_dev.lua` — в пакете его нет, установщик его не создаёт и не удаляет. Агент может править его сам (и чистить `Saved\Mods\logs\`), AGENTS.md §1 |
| Данные (в игре) | `…\C7\Saved\Mods\logs\absru-s<слот>-*` (или `…\Saved\Mods\absru-s<слот>-*`, если папку `logs` создать не удалось; видно по `dir=` в маркере) |
| Сбор и отчёты | `tools/CollectDiagLogs.ps1` → `reference/logs/<yyyy-MM-dd_HHmm>/report/` |

## Включение

Создать `…\C7\Saved\Mods\lua\absoluteru_dev.lua`:

```lua
-- AbsoluteRU: диагностика для разработки. Удалите файл, чтобы выключить.
return {
    Enabled = true,          -- главный выключатель
    VerboseLog = true,       -- Loader.Features.DiagnosticsMode = true (reportVerbose в C7.log)
    Hooks = true,            -- счётчики хуков/спеков/веток -> hooks.json
    Untranslated = true,     -- CJK/английский в виджетах и промахи StringDB -> untranslated-*.jsonl
    Overflow = true,         -- переполнение текста -> overflow-*.jsonl
    Fonts = true,            -- сводка шрифтов -> fonts.json
    Images = true,           -- ресурсы кистей Image -> images-*.jsonl
    PanelWalk = true,        -- собственный обход панели после Open (нужен для Untranslated/Overflow/Images)
    FrameBudgetMs = 2.0,     -- не больше N мс работы диагностики за тик
    TickSeconds = 0.05,      -- период тика, пока очередь не пуста
    FlushSeconds = 30,       -- период сброса на диск
    PartKB = 512,            -- размер части JSONL
    SessionMB = 32,          -- потолок на сессию; дальше только счётчики "dropped"
    Slots = 5,               -- ротация сессий (s1..s5)
    PanelWalksPerUid = 3,    -- обходов одной панели за сессию
    -- CyrillicFont = "typeface", -- режим кириллицы: "face" (по умолчанию) | "typeface" | "off"
    -- CyrillicTitleFace = "NotoSerif_Regular", -- для "face": чей face поставить в Title (по умолчанию "Aleo_Regular")
    -- TextFit = "cap",      -- подгонка текста: "legacy" (по умолчанию, пороги v2.9.6) | "cap" (legacy + уменьшение по исходной разметке) | "measure" (v2.9.7)
    -- EarlyNested = false,  -- выключить ранний перевод вложенных компонентов (для сравнения)
    -- StringDbDump = true,  -- выгрузка ключей всех модулей StringDB -> stringdb-*.jsonl (TASK-033, одна dev-сессия)
}
```

Выключение: удалить `absoluteru_dev.lua`.

### Флаг `CyrillicFont` (TASK-006, TASK-009, TASK-010)
Перекрывает релизную константу `CYRILLIC_FONT_MODE` в `Init.lua` (с v2.9.6 — `"face"`). Читается, только если в файле `Enabled = true`. Это не наблюдение, а смена поведения, поэтому флаг по умолчанию закомментирован. Другие значения (в том числе удалённые `subfont` и `cultures`) игнорируются, и работает режим по умолчанию.
- `"face"` (TASK-009, TASK-010; по умолчанию) — в `Font_Aleo.CompositeFont.DefaultTypeface.Fonts` заменяется `FontFaceAsset` у трёх записей: `Title` → face записи `Regular`, `Title_SDF` → face `Regular_SDF`, `Title_SDF_HeadName` → face `Regular_SDF`. SDF-запись получает только SDF-face (путь содержит `_SDF`), обычный face в неё не ставится. Все face берутся из уже прочитанной структуры, по пути не загружаются. Все замены пишутся в одну копию `CompositeFont` (`Fonts:Set`, иначе `Remove` + `Insert`), и она присваивается обратно один раз. Затем путь face каждой записи читается обратно, число записей сверяется, вызывается `C7FunctionLibrary.FlushFontCache()`. При любой ошибке **все** записи возвращаются к прежним face (они удерживаются через `AddToRoot`), и включается `"typeface"`. Если нет записи-цели или записи-источника SDF (например, `Regular_SDF`), эта замена пропускается (`skip(…)` в логе), остальные выполняются. Запись `Title` обязательна: без неё ничего не пишется, и включается `"typeface"`. Подмена Title → Regular в виджетах в этом режиме не выполняется: пропорциональную кириллицу даёт сам шрифт, включая RichText и текст из данных.
- Флаг `CyrillicTitleFace` влияет только на запись `Title`: `"Aleo_Regular"` (по умолчанию, face записи `Regular`) или имя SubTypeface `Font_Aleo` — `"NotoSerif_Regular"`, `"NotoSansCJKsc_Regular"`, `"NotoSans_Regular"` (первый face записи, у которой путь содержит `/Fallback/<имя>.`). SDF-записи всегда получают `Regular_SDF`: у Fallback-шрифтов SDF-версии нет. Тест `NotoSerif_Regular` (v2.9.5, TASK-010) выглядел так же, как `Aleo_Regular`: в сборке игры у этого face кириллицы нет, и она уходит в `NotoSansCJKsc_Regular`. Кириллица с засечками возможна только через свой face (этап 4b).
- `"typeface"` — откат: у виджетов с кириллицей в `Font_Aleo` typeface `Title` меняется на `Regular` (`Title_SDF` → `Regular_SDF`, если такой есть). Текст, который игра выставляет сама (RichText, данные), остаётся Mincho (TASK-007).
- `"off"` — авторские typeface.

Во всех режимах текст с кириллицей в шрифтах не-Aleo (`Font_Mistery`, `Font_Aleo_Update`, Roboto) переводится на `Font_Aleo` (typeface `Title` или `Regular`), `LetterSpacing` у кириллицы — max(0, авторский) (до v2.9.7 — 0); при возврате виджета к тексту без кириллицы авторский шрифт восстанавливается. RichText не трогается.

**Когда применяется.** `face` пишется при загрузке `Init.lua` (кадр 0, до экрана загрузки, пока Slate не закэшировал шрифт). Если `Font_Aleo` на кадре 0 ещё не загружен, попытка повторяется в `after_main` (хук 1500, перед выводом строки). В строке режима `applied_at=load|after_main` — когда запись прошла успешно. Правка живёт только в памяти до выхода из игры.

Итог — одна строка в C7.log:
- `face`: `[CPDDRuntimeFix] cyrillic font mode=face title=<путь face> title_sdf=<путь face|skip(…)> title_sdf_headname=<путь face|skip(…)> write=<ok(set)|ok(insert)|err> verify=<ok|fail> flush=<ok|missing|err> applied_at=<load|after_main>` (и `source=<CyrillicTitleFace>`, если он не `Aleo_Regular`). Причины пропуска: `no_entry` (нет записи-цели), `no_source:<запись>`, `not_sdf`, `face_unreadable`, `no_face:<имя>` (для `Title`);
- при откате `mode=typeface reason=<…> title=… … title_typeface=Regular`; `reason` = `no_title`, `title_face_unreadable`, `no_face:<имя>`, `write:<ошибка>`, `verify_count`, `verify_no_entry:<запись>`, `verify:<запись>`, `flush`;
- `typeface` по флагу: `mode=typeface title_typeface=Regular`;
- `Font_Aleo` не загрузился: `mode=off reason=Font_Aleo_not_loaded requested=<режим> stage=<load|after_main>` (для `face` строка со `stage=load` заменяется результатом повтора в `after_main`).

То же пишется в `fonts.json → cyrillic_font` (`title`, `title_sdf`, `title_sdf_headname`, `source`, `previous` — прежние face через запятую). Режим выбирается при загрузке `Init.lua`, но строка выводится в `after_main`, прямо перед `active hooks_installed=`: `Log.Info` до инициализации логгера игры в C7.log не попадает (TASK-007).

**История.** `subfont` (v2.9.2–v2.9.5) откатывался всегда: `FInt32Range` в slua непрозрачен (TASK-008). `cultures` (v2.9.4–v2.9.5) давал `verify=ok`, но на экране ничего не менял (TASK-009). Оба режима, флаги `CyrillicCultureSub` и `CyrillicFlush` и проба `FInt32Range` удалены в v2.9.6 (TASK-010). Папку `Saved\Mods\logs\` можно удалить вручную (Lua удалять файлы не умеет).

### Флаг `TextFit` (TASK-011, TASK-013)
Перекрывает релизную константу `TEXT_FIT_MODE` (с v2.9.8 — `"legacy"`, блок `runtimeFixes.TextFit` в `Init.lua`). Значения: `legacy` | `cap` | `measure`, остальные игнорируются. Читается, только если `Enabled = true`.
- `"legacy"` (по умолчанию) — стилизация v2.9.6: авторский + 2, пороги по длине строки (`> 14` / `> 10` / `> 6` символов), выключенный перенос у «заголовков» по подстрокам имени и у синергий, `LetterSpacing` 0 у кириллицы. Замеров нет. В v2.9.7 по умолчанию был `measure`, он дал 1018 переполнений против 251 (TASK-013).
- `"cap"` (TASK-013, на проверке). Сначала ровно `legacy` (размер, перенос, интервал); этот размер — **потолок** (`cap`) и стартовая точка, крупнее он не становится. Дальше кириллица уменьшается только при надёжной мерке, снятой **на разметке исходного текста** перед нашей первой заменой (`PreMeasure`):
  - слот фиксирован (`have_pre > need_pre + 1`) → бюджет = ширина слота до перевода (с переносом — высота, если фиксирована высота);
  - слот авторазмерный → бюджет = ширина исходного текста × 1,15 (с переносом — высота × 1,25). Ширину исходного текста `PreMeasure` берёт после `ForceLayoutPrepass` (закэшированный desired size может принадлежать тексту-заглушке Blueprint) и только для того русского текста, который её заменил: у переиспользованного виджета с другим текстом этой мерки нет;
  - иначе (нет разметки исходного текста) — ничего не замеряется, размер = `cap`, `TextFitNoBudget + 1`. Геометрия родителя и разметка нашего текста бюджетом **не бывают**: авторазмерный родитель растёт вместе с текстом;
  - `need ≤ budget + 1` → `cap`; иначе размер = max(min, cap × budget / need), шаг 0,5, min = min(cap, max(12, 0,6 × авторский)); не больше 2 перезамеров, `fail` / `noeffect` — как у `measure`. Результат кэшируется по тексту и `cap`: повторные проходы ничего не замеряют. Отложенный замер — не больше 24 виджетов и 2 мс за тик; `ForceLayoutPrepass` вызывается только у виджетов с разметкой исходного текста.
  - В строках `fit` поля `mode = cap`, `cap` (размер legacy), `size_pre` (авторский); в `overflow` — `cap`. В `fit.md` — раздел «Уменьшено ниже v2.9.6».
- `"measure"` (v2.9.7, только для сравнения). Текст получает авторский размер, авторский перенос и `LetterSpacing` = max(0, авторский) у кириллицы (у прочего текста — авторский шрифт и интервал). Размер кириллицы уменьшается, только если замер показывает, что текст не помещается:
  - замер: `ForceLayoutPrepass()` + `GetDesiredSize()` против `GetLocalSize(GetCachedGeometry())`;
  - доступная ширина: собственный слот, если он фиксирован (до перевода был шире текста, или после раскладки текущего текста не равен ему); для авторазмерного виджета — до правого края родителя, но не меньше ширины исходного текста `need_pre`; `ScrollBox`-родитель не ограничивает. С авторским переносом сравнивается высота фиксированного слота;
  - размер = max(min, авторский × budget / need), шаг 0,5; min = max(12, 0,6 × авторский) (меньше 12 — авторский); не больше 2 перезамеров; размер только уменьшается;
  - на min не помещается → остаётся min, `TextFitFailed`, строка `fit` с `kind = fail` (в `fit.md` — список на сокращение перевода);
  - после `SetFont` замер не уменьшился пропорционально (±10 %) → `TextFitNoEffect`, строка `kind = noeffect`, второй попытки нет;
  - текст и размер не менялись с прошлой подгонки → ничего не замеряется (повторные проходы `delayed` / `extended` работы не добавляют). Размер, который игра выставила сама (не наш и не авторский), становится авторским;
  - нулевая геометрия (виджет ещё не прошёл layout) или слот нельзя классифицировать до раскладки → отложенный замер: таймер `Game.NewUIManager:AddTimerWithFunction` каждые 0,05 с, до 2 мс на тик, до 10 попыток; невидимые виджеты пропускаются;
  - нет `ForceLayoutPrepass` (`prepass=missing`) → каждый шаг ждёт следующей раскладки (один шаг на тик);
  - RichText (нет своего `Font`) и Esc-меню не трогаются. Синергии Автошахмат: перенос выключен, `SetRenderScale(0.7)` у `title_fetter`, размер — той же подгонкой.
  - Почему не подошёл: старт с авторского размера (21–27 вместо 14–16 у legacy), а бюджет авторазмерного слота брался по родителю, который к моменту замера уже растянут русским текстом, поэтому почти всё «помещалось» (TASK-013, LESSONS).

Метрики (`session.json → metrics`): `TextFitMeasured`, `TextFitShrunk`, `TextFitFailed`, `TextFitDeferred`, `TextFitNoEffect`, `TextFitNoBudget` (cap), `TextFitMs`, `TextFitMsMax`; режим — `session.json → text_fit` (v2.9.9+). Строка C7.log: `[CPDDRuntimeFix] text fit mode=legacy early_nested=<on|off>` или `text fit mode=<cap|measure> prepass=<ok|missing|pending> early_nested=<on|off>`; при `pending` позже одна строка `text fit prepass=<ok|missing>` (может не попасть в C7.log до входа в аккаунт, LESSONS TASK-008; значение есть и в `session.json → api.ForceLayoutPrepass`).

### Флаг `EarlyNested` (TASK-011)
`EarlyNested = false` выключает ранний перевод вложенных компонентов (`EARLY_NESTED_REPAIR` в `Init.lua`). По умолчанию вложенный компонент (элемент списка, подвкладка), чей корень уже прошёл `Open`, переводится сразу после своего `Open` / `Refresh` — только собственное дерево, без `_childComponents`. Не трогаются Esc-меню, корни из `ClassHookedPanelUids` и `targetedPanelRepairUids`, Автошахматы. Проходы `delayed` и extended остаются страховкой. Метрики: `NestedEarlyRuns`, `NestedEarlyLabels`, `NestedEarlyMs`, `NestedEarlyMsMax`.

### Подсказки Автошахмат (TASK-016, v3.0.1)
При `VerboseLog = true` в C7.log:
- `autochess tip hint shrink widget=<имя> panel=<внешний Blueprint> owner=<ближайший Blueprint> size=<до>-><после>` — один раз за сессию, когда строка «Дважды щёлкните по портрету фигуры…» (id 056763, таблица `runtimeFixes.TextFit.HintSources` / `HintEnglish`) уменьшена вдвое (минимум 10 pt, перенос не меняется);
- `autochess piece skill fit need=<X>x<Y> have=<X>x<Y> scale=<s> wrapAt=<px|authored|missing>` — первые 5 подгонок `RichTextBlock_Detailed` в `AutoChess_Tips_PieceTips` (`Refresh` / `OnRefresh`): `scale=1.00` — текст помещается; `wrapAt=authored` — масштаб без смены переноса (замер после переноса не удался); `missing` — у RichText нет `SetWrapTextAt` (ещё строка `autochess piece skill fit api WrapTextAt=missing` и `session.json → api["RichText.SetWrapTextAt"] = false`).

### Пробы TASK-019 (v3.0.3)
Работают только при загруженном модуле диагностики (`absoluteru_dev.lua` с `Enabled = true`), в обычной сборке их нет.
- **TrainTrade (`probes.traintrade_tabledata`).** В `after_main` и ещё раз при первом `Open` панели `TrainTrade*` модуль перечисляет ключи `Game.TableData` (и таблицы `__index` метатаблицы), в имени которых есть `train` / `station` / `route`, и для первых 16 записывает поля одной строки: у таблицы — первую строку, у хелпера `Get…Row` — первую строку таблицы из соседнего `Get…Data` / `Get…DataTable` / `Get…Table` (строки ≤ 180 байт, числа, bool, до 24 полей). В C7.log: `[AbsruDiag] probe traintrade stage=<after_main|panel:<uid>> helpers=<имена через запятую>` (строка из `after_main` обычно теряется, TASK-008; нужна строка `stage=panel:…`). По этим именам решается, какие хелперы добавить в `generatedRowRepairAllowlist` (R2).
- **`style_changes`.** `translateTextWidget` снимает размер, typeface и `AutoWrapText` до стилизации и после неё (`D.StyleSnapshot` / `D.NoteStyle`). Если что-то изменилось, счётчик `style_changes` растёт у всех открытых scope (`panels[]` и `hooks[]` в `hooks.json`), а в поток `fit` пишется строка `kind = "style"` (`size_pre → size`, `mode` = `face:A>B` / `wrap:false>true`, `reason` = scope прохода, например `panel:Settings_Panel:delayed`). Отчёты: `late.md` (колонка `style_changes` у проходов и классов), `fit.md` (раздел «Смена стиля без смены текста»).
- **Таймлайн настроек (`probes.settings[]`).** На каждое `Settings_Panel.Open` (до 20) — запись `t`, `first_refresh_ms` / `last_refresh_ms` / `refreshes` / `classes` (вызовы `Refresh` / `OnRefresh` классов `Settings_*_Item`: обёртки уровня класса ставятся на первом `UIComponent.Open` пункта, поэтому первые пункты самого первого открытия могут не попасть) и `passes[]` — проходы панели (`reason`, `at_ms` от `Open`, `ms`, `labels`, `widgets`, `style_changes`). Время — `os.clock` (время процессора, шаг ~1 мс). Сводка — в `late.md → Пробы TASK-019`. С v3.0.6 (TASK-021) панель узнаётся по `__cname == "Settings_Panel"`: у дочерних компонентов `uid` тоже `Settings_Panel`, раньше каждый их `Open` создавал запись и лимит 20 уходил на первое открытие.
- **Повторный захват авторского размера (v3.0.6, TASK-021).** `TextFit` помнит по пути виджета (`GetPathName`, до 4096 путей) авторский размер и размер, который поставил сам. Если новое состояние того же виджета застаёт на нём наш размер, авторским берётся сохранённый; при Diag это счётчик `TextFitStateRecaptured` и строка `fit` `kind = "recapture"` (`size_pre` — наш размер на виджете, `size` — сохранённый авторский).

### Проба TASK-020 (v3.0.4)
- **Карточки фигур Автошахмат (`probes.tips_desc[]`).** Обёртка `DescFormulaHelper.GenerateTipsDesc` в `Init.lua` для первых 20 уникальных входов пишет `tips` (вход `tipsString`), `result` (ответ оригинала), `mark_tag`, `tips_cjk` (есть ли во входе китайский), `in_shards` / `shard` (точный перевод входа в шардах) и, если перевод есть, `trial_ok` / `trial` — вызов оригинала на переведённом шаблоне под `pcall` (строки ≤ 4096 байт). В C7.log на каждую запись: `[AbsruDiag] probe tipsdesc n=<N>`. Поле `caller` (с v3.0.5) — стек вызова (`debug.traceback`, ≤ 1500 байт), чтобы найти таблицу, из которой идёт шаблон.
- **Непереведённые шаблоны (`probes.tips_missing[]`, v3.0.5).** Каждый китайский вход `GenerateTipsDesc` без перевода в шардах (уникально, до 300). Выгрузка в батч: `StringDbGaps.ps1 -EmitProbe <батч> -Logs … -Sid …` (берёт и `tips_desc[].tips`), потом перевод через `/translate-pack` или один агент `ru-translator`. Чтобы собрать все фигуры, достаточно открыть их карточки в магазине/энциклопедии Автошахмат.

### Проба TASK-022 (v3.0.7)
- **Почему проход не перевёл (`probes.text_skip[]`).** Только при загруженном модуле диагностики. `translateTextWidget` (`Init.lua`) проверяет, есть ли у текста виджета **точный** ключ в шардах (`lookupGeminiText(text)` не nil и не равен тексту), и если виджет всё равно остался без изменений, пишет `D.NoteTextSkip(widget, text, reason)`. `reason`: `talkcontent` / `esc` — ранний выход (виджет реплик, заблокированное меню ESC); `cache` — `visibleTextCache` вернул исходник; `miss` — запись в `VisibleMiss` (кэш непереведённого); `user` — виджет пользовательского контента, после перевода остался китайский или строка из одного иероглифа; `unchanged` — прочее. Запись: `t`, `path` (`GetPathName`, ≤ 512 байт), `text`, `reason`, `scope` (текущий проход, например `panel:TaskBoardPanel:delayed`); уникально по «путь|текст|причина», до 200. В C7.log один раз: `[AbsruDiag] probe textskip n=1`. Сводка — `late.md → Пробы TASK-022`. Если текст обход видит, а записи нет, проход до виджета не дошёл.

### Проба TASK-023 (v3.0.9)
- **Аргументы реплик NPC (`probes.npc_args[]`).** Только при загруженном модуле диагностики. Обёртка late-class с `args = true` (`NPCTalkTextComp`, `Init.lua` → `installLateLabelClassHooks`) после `lateLabelArgs` вызывает `D.NoteNpcArgs(method, count, before, after)`. Запись: `t`, `method` (`NPCTalkTextComp.ShowContent` и др.), `types` (типы аргументов через запятую, без `self`), `args[]` — для строки `before` и `after` (первые 80 байт до и после замены; `after` только если строка изменилась), для числа и boolean `value`, для таблицы `keys` (до 8 ключей). Уникально по «метод|типы|первая строка», до 50. В C7.log один раз: `[AbsruDiag] probe npcargs n=1 <метод> (<типы>)`. Как читать: реплика пришла строкой и `after` русский — перевод доходит до `ShowContent`; строка без `after` — ключа нет в шардах; только `number`/`table` — текст берётся внутри по ID, args-хук бесполезен.

### TASK-024 (v3.0.10)
- **Реплика окна NPC (`npctalk exact`).** `translateTextWidget` по-прежнему пропускает `*talkcontent*` (сюжетные диалоги печатаются по буквам), кроме одного случая: путь виджета содержит `P_NPCTalk` и `WBP_NPCTalk_Text` (без `Sequence_Panel`), а весь текст — точный ключ шарда с переводом без CJK (`runtimeFixes.npcTalkExactText`). Тогда текст заменяется, `noteSkip` не пишется. `LateLabelClasses.NPCTalkTextComp` чинит `RTB_TalkContent` после `ShowContent`. При загруженном модуле диагностики: `D.NoteNpcTalkExact` считает срабатывания (`S.npcTalkExact`), в C7.log один раз `[AbsruDiag] npctalk exact n=1`.
- **Полный текст `src=data`** — поле `clip` и лимит 4096, см. таблицу файлов ниже.

### Проба TASK-025 (v3.0.10)
- **Совет экрана загрузки (`probes.loading`).** Только при загруженном модуле диагностики. `LateLabelClasses.Loading_Panel` (`probe = "loading"`) оборачивает методы класса `P_LoadingDefault` по шаблонам `^Refresh ^OnRefresh ^Update ^Show ^Set ^Play Tip Timer ^On` и после каждого вызова переводит `RTB_Tips`; список обёрнутых методов — строка `installed late-label class hook Loading_Panel: …` в C7.log (только с `VerboseLog`/`DiagnosticsMode`, как у всех `installed …`).
  - `probes.loading.methods` — `{ <класс>: [имена функций] }` для `Loading_Panel` и его базовых классов до `UIComponent` (при первой установке хука, `D.ProbeLateMethods`).
  - `probes.loading.calls[]` — первые 30 вызовов обёрнутых методов (`D.NoteLateProbe`): `t`, `method` (`Loading_Panel.<метод>`), `before` — текст `RTB_Tips` до вызова, `after` — после метода игры, `repaired` — после нашего перевода (≤ 256 байт; нет поля — виджет не найден или пуст).
  - В C7.log на первые 5 смен текста методом (`before ≠ after`): `[AbsruDiag] probe loading tip method=<метод> changed=1`.

### Проба TASK-031 R1 (v3.0.11)
- **Дневник Рассела (`probes.diary`).** `LateLabelClasses.RussellDiary_Panel` (`probe = "diary"`, `args = true`) оборачивает методы класса по шаблонам `^Refresh ^OnRefresh ^Update ^Show ^Set ^On ^Init Page Diary Content`; после каждого вызова переводит `Text_Content` / `Text_Content_1`, китайские строковые аргументы переводит по точному ключу шарда.
  - `probes.diary.methods` / `probes.diary.calls[]` — как у `probes.loading` (текст `Text_Content` до и после вызова).
  - Аргументы методов — в общем списке `probes.npc_args[]` (`method` = `RussellDiary_Panel.<метод>`): по ним видно, получает ли панель полный текст (строка) или ID / таблицу.
  - В C7.log (с `DiagnosticsMode`) один раз: `[CPDDRuntimeFix] diary full text translated len=<байт>`, если аргумент-строку удалось перевести.
  - Как читать: метод с `changed=1` и русским `repaired` — хук ловит смену совета; `repaired` китайский — ключа нет в шардах (текст в пачку перевода через `-EmitList`); китайский совет на экране без записи `changed=1` — совет ставится не методом класса (таймер/другой компонент), его закрывают extended-проходы `P_LoadingDefault` (1–20 с, `panel:P_LoadingDefault:extended-*` в `hooks.json`).

### Проба TASK-028 (v3.0.11)
- **Текст видит только обход (`probes.walk_exact[]`).** Только при загруженном модуле диагностики. `translateTextWidget` (`Init.lua`) передаёт путь каждого полученного виджета в `D.NoteSeenPath(path)` (множество до 8192 путей). Обход панели (0,5 и 2,0 с после `Open`) для текста с латиницей или CJK ищет точный ключ в шардах (`lookupGeminiText` через `D.Attach{ lookupText }`); если перевод есть, без CJK и отличается от текста на экране, пишет запись: `t`, `panel`, `path` (≤ 512 байт), `text` (≤ 256), `walk` (0,5 / 2), `seen`. Уникально по «путь|текст», до 100. В C7.log один раз: `[AbsruDiag] probe walkexact n=1`. Сводка — `late.md → Пробы TASK-028`.
  - Как читать: `seen = false` — наши проходы в это дерево не спускаются (вложенный UserWidget без Lua-компонента): расширить обход или добавить late-хук с путём. `seen = true` — виджет проходы получали, текст ставится позже: late-хук класса или extended-задержки. Ранние выходы (`talkcontent`, `keyprompt`) тоже попадают сюда с `seen = true`, их сверять с `text_skip`.
- **Вкладка «Обзор сюжета» (`probes.taskstory`).** `LateLabelClasses.Task_Main_Panel` (`probe = "taskstory"`) оборачивает методы по шаблонам `^Refresh ^OnRefresh ^Update ^Show ^Set ^On Story Tab` и чинит `WBP_Task_StoryBtn → Text_Name`. `methods` и `calls[]` — как у `probes.loading` (TASK-025); `calls` без `before` и `after` — `findLateLabel` виджет не нашёл. Строка C7.log: `installed late-label class hook Task_Main_Panel: …`; смена текста — `[AbsruDiag] probe taskstory tip method=<метод> changed=1`.
- **Подсказки клавиш (TASK-028 R2, всегда).** `translateTextWidget` не переводит и не стилизует текст без CJK (≤ 24 байт) в виджете `text_key_lua` или по пути с `WBP_KeyPrompt` (путь читается, только если у текста есть точный ключ). `text_skip` с `reason = keyprompt`.

### Выгрузка ключей StringDB: `StringDbDump` (TASK-033 2A, v3.1.0)
- `StringDbDump = true` в `absoluteru_dev.lua` (вместе с `Enabled = true`; по умолчанию выключен). Только для dev-сессии: модуль сам загружает **все** модули StringDB, на это время игра может подвиснуть.
- После `after_main` модуль по очереди (в тиках, в пределах `FrameBudgetMs`) берёт каждое имя из `Loader.Overlays` (сортировка по имени): если bootstrap ещё не слил модуль, вызывает `pcall(require, name)` (запасной путь — `Loader.ReapplyOverlay`), затем читает `Loader.OverlayOriginals[name]` — исходные китайские значения.
- Для каждого уникального непустого значения пишется `{"src":"stringdb_key","sid","module","cn","res"}`: `res` = `runtimeFixes.sourceKey(runtimeFixes.resolveStringDbText(cn))` — хеш результата шага 3 `TranslateDatabaseString` (`lookupGeminiText` → `lookupGeminiTextFuzzy`); нет поля `res` — шаг 3 перевода не нашёл. Текст полный, без `DB_TEXT_MAX`.
- Итог по модулю: `{"src":"stringdb_key_summary","sid","module","rows","unique","written","skipped_long","lossy","capped","failed","error","version"}`. `skipped_long` — строка JSON длиннее 64 КБ; `lossy` — невалидный UTF-8 (в `AsciiJson` стал бы `�`, ключ был бы неверным); `capped` — превышен лимит потока; `failed` — ошибка `resolveStringDbText`; `error` — модуль не загрузился (нет `OverlayOriginals`). Такие cn в пакет не попадают и в игре идут через шарды.
- Отдельный поток `absru-s<n>-stringdb-NNN.jsonl`: свой лимит 64 МБ (не `SessionMB`), части по `PartKB`; итоговые строки пишутся и сверх лимита.
- В C7.log: `[AbsruDiag] stringdb dump start overlays=<n>`, при ошибке модуля `[AbsruDiag] stringdb dump module=<имя> error: …`, в конце одна строка `[AbsruDiag] stringdb dump done modules=<успешно> keys=<записано> skipped_long=… lossy=… capped=… failed=… failed_modules=… overlays=<всего> bytes=… ms=…`.
  - На практике (16.10) эти строки до `C7.log` не доходят. Конец выгрузки определяют по `jsonl`: в `absru-s*-stringdb-*.jsonl` по одной записи `"src":"stringdb_key_summary"` на модуль, всего 38, последней идёт `StringDB_CN_Data_trap`. Ту же сверку печатает `StringDbGaps.ps1 -ImportKeys`.
- Импорт: `CollectDiagLogs.ps1`, затем `tools\StringDbGaps.ps1 -ImportKeys -Logs reference\logs\<дата> -Sid <sid> -GameBuild <билд>` → `source\stringdb\stringdb_keys.json` (`game_build`, `patch`, `sid`, `modules.<модуль>.rows/keys[]`; модули и ключи по ordinal, UTF-8 без BOM, LF; коммитится) и `reference\stringdb_dump\<билд>\resolved.json` (`resolved`: cn → `res` или `null`, для сверки C#-порта, TASK-033 2B). Импорт падает, если у модуля нет итоговой строки или число ключей не равно `written`; модули с `error` и ненулевые `skipped_long`/`lossy`/`capped`/`failed` выводятся предупреждением.

### Пакеты StringDB (TASK-033 2B)
- `tools/ShardCompiler.exe` после шардов строит из `source/stringdb/stringdb_keys.json` по пакету на модуль: `StringDbPack<суффикс>.lua` (суффикс — часть имени после `StringDB_CN_Data`: `""`, `_talk`, …) с `["cn"] = "ru"` или `["cn"] = false` — итог шага 3 `TranslateDatabaseString`, посчитанный C#-портом `lookupGeminiText` ∘ `lookupGeminiTextFuzzy` (побайтно, как Lua). Всегда пишется `StringDbPackIndex.lua` (модуль → суффикс): `Init.lua` грузит только перечисленные в нём пакеты, поэтому отсутствие пакета в лог не попадает. Нет файла ключей — пакетов нет, индекс пустой, StringDB идёт через шарды, как раньше.
- Рантайм: пакет грузится лениво, один раз на модуль, при первом слиянии модуля. Строка → перевод; `false` → шаг 3 пропускается (шаг 5 и `OnDbMiss` как при промахе); `nil` (cn нет в пакете, например после обновления игры) → шарды по требованию.
- В C7.log при диагностике (`absoluteru_dev.lua`): после `data load stats …` по строке на модуль `stringdb pack module=<имя> keys=… hits=… false=… unknown=… unknown_shards=… pack_ms=…` (`unknown` — cn, которых нет в пакете; `unknown_shards` — сколько разных шардов они подняли). Модули, слитые позже, пишут такую же строку при слиянии.
- В обычном режиме тихо, кроме двух случаев: `stringdb pack stale <модуль> unknown=… shards=… (new StringDbDump needed …)` — после слияния модуля `unknown_shards >= 64`; `stringdb pack <модуль> unavailable: …` / `stringdb pack index unavailable: …` — пакет есть в индексе, но не читается (поломка сборки).
- Проверки: `ShardCompiler.exe -CheckResolved reference\stringdb_dump\<билд>\resolved.json` — `sourceKey` результата порта против `res` из игры, критерий 0 расхождений, код выхода 3 при расхождениях (пакеты тогда не пишутся). Запускать сразу после импорта, пока шарды равны сборке, на которой снята выгрузка. `LuaDataCheck.exe` читает и пакеты; `VerifyPatch.ps1` проверяет, что пакет есть для каждого модуля и его `game_build` равен ключам, и пишет WARN, если `game_build` ключей ≠ `installer/supported_game.json → game_build`.

### Процедура после обновления игры
1. `SyncCpdd` / сборка под новый билд, как раньше. Пакеты старого билда остаются верными (результат зависит только от cn), новые cn идут через шарды.
2. Dev-сессия с `StringDbDump = true` → `CollectDiagLogs.ps1` → `StringDbGaps.ps1 -ImportKeys -Logs reference\logs\<дата> -Sid <sid> -GameBuild <новый билд>` → `ShardCompiler.exe -CheckResolved reference\stringdb_dump\<билд>\resolved.json` (0 расхождений; заодно пересобирает пакеты) → `LuaDataCheck.exe`, `VerifyPatch.ps1` → коммит `source/stringdb/stringdb_keys.json` и пакетов.
3. Признак, что выгрузка нужна: строка `stringdb pack stale` в `C7.log` или WARN `VerifyPatch` о `game_build`.

### Что делает `VerboseLog`
- `absoluteru_dev.lua` читается в самом начале `Init.lua` (через `Loader.LoadExternal`) и включает `Loader.Features.DiagnosticsMode` **только для Init.lua**: `reportVerbose` начинает писать подробные строки (установка хуков, медленные ремонты, метрики).
- `report()` и маркеры модуля пишут через `Log.Info`: в C7.log это строки `LuaLog: ReleaseLog: …`, и `PerformanceMode` их не отсекает. Вывод `LuaCLogger.Warning` в C7.log **не попадает** (первая сессия 2026-09-25: 0 строк, в том числе `[CPDDPerformance] active` самого CPDD), поэтому его не использовать. **При включённых флагах в `C7.log` видны строки `[CPDDRuntimeFix]` от `reportVerbose`**, без флагов — только строка `active hooks_installed=` и ошибки.
- На `bootstrap.lua` файл флагов не влияет, и это ожидаемо: к загрузке `Init.lua` bootstrap уже прочитал `cpdd_user_settings.lua` / `cpdd_patcher_settings.lua` и принял свои решения (PerformanceMode, DPS-метр, чат). Единственное место bootstrap, которое смотрит `DiagnosticsMode` позже, — `PersonalLoad` для `mods.personal_cjk_logger.Init` (`bootstrap.lua:580-587`); он срабатывает, только если модуль перечислен в `cpdd_user_settings.lua`, а в пакете и у пользователя этого файла нет.
- Обратное тоже верно: `DiagnosticsMode = true` из `cpdd_user_settings.lua` включает только подробный лог, **модуль сбора он не включает**.

## Что собирается

| Флаг | Источник | Файл |
|---|---|---|
| `Hooks` | Каждая обёртка метода в `Init.lua` (`runtimeFixes.diagWrap(id, kind, fn, meta)`), объявленные спеки (`DeclareSpec`), проходы `panelTextRepair:Repair` и ветки внутри него, `Loader.Hooks`/`Loader.Applied` (AfterLoad) | `absru-s<n>-hooks.json` |
| `Untranslated` | `widget`: итоговый текст `translateTextWidget` и текст из обхода панели с CJK или латиницей без кириллицы; `data`: `runtimeMetrics.CaptureDataAssignment` (CJK или неизменённый английский); `stringdb`: `Loader.TranslateDatabaseString` вернул nil | `absru-s<n>-untranslated-NNN.jsonl` |
| `Overflow` | `GetDesiredSize` против `GetLocalSize(GetCachedGeometry())` и против геометрии родителя; только нарисованные (не 0×0) и видимые виджеты | `absru-s<n>-overflow-NNN.jsonl` |
| `Fonts` | Шрифт **до** нашей стилизации (первый снимок виджета в `translateTextWidget`) и **после**; в обходе панели — авторский шрифт виджетов, которые мы не трогали; виджеты, у которых кириллицу рисует `Font_Aleo` с typeface `Title` (раздел `title_cyrillic`, TASK-007); один раз после старта — структура `CompositeFont` у `Font_Aleo`, `Font_Mistery`, `Font_Aleo_Update`, `Roboto` (раздел `composite`, по одному шрифту за тик, только чтение); у SubTypeface — только число диапазонов (`FInt32Range` в slua непрозрачен) | `absru-s<n>-fonts.json` |
| `Images` | `Brush.ResourceObject` у виджетов с кистью в обходе панели | `absru-s<n>-images-NNN.jsonl` |
| `PanelWalk` | Обход дерева панели через 0,5 и 2,0 с после `UIComponent.Open`, не больше `PanelWalksPerUid` раз на uid | питает три строки выше |

**Корни обхода.** `WidgetTree.GetAllWidgets` в этой сборке недоступен (`GetAllWidgetsCalls = 0` за всю первую сессию), а у UserWidget нет `GetChildrenCount`, поэтому обход только от `component.userWidget` находил ~6 виджетов на панель. Обход стартует с тех же корней, что и `translateViewTextWidgets` в Init.lua: все значения `component.view` и `view._widgetCache` (рекурсивно по `_childComponents`), `userWidget.WidgetTree.RootWidget` (и у вложенных UserWidget при спуске), `runtimeFixes.VisibleWidgetNames` через `getNamedWidget`. Проба имён через `FindWidget` (`queueGeneratedWidgetProbe`) не повторяется: слишком дорого. Сколько корней дал каждый источник — `session.json → counters.roots_view / roots_cache / roots_tree / roots_named`; доступность — `api["WidgetTree.RootWidget"]`, `api["WidgetTree.GetAllWidgets"]`.

**Идентификаторы хуков:** `view:<Class>.<method>`, `data:…`, `exact:…`, `dlg:…`, `ac-class:<Class>.<method>`, `ac-method:<method>`, `late-class:<Class>.<method>` (поздние подписи, TASK-019 R5), `ui:UIComponent.<method>`, `fix:<Class>.<method>`, `branch:<name>`, `panel:<uid>:<reason>` (reason: `Open`, `Refresh`, `delayed`, `extended-<delay>`, `manual`). Scope-записи TASK-011 (в `dead_hooks.md` не попадают, сводятся в `late.md`): `owner:<uid корня>/<__cname компонента>:<reason>` — компонент внутри прохода `delayed` / `extended-*` в `panelTextRepair:Repair`; `nested:<uid корня>/<__cname>:<Open|Refresh>` — ранний перевод вложенного компонента.

**Статусы** (в `hooks.json` и `dead_hooks.md`): `NOT_LOADED` — модуль игры не загружался; `NOT_INSTALLED` — модуль загружался, но класс/метод не найден; `NEVER_CALLED`; `NO_EFFECT` — вызывался, но `text_changes`, `data_changes` и `text_writes` равны 0; `CALLED` — лёгкий счётчик (`StringConst.Get`, форматтеры цен и чисел, `UIComponent.Close/Destroy`) без замера эффекта; `ACTIVE`. Отложенные ремонты (`scheduleRepairAfter`, `scheduleRepairBurst`) засчитываются хуку, который их запланировал; изменение текста засчитывается всем вложенным scope (хук → панель → ветка).

## Бюджет и безопасность
- Хуки только считают и кладут в очередь слабые ссылки. Замеры, обход дерева, чтение шрифтов и кистей, JSON и запись идут в `D.Tick()` (таймер `Game.NewUIManager:AddTimerWithFunction`), пока не исчерпан `FrameBudgetMs`; остаток переносится на следующий тик. Элемент очереди обрабатывается не раньше чем через один тик (прошёл хотя бы кадр).
- Потолки: очередь 5000, дедуп 20 000 ключей, промахи StringDB 100 000, сессия `SessionMB`. После потолка растут только счётчики `dropped.*` в `session.json`.
- Запись: закрытые части JSONL пишутся один раз; текущая часть, `fonts.json` и `session.json` переписываются раз в `FlushSeconds` (и через 5 с после открытия панели). `hooks.json` переписывается, только если изменился какой-либо счётчик (`counters.hooks_writes` / `hooks_unchanged`), и кодируется по частям в тиках в пределах `FrameBudgetMs`, а записывается одной операцией (первая сессия: `flush_ms_max = 35` из-за синхронного кодирования 106 КБ). Каждая запись ≤ 512 КБ.
- `os.clock` в игре идёт шагами ~1 мс, бюджет проверяется между элементами, поэтому один тяжёлый элемент может превысить `FrameBudgetMs`. `session.json → budget.max_item_ms / max_item_kind` (`measure`, `walk`, `font`, `image`, `encode`, `db`) показывает, какой именно. Выхода игры Lua не видит, поэтому **перед выходом постойте 30–40 с**.
- Все обращения к игре идут через `pcall`; ошибка внутри диагностики увеличивает `errors.<stage>` и не ломает хук. После 2000 внутренних ошибок модуль отключается (`[AbsruDiag] disabled: …`). Ошибки исходных функций обёртка считает (`errors`) и пробрасывает дальше с тем же сообщением.
- Нет `io.open`, нет путей разработчика: запись только через `LuaFunctionLibrary.SaveStringContentToFile` в `Loader.Root .. "logs/"`.
- JSON пишется чистым ASCII: кириллица и CJK — через `\uXXXX` (`AsciiJson = true`). Кодировку, в которой `SaveStringContentToFile` пишет не-ASCII, мы не проверяли, а ASCII читается одинаково при любой. `ConvertFrom-Json` и `CollectDiagLogs.ps1` декодируют экранирование сами.

## Ограничения
- Нативный `SetText` игры из Lua не перехватить: текст, который сменился без `Open` панели и без наших хуков, диагностика не увидит (ни в «непереведённом», ни в «переполнении»).
- Какой глиф выбрал Slate (fallback), из Lua не видно, в C7.log строк про fallback нет. Какие face входят в шрифт, показывает `composite`; их cmap сверяется офлайн (`reference/fonts/`, `reference/tools/FontScan.exe`, TASK-006).
- Удалять файлы Lua не умеет: старые части слота остаются, но `session.json → parts` перечисляет текущие, а у каждой строки есть `sid`; `CollectDiagLogs.ps1` фильтрует по `sid`.
- Повторы одной записи: строка JSONL пишется при первом появлении и затем при `count` = 2, 4, 8, … (и при росте переполнения больше чем на 2 px). Офлайн берётся максимум `count` по ключу.
- В диагностическом режиме обёртки вызывают исходную функцию через `pcall`: ошибка доходит до вызывающего с тем же сообщением, но без исходного стека.
- Счётчики `runtimeMetrics.GetAllWidgetsCalls`/`WidgetIndexesBuilt` не включают обходы диагностики (модуль восстанавливает их после своих вызовов).

## Файлы (`Saved/Mods/logs/`)
Все файлы — ASCII (валидный UTF-8 без BOM), LF. `sid` = `YYYYMMDD-HHMMSS`.

| Файл | Содержимое |
|---|---|
| `absru-state.txt` | номер последнего слота (`slot=`, `sid=`) |
| `absru-s<n>-session.json` | `sid`, `slot`, `version`, `text_fit` (режим подгонки, v2.9.9+), `started`, `last_flush`, `flags`, `dir`, `parts`, `lines`, `api` (какие API сработали: `GetParent`, `GetClass`, `Brush.ResourceObject`, `GetDesiredSize`, `GetCachedGeometry`, `IsVisible`, `GetPathName`, `UFont.CompositeFont`, `C7FunctionLibrary`; `C7FunctionLibrary.FlushFontCache` — Lua-тип поля, функция не вызывается; `culture.GetCurrentCulture` / `GetCurrentLanguage` / `GetCurrentLocale` — из `KismetInternationalizationLibrary`; `ForceLayoutPrepass` — есть ли метод у виджета, проба `Init.lua` в режимах `cap` и `measure`), `gauges` (от `bootstrap.lua`), `budget` (`ticks`, `tick_ms_max`, `max_item_ms`, `max_item_kind`, `io_ms_max`, `flush_ms_max`, `queue_peak`, `flushes`), `dropped`, `errors`, `counters`, `pending`, `metrics` (весь `runtimeMetrics`), `probes` (v3.0.3+: `traintrade_tabledata`, `settings[]`, см. «Пробы TASK-019») |
| `absru-s<n>-hooks.json` | `afterload[]` (`id`, `module`, `applied`), `hooks[]` (`id`, `kind`, `status`, `module`, `declared`, `installed`, `calls`, `text_changes`, `text_writes`, `data_changes`, `style_changes` (v3.0.3+), `errors`, `ms_total`, `ms_max`), `panels[]` (`id`, `runs`, `labels`, `widgets`, `text_changes`, `style_changes` (v3.0.3+), `ms_*`), `writes` (сайты `SetText` в Init.lua), `unscoped` |
| `absru-s<n>-untranslated-NNN.jsonl` | `{"src":"widget","text","norm","panel","widget","path","scope","vis","count"}`, `{"src":"data","module","class","field","original","translated","clip"}`, `{"src":"stringdb","module","row","en","cn"}`. Лимит текста: `widget` — 400 байт (`TEXT_MAX`); `stringdb` — 4096 (`DB_TEXT_MAX`, с v2.9.10); `data` — 4096 с v3.0.10 (TASK-024 R2, раньше 400: длинные `SkillDisc` не годились в ключ). `clip` (`true`/`false`, с v3.0.10) — `original` или `translated` обрезан по 4096; `StringDbGaps -EmitData` пропускает записи с `clip = true`, а в старых логах без поля — тексты от 397 байт |
| `absru-s<n>-overflow-NNN.jsonl` | `panel`, `widget`, `path`, `text`, `len`, `font`, `typeface`, `size`, `size_pre`, `cap` (потолок legacy в режиме `cap`, v2.9.9+), `ls`, `ls_pre`, `ls_negative`, `wrap`, `wrap_pre`, `need`, `need_pre`, `have`, `parent`, `parent_have`, `pexcess`, `parent_grew`, `kind` (`self`/`parent`/`both`), `count`. С v2.9.7: `need_pre` / `wrap_pre` — desired size и `AutoWrapText` исходного текста, снятые `Init.lua` перед первой нашей заменой (нет, если текст не заменялся); `pexcess` — на сколько текст выходит за родителя в локальных px (флаг `parent` — при `pexcess > 2`, раньше > 1 без величины; родитель `ScrollBox` не проверяется); `parent_grew` = `need.X > need_pre.X + 2` (текст стал шире, чем до перевода) |
| `absru-s<n>-fit-NNN.jsonl` | Подгонка (TASK-011, TASK-013): `kind` (`shrunk` / `fail` / `noeffect`; `style` — смена стиля проходом без смены текста, TASK-019), `mode` (`cap` / `measure`, v2.9.9+), `panel`, `widget`, `path`, `text`, `len`, `size_pre` (авторский), `cap` (размер legacy, только `cap`), `size`, `min`, `steps`, `slot` (`fixed` / `auto`), `axis` (`x`, у переноса `y`), `budget`, `need0` (при стартовом размере: авторском или `cap`), `need` (после), `need_pre`, `reason` (`min` / `steps` у `fail`), `scope`, `count` |
| `absru-s<n>-fonts.json` | `standard`, `cinematic`, `cyrillic_font` (`mode`, `requested`, `title_typeface`, `typefaces`, `title`, `title_sdf`, `title_sdf_headname`, `source`, `previous`, `write`, `via`, `verify`, `flush`, `reason`, `applied_at`), `composite` (`<путь>` → `loaded`, `error`, `default[]` и `fallback.fonts[]` (`name`, `face`, `loading`, `hinting`, `subface`), `fallback.scaling`, `subs[]` (`cultures`, `scaling`, `ranges` — число диапазонов (до v2.9.6 — массив), `fonts[]`)), `title_cyrillic[]` (до 500: `panel`, `widget`, `class`, `typeface`, `size`, `styled` (проходил через `translateTextWidget`), `rich` (RichText, шрифт из `DefaultTextStyleOverride` / `GetDefaultTextStyle`), `font_read`, `font_src`, `count`, `text` (≤ 60 символов), `path`), `fonts[]` (`key` = `путь|typeface`, `role` `pre`/`post`, `count`, `texts_cyrillic`, `texts_cjk`, `texts_latin`, `sizes`, `widgets`, `panels`) |
| `absru-s<n>-images-NNN.jsonl` | `panel`, `widget`, `resource`, `class`, `size`, `count` |
| `absru-s<n>-stringdb-NNN.jsonl` | Только при `StringDbDump` (TASK-033): `stringdb_key` (`sid`, `module`, `cn`, `res`) и `stringdb_key_summary` по модулю, см. «Выгрузка ключей StringDB». Лимит потока 64 МБ, строки ≤ 64 КБ |

**Маркеры в C7.log** (`Log.Info`, строки `LuaLog: ReleaseLog:`): `[AbsruDiag] session=<sid> slot=<n> dir=<путь> version=… flags=…` (пишется при загрузке и повторяется в `after_main` отдельным хуком с приоритетом 1501, сразу после `active hooks_installed=`: до инициализации логгера игры строка теряется, а после хука `cpdd.runtime-fix.performance-mode` (2000000) `LuaLog` понижен до Warning, пока игра не поднимет уровень при входе в аккаунт; поэтому первые `flush #…` в C7.log не видны), `[AbsruDiag] flush #<k> parts=… queue=<n> tick_ms_max=<x> io_ms_max=<x> flush_ms=<x>`, `[AbsruDiag] disabled: <причина>`, `[AbsruDiag] error stage=<этап>: …` (первые 3 на этап), `[AbsruDiag] stringdb dump start/done …` (только `StringDbDump`), `[CPDDRuntimeFix] diagnostics unavailable: …` (модуль не запустился).

## Сбор и отчёты

```
powershell -ExecutionPolicy Bypass -File tools\CollectDiagLogs.ps1
```

Скрипт копирует **только из игры** (`C7.log` и `C7-backup-*.log` новее старта сессии, `Saved\Mods\logs\absru-*`, `Saved\Mods\absru-*`, `absoluteru_dev.lua`) в `reference\logs\<yyyy-MM-dd_HHmm>\` и строит `report\`: `REPORT.md` (сессии, бюджет, API, маркеры и ошибки из C7.log), `dead_hooks.md` + `hooks.csv`, `overflow_top.md` + `overflow.csv` (колонки `need_pre`, `pexcess`, `wrap_pre`; разделы «parent: текст шире, чем до перевода» и «parent: вынос как в оригинале»), `fit.md` + `fit.csv` (метрики подгонки по сессиям с режимом и `NoBudget`, число переполнений против v2.9.6 (251) и v2.9.7 (1018) — та же строка в выводе скрипта, «Уменьшено ниже v2.9.6 (cap)», «не помещается даже на минимуме» — список строк на сокращение для TASK-012, `noeffect`, подогнанные, RichText с переполнением), `late.md` (отложенные проходы по панелям, `owner:` против `nested:` по классам компонентов), `untranslated.md` + `untranslated.csv` (сверка с батчами: «перевод есть, не применился» / «не переведено в батче» / «нет в батчах»), `fonts.md` (`composite` с числом диапазонов и культурами SubTypeface, «Title с кириллицей» по группам `styled`/`rich`, `pre`/`post`), `textures.md` + `textures.csv`. В `REPORT.md → C7.log` выводятся строки `active hooks_installed=`, `cyrillic font mode=`, `text fit mode=`, `text fit prepass=` и `menu button without short label`. В папку игры скрипт ничего не пишет.

Параметры: `-GameDir <…\C7>` (по умолчанию `D:\Games\GMZZLauncher\Game\C7`), `-Out <папка>`, `-Session latest|all|<sid>` (по умолчанию последняя), `-Aggregate` (все папки `reference\logs\*`; хук мёртвый, только если мёртв во всех сессиях), `-NoCopy` (только отчёты по уже скопированному), `-LogsRoot`.

## Журнал установщика (TASK-037)

Ошибки установщика возникают до запуска игры, поэтому в `C7.log` их нет. Установщик пишет журнал в файл `%LOCALAPPDATA%\AbsoluteRU\installer.log` (`installer/InstallerLog.cs`): в нём те же строки, что в окне «ЖУРНАЛ», и вывод CLI (`--diagnose`, `--install`, `--uninstall`). Формат строки: `yyyy-MM-dd HH:mm:ss <текст>`, UTF-8 без BOM. Каждый запуск начинается строкой `=== AbsoluteRU <версия> запущен ===`. Если при старте файл больше 1 МБ, он переименовывается в `installer.old.log`.

Что искать:
- `Проверка кеша: <State>, версия <ver>, <Detail>; AssetsVersion.txt: …` — проверка папки нашла проблему с `Saved\kscache` (`UnsupportedBuild`, `NotFound`, `Ambiguous`). Строка пишется один раз на каждый новый текст.
- В `Detail` для `NotFound` и `Ambiguous` указаны размер пака и до 10 кандидатов: `(размер пака 112028892; кандидаты: 41063360 мост, 98765432 чистый)`. Типы кандидатов: `чистый`, `мост`, `заголовок совпал, sha нет`.
- `ОТКАЗ:` / `ОШИБКА:` — причина отказа установки.

Кнопка «Отправить логи» (TASK-035, `installer/LogCollector.cs`) копирует `installer.log` и `installer.old.log` в `AbsoluteRU_logs` вместе с логами игры и упаковывает их в `AbsoluteRU_logs.zip` рядом с папкой: игрок отправляет один файл. В `info.txt` (раздел «Версия игры») есть полный список кандидатов и размер пака. Для каждого кандидата `HeadOnly` (заголовок совпал, sha256 нет) в архиве лежит `cache-block-<ver>-<offset>.bin`: 5258 байт блока по этому смещению, sha256 записан в `info.txt` (TASK-043). Это материал для диффа с `cache_launch.original` из `reference/cpdd/<tag>/release.json`.

## Выгрузка ассетов: AssetExport (TASK-018)

Модуль `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruAssetExport.lua` (только для разработки) выгружает вкладку «Божий путь» из памяти игры, без AES-ключа: текстура рисуется Canvas в render target, а `KismetRenderingLibrary.ExportRenderTarget` сохраняет её в PNG. `Init.lua` загружает модуль только при непустой таблице `AssetExport` в `absoluteru_dev.lua` и запущенной `AbsruDiagnostics`: модуль берёт у неё JSON (`D.EncodeJson`, `D.JsonArray`) и обход панели (`D.NewPanelWalk`, визитор получает `widget, parent`). Вызывается из хука `UIComponent.Open` рядом с `Diag.OnPanelOpen`. Модуль реагирует только на корневой компонент, у которого `userWidget` называется как uid, а не на дочерний `WBP_ComBackTitle`. План, пробы и выводы: [tasks/TASK-018-godway-export.md](tasks/TASK-018-godway-export.md).

```lua
AssetExport = { Panels = { "GodWay_Panel" }, Probe = false },
```

| Поле | Значение |
|---|---|
| `Panels` | uid панелей |
| `Probe` | `true` — проба шага 0 (`probe.json`); `"retainer"` — проба 4, RetainerBox (`probe_retainer.json`); `false` или нет — полная выгрузка |
| `Calib` | `false` — полная выгрузка без эталонных кадров RetainerBox (по умолчанию `true`) |
| `FrameBudgetMs` / `TimelineBudgetMs` / `SnapshotBudgetMs` | 4 / 4 / 12 мс за тик: обход и материалы / дорожка / снимок раскладки. Экспорт PNG в бюджет не входит (одна операция за тик) |
| `MaxFiles` / `MaxMB` | потолок всей выгрузки, по умолчанию 3000 PNG / 600 МБ |

**Правила slua, подтверждённые пробами.** Out-параметры передаются аргументами и обязательно **экземплярами** структур: `FVector2D(0,0)`, `DrawToRenderTargetContext()`. `nil` или сам тип структуры не подходят. Рабочий конвейер: `CreateRenderTarget2D` → `ClearRenderTarget2D` → `BeginDrawCanvasToRenderTarget(ctx, rt, nil, FVector2D(0,0), DrawToRenderTargetContext())` → `Canvas:K2_DrawTexture(…, BLEND_Opaque)` (прямая альфа, RGB прозрачных пикселей сохраняется) → `EndDrawCanvasToRenderTarget` → `ExportRenderTarget` → `ReleaseRenderTarget2D`. `ExportTexture2D` даёт файл 0 байт. `DrawMaterialToRenderTarget` не рисует материалы домена UI (кадр 0,0,0,0), поэтому анимацию снимает RetainerBox.

### Режимы
- **`Probe = true` (шаг 0).** Через 3 с после открытия, по одной стадии за тик: `api`, `context`, `rt_clear`, `find`, `texture_canvas`, `sprite`, `mid_params`, `mid_draw`, `mid_draw_2`, `engine_material`, `texture_direct`. Строка `[AbsruExport] probe …`.
- **`Probe = "retainer"` (проба 4, шаг 3.0).** Через 3 с после открытия выполняются стадии `api`, `context`, `find` (иконка `UI_GodWay_Icon_Class*`, MID `Img_Bg01`, MID `liudong04` у `Img_Lev3Bg02`), затем:
  - `cvar`: `KismetSystemLibrary.GetConsoleVariableIntValue("Slate.EnableRetainedRendering")`;
  - `create`: `RetainerBox` и `Image` создаются через `WidgetTree:ConstructWidget` → `ObjectActorManager:KGNewObject` → `NewObject` и кладутся в корневую `CanvasPanel` (`AddChildToCanvas`, `ZOrder` −1000, позиция 0,0);
  - `setup`: effect-материал — MID от `/Engine/EngineMaterials/Widget3DPassThrough`, `SetTextureParameter("SlateUI")`, `SetRetainRendering(true)` (или поле `bRetainRender`), `SetRenderingPhase(0, 1)`. В JSON попадает список методов и полей RetainerBox;
  - `icon`: RT берётся как `GetEffectMaterial():K2_GetTextureParameterValue("SlateUI")`. Texture2D в этом параметре означает значение по умолчанию: retainer ещё не рисовал, тогда ожидание до 20 тиков. RT выгружается напрямую, а также копиями Canvas Opaque в `RTF_RGBA8_SRGB` и `RTF_RGBA8`. Эталоном служит сама иконка через Canvas. Сравнение сетки 6×6 даёт `copy=srgb|linear` (какая копия совпала с прямым экспортом) и `alpha=straight|premultiplied|unknown`;
  - `mid`: `Img_Bg01` в 1024×1012, два кадра с интервалом 0,5 с, `animated`, `copy_ms`, `export_ms`, прямой экспорт первого кадра;
  - `mid_small`: то же для `liudong04` в размере `ImageSize` (≤ 1024);
  - `cleanup`.
- **`Probe = false` (полная выгрузка, шаги 1–3).** Описана ниже.

### Полная выгрузка: порядок
- **0 с (Open корня).** Обход `open`: виджеты для дорожки, ресурсы кистей, MID с MI `*_Animated`. Открывается окно дорожки на 10 с. Сразу стартуют серия `calib/<MI>_open/` для каждого `_Animated` (кадр каждый тик до 2 с от открытия, не больше 40) и контрольная иконка `calib/_control/`.
- **3 с.** Обход `full`, затем снимок раскладки `layout_001.json`. Начинается экспорт текстур: не раньше чем через 2 с после `SetForceMipLevelsToBeResident(30, 0)`, одна операция за тик, кадры calib раньше текстур. Идут регулярные серии calib, по 2 одновременно: одна серия на пару «MI родитель MID + размер кисти», моменты 0, 1, 2, 3 тика, затем +0,25 / 0,5 / 1 / 2 / 4 с, копии в пул RT (≤ 256 МБ), экспорт после серии.
- **Смена пути.** Раз в 1 с строится подпись из Lua-полей компонента панели (имена с `select`, `index`, `cur`, `way`, `path`, `tab`, `page`, `id`), кистей иконок `Icon_Class` и первых 30 текстов. Ключи, которые меняются сами в первые 15 с, и ключи, появившиеся позже, не учитываются. Подпись изменилась → окно дорожки на 5 с, обход `path`, через 2 с снимок с новым `path_index`. К уже виденной подписи возвращается её прежний индекс.
- **Конец.** 30 с без работы → `done reason=idle` (при новой смене пути выгрузка продолжится, и позже будет ещё одна строка `done`). Закрытие панели → `done reason=panel closed`; незаконченное помечается `skipped: panel closed`: контекст мира — `userWidget` панели, без него рисовать нельзя. Повторное открытие панели продолжает ту же выгрузку.
- Свои RetainerBox и Image в обход и раскладку не попадают. Если первый экспорт не создал подпапку, имена становятся плоскими (`textures+x.png`, `export_state.json → flat`), и `GodWayExport.ps1` восстанавливает папки.

### Файлы (`Saved/Mods/logs/godway/`; запасной вариант — `Saved/Mods/logs/godway-*`)

| Файл | Содержимое |
|---|---|
| `export_state.json` | `status`, `api`, `context` (`viewport`, `viewport_scale`), `walks[]`, `paths[]` (`t`, `path_index`, `key`), `component_fields` (скалярные поля Lua-компонента панели), `local_to_viewport` (какая сигнатура сработала), `calib` (`available`, `alpha`, `copy_format`, `series[]`), `files`, `mb`, `limited`, `queue`, `errors` |
| `textures.json`, `textures/*.png` | `textures[]`: `path`, `name`, `file`, `file_linear`, `w`, `h`, `SRGB`, `CompressionSettings`, `AddressX`, `AddressY`, `Filter`, `LODGroup`, `rt_format`, `streamed` (`true` / `false` / `"unknown"`), `force_mips`, `source` (`brush`, `material`, `material_streaming`, `material_cached`), `status`, `error`; `unknown_resources[]` — прочие классы кистей и параметров без выгрузки. Формат RT выбирается по `SRGB`: `true` → `RTF_RGBA8_SRGB`, `false` → `RTF_RGBA8`; если флаг не прочитался, выгружаются оба варианта (`<имя>.srgb.png`, `<имя>.linear.png`) |
| `sprites.json`, `atlases/*.png` | `atlases[]` (поля текстуры атласа, `AtlasWidth`, `AtlasHeight`, `AtlasFilter`, `BatchAtlasIndex`, `count`); `sprites[]` — **все** записи `KGSpriteAtlas.Sprites`: `sprite`, `atlas`, `x`, `y`, `w`, `h` в пикселях атласа; `sprite_assets` — путь KGSprite → `atlas`, `sprite` |
| `materials.json` | `materials{путь}`: `class`, `chain[]` (MID → MIC → … → Material: `path`, `class`, `scalar[]`, `vector[]`, `texture[]`), `parent`, `mi`, `base`, `effective` (`K2_Get*ParameterValue` по объединению имён всех MI той же базы, включая имена из `CachedExpressionData`), `widgets`; `bases{Material}`: `instances[]`, `mids`, `widgets`; `base_materials{Material}`: `props` (`BlendMode`, `MaterialDomain`, `TwoSided`, …), `fields` (`__pairs`, верхний уровень), `texture_streaming[]`, `cached` / `referenced_textures` / `parameter_names` / `ScalarValues` / `VectorValues` / `TextureValues` (если читаются); `names{Material}`: объединённые имена. Все текстуры-параметры выгружаются в `textures/` |
| `layout.json`, `layout_NNN.json` | Индекс снимков и сами снимки: `t`, `path_index`, `path_key`, `viewport`, `viewport_scale`, `root` (геометрия панели), `widgets[]`: `id`, `name`, `class`, `parent` (узел обхода), `panel` / `index` (`GetParent`, `GetChildIndex`), `slot` (`position`, `size`, `anchors`, `alignment`, `autosize`, `zorder`, `padding`, `halign`, `valign`, `size_rule`), `geom` (`abs`, `abs_size`, `local_size`, `px`, `px_end`, `vp` — пиксели вьюпорта через `LocalToViewport`), `opacity`, `transform`, `pivot`, `visibility`, `clipping`, `color`, `brush` (`draw_as`, `tiling`, `mirroring`, `margin`, `tint`, `image_size`, `uv_region`, `resource` = `{kind: texture|sprite|material|unknown, path, atlas, sprite}`), `text` (`text`, `font`, `color`, `justification`). В снимок попадают только виджеты последнего обхода |
| `timeline.json` | `windows[]`, `rates` (`samples_per_s`, `sweeps_per_s`, `tracks`, `active`), `animations[]` (`WidgetAnimation` в полях UserWidget: `owner`, `name`, `start`, `end`), `events[]` = `{t, rt, o, k, id, p, v}`: `t` — мс от открытия, `rt` — `GameplayStatics.GetRealTimeSeconds`, `o` — номер открытия, `k` = `w` (виджет, `id` из раскладки; `p` = `opacity`, `transform`, `visibility`, `color`, `tint`) или `m` (MID, `id` = путь; `p` = `s:<имя>` / `v:<имя>`). Пишутся первое значение и изменения. Треки, которые уже менялись, опрашиваются каждый тик, остальные — по кругу |
| `calib/<MI>[_open]/NNN.png`, `frames.json` | `kind` (`regular`, `open`, `control`), `mi`, `mid`, `size`, `image_size`, `scale` (фон — 0,5), `rt` (класс, размер, формат RT retainer), `copy_format`, `alpha`, `status`, `frames[]` (`file`, `t`, `rt_s`, `params` — действующие scalar/vector MID, `export`). `_control/`: `000.png` (копия sRGB), `001.png` (копия linear), `icon_direct.png`, в `control` — сравнение с эталоном |

**Потолок.** Считается по несжатому RGBA (w × h × 4, PNG на диске меньше). Кадры calib занимают не больше 75 % потолка: дальше `limit part=calib`, и выгрузка идёт без них. На 100 % — `limit part=all`: экспорт PNG останавливается, JSON дописываются.

### Строки C7.log
- `[AbsruExport] ready dir=<папка> mode=probe|retainer|full panels=…`
- `[AbsruExport] probe api=… file=… canvas=… engine=… sprite=… mid_draw=… animated=… ctx=… json=…`
- `[AbsruExport] retainer cvar=<0|1> create=<путь|fail> rt=<класс WxH fmt=…|nil> icon=<ok|black|fail> copy=<srgb|linear> alpha=<straight|premultiplied|unknown> mid=<ok|black|fail> animated=<yes|no> small=<…>/<yes|no> export_ms=<n> copy_ms=<n> json=…`
- `[AbsruExport] full open=<n> panel=… calib=<true|false> budget_ms=…`
- `[AbsruExport] snapshot index=<n> path=<path_index> widgets=<n> ms=<n> scanned=<n>`: снимок записан, можно листать дальше
- `[AbsruExport] limit part=<calib|all> files=… mb=… max_files=… max_mb=…`
- `[AbsruExport] done files=<n> mb=<m> textures=<n> sprites=<n> materials=<n> calib=<n> timeline=<событий> snapshots=<n> paths=<n> reason=<idle|panel closed|…> limit=<yes|no> json=…`
- `[AbsruExport] error stage=<этап>: …` (первые 3 на этап; после 200 ошибок — `[AbsruExport] disabled: …`); `[CPDDRuntimeFix] asset export unavailable: …` — модуль не запустился.

### Сбор
```
powershell -ExecutionPolicy Bypass -File tools\GodWayExport.ps1 -ProbeOnly   # пробы: raw/<дата>/probe_summary.md
powershell -ExecutionPolicy Bypass -File tools\GodWayExport.ps1              # полная выгрузка
```
Из игры скрипт только читает: `logs/godway/**` (или `godway-*`), строки `[AbsruExport]` из C7.log, `absoluteru_dev.lua`. Всё копируется в `reference/godway_export/raw/<yyyy-MM-dd_HHmm>/`. Затем скрипт собирает `reference/godway_export/`: `textures/`, `atlases/`, `calib/`, `textures/sprites/*.png` (нарезка по `sprites.json` через `LockBits` `Format32bppArgb`, построчное копирование байтов без премультипликации и сглаживания), проверку PNG (сигнатура, размер ≠ 0, совпадение с `textures.json` / `sprites.json` / `frames.json`), `layout.json` (индекс со всеми снимками), копии JSON, `manifest.json` (путь, вид, байты, sha256, размер PNG) и `summary.md` (файлы по типам, базовые материалы, `streamed != true`, непрочитанный `SRGB`, calib, строки done/limit/error, проблемы). Производные папки и файлы пересобираются целиком, `raw/` и `demo/` не трогаются. `-FromRaw <папка raw>` собирает выгрузку заново без игры, `-GameDir` и `-Out` — как у `CollectDiagLogs.ps1`.

## ModelExport (TASK-050)

Модуль `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruModelProbe.lua` (только для разработки) пробует выгрузить из памяти игры модель персонажа игрока: компоненты модульного костюма, скелет, материалы и, если получится, геометрию в OBJ. Путь — штатный Lua-мод, без AES-ключа и без инъекций (в игре ACE). `Init.lua` загружает модуль в блоке `if Loader.DevFlags` только при непустой таблице `ModelExport` в `absoluteru_dev.lua` и запущенной `AbsruDiagnostics` (берёт у неё `D.EncodeJson`, `D.JsonArray`). Общие хелперы (`get`, `callMethod`, `describe`, `metaKeys`, `eachPair`, `materialParams`, `loadObject`…) лежат в `AbsruExportUtil.lua`, их использует и `AbsruAssetExport.lua`. План: [tasks/TASK-050-model-probe.md](tasks/TASK-050-model-probe.md).

```lua
ModelExport = { Probe = true, DelaySec = 10, GeometryMeshes = 1 },
```
- `DelaySec` — пауза после появления `Game.me` (игрок в мире) до первой стадии.
- `GeometryMeshes` — сколько мешей пробовать скопировать (по умолчанию 1). Порядок: голова, волосы, лицо → прочее → тело; при равенстве скелетные части костюма раньше статических, затем по числу вершин LOD0.
- `FrameBudgetMs` (необязательно, 4) — бюджет сборки OBJ за тик.
- Проба выполняется один раз за сессию. `Probe = false` (полная выгрузка) не реализовано: выполняется та же проба.

**Текстуры костюма (TASK-051, [tasks/TASK-051-costume-textures.md](tasks/TASK-051-costume-textures.md)).** Геометрия из cooked-мешей не читается («Source Meshes are not available at Runtime»), поэтому основной режим — выгрузка текстур:
```lua
ModelExport = { Textures = true, GeometryMeshes = 0, DelaySec = 10 },
```
- `Textures = true` добавляет стадию `textures` перед `geometry`; `GeometryMeshes = 0` пропускает `geometry` (`geometry.skipped`).
- `MipWaitMs` (необязательно, 3000) — пауза между `SetForceMipLevelsToBeResident(30, 0)` (сразу для всех текстур) и первым экспортом.
- Конвейер «текстура → RT → PNG» общий с `AbsruAssetExport.lua` (TASK-018) и лежит в `AbsruExportUtil.lua` (`createTarget`, `beginCanvas`, `canvasCopy`, `exportTarget`, `readPixels`, `prepareMips`). Состояние рендера хранится в таблице задания `J`, которую передаёт вызывающий модуль.

### Стадии (одна за тик, всё через `pcall`)
1. `api` — какие классы GeometryScript, `KismetProceduralMeshLibrary`, `DynamicMesh`, `GameplayStatics` и компоненты импортируются, какие методы у них есть; какие структуры (`GeometryScriptMeshReadLOD`, списки…) создаются экземплярами.
2. `actor` — актёр игрока: `GameplayStatics.GetPlayerCharacter/GetPlayerPawn/GetPlayerController`, поля и методы `Game.me` и `Game.me.CppEntity` с `Actor` в имени, `KAPI_Actor_GetComponentByClass(SkeletalMeshComponent):GetOwner()`, id → `GetObjectByID`. Проверка: `K2_GetActorLocation` против `CppEntity:KAPI_GetLocation` (≤ 300 см). Списки ключей `Game.me`/`CppEntity`, прикреплённые актёры.
3. `components` — `K2_GetComponentsByClass(SkeletalMeshComponent | StaticMeshComponent | GroomComponent)` у актёра и прикреплённых (запасной путь: `KAPI_Actor_GetComponentByClass`, `GetChildrenComponents(true)`). По компоненту: видимость, родитель и сокет, относительный трансформ, ассет, `LeaderPoseComponent`, `AnimClass`, материалы по слотам с цепочкой родителей (scalar/vector/texture, у текстур размер и `SRGB`), у ассета LOD, границы, вершины/треугольники/секции и `bAllowCPUAccess` (StaticMesh), морфы, скелет и PhysicsAsset (SkeletalMesh).
4. `skeleton` — ведущий SkeletalMeshComponent: кости (имя, родитель, трансформ в пространстве компонента `GetSocketTransform(name, RTS_Component)`, `GetRefPosePosition`), сокеты; у ведомых — число костей и тот ли скелет.
5. `geometry` — по каждому выбранному мешу все способы: `CopyMeshFromSkeletalMesh` / `CopyMeshFromStaticMesh` (LOD `RenderData`, затем `MaxAvailable`), `CopyMeshFromComponent`, `GetSectionFromStaticMesh` (StaticMesh). Записываются сигнатура, `outcome`, сообщения `GeometryScriptDebug`, вершины и треугольники. Первый способ с вершинами → OBJ (`v`, `vt` UV0, `vn`, `usemtl` по слоту, `f`), данные пакетно (`GetAllVertexPositions` → `ConvertVectorListToArray` и т. п.); веса — только факт и пример для первых 100 вершин. Потолок: 300 000 вершин на меш, 64 МБ на пробу. Перед каждой попыткой копирования `probe_model.json` перезаписывается с `geometry.current`: если игра упала, там видно, на чём.
6. `done` — строка в C7.log.

Стадия `textures` (при `Textures = true`, между `skeleton` и `geometry`): по каждому компоненту и слоту проходит цепочку MID → MIC → … → Material. Действующие значения параметров берутся с верхнего материала (`K2_GetScalar/Vector/TextureParameterValue`), а если методов нет — первое значение вниз по цепочке. Текстуры дедуплицируются по пути объекта, у каждой записан список использований `{component, slot_index, slot_name, material, param}`. Экспорт идёт по одной текстуре за тик: RT размером `Blueprint_GetSizeX/Y`, формат по `SRGB` (`RTF_RGBA8_SRGB` / `RTF_RGBA8`; если `SRGB` не прочитался — оба варианта, `.srgb.png` и `.linear.png`), Canvas `BLEND_Opaque`, `ExportRenderTarget`, затем `ReadRenderTargetPixel` в сетке 4×4. Если все точки одинаковы у текстуры больше 64 px, ставится `flat = true`. У normal map (`CompressionSettings = 1` или имя `*_N`/`*_NRM`/`Normal`) записывается средний цвет точек `normal_avg`. Служебные текстуры 1–8 px тоже выгружаются. Потолок — 300 файлов и 400 МБ несжатого RGBA, после него `[AbsruModel] limit …` и остановка. Перед каждым экспортом `probe_model.json` перезаписывается с `textures.current`.

### Файлы (`Saved/Mods/logs/model/`; запасной вариант — `Saved/Mods/logs/model-*`)
- `probe_model.json` — ход пробы: стадии, API, актёр и все попытки, геометрия (перезаписывается до и после каждой стадии).
- `components.json`, `skeleton.json` — описание компонентов и скелета.
- `meshes/<компонент>.obj` (если подпапка не создалась — `meshes+<компонент>.obj`). Координаты — единицы Unreal (см), Z вверх, левая система; `vt` = (u, 1 − v).
- `model-state.txt` — проверка записи при старте.
- `textures/<текстура>.png` (если подпапка не создалась — `textures+<текстура>.png`), `textures.json` (по текстуре: `path`, `name`, `file`/`file_linear`, `w`, `h`, `SRGB`, `CompressionSettings`, `LODGroup`, `AddressX/Y`, `Filter`, `rt_format`, `force_mips`, `streamed` — `IsFullyStreamedIn()` или `"unknown"`, `flat`, `pixels`, `normal_avg`, `status`, `uses[]`; итог в `summary`), `materials_index.json` (компонент → слоты: цепочка материалов, действующие scalar/vector-параметры, `values_via`, ссылки на текстуры по параметрам) — режим `Textures`.

### Строки C7.log
- `[AbsruModel] textures done=<n> failed=<n> flat=<n> streamed_unknown=<n> mb=<m> json=<путь>` — итог стадии `textures`; `[AbsruModel] limit files=… mb=…` — достигнут потолок.
- `[AbsruModel] ready armed_by=start|panel dir=<папка> delay=<с> meshes=<n> textures=<true|false>` — таймер ожидания игрока взведён. Во время загрузки Init.lua таймера (`Game.NewUIManager`) ещё нет, поэтому обычно взвод происходит при первой открытой панели (`armed_by=panel`). До этого в `probe_model.json` стоит `status = "waiting for timer"`.
- `[AbsruModel] probe actor=<класс|nil> via=<способ> comps=<n> skel=<костей> leader=<имя|nil> gs=<ok|missing> copy=<способ:вершины|fail> obj=<файл|none> json=<путь>` — итог.
- `[AbsruModel] error stage=<стадия>: …` (первые 3 на стадию; после 200 ошибок — `[AbsruModel] disabled: …`); `[CPDDRuntimeFix] model probe unavailable: …` — модуль не запустился.

### Сбор
```
powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1
powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -ProbeOnly
powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -FromRaw reference\model_export\raw\<дата>
powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -Wardrobe
```
Из игры скрипт только читает: `logs/model/**` (или `model-*`), строки `[AbsruModel]` из C7.log и `absoluteru_dev.lua`. Всё копируется в `reference/model_export/raw/<yyyy-MM-dd_HHmm>/`, там же `probe_summary.md`: актёр и способ, таблица компонентов, материалы, кости, итог каждого способа копирования, OBJ с числом `v`/`vt`/`vn`/`f`, итог стадии `textures`. `-ProbeOnly` на этом останавливается.

Без `-ProbeOnly` (если есть `textures.json`) скрипт собирает `reference/model_export/<ведущий меш>/`: `textures/<компонент>/<текстура>.png`, общие для нескольких компонентов — в `textures/_shared/`; JSON-файлы пробы; `README.md` с таблицей «компонент → меш → слот → цепочка → albedo / normal / маски / прочее», списком `flat`, `streamed` ≠ true и невыгруженных, проверкой normal map и наблюдаемыми каналами масок (среднее ± отклонение, мин..макс по R/G/B/A, без догадок о смысле). PNG проверяются по сигнатуре и размеру из заголовка (сравнение с `textures.json`). Если средний B у normal map меньше 32 («сырой» BC5), рядом кладётся копия `<имя>.rebuilt.png` с Z = sqrt(1 − x² − y²); оригинал не меняется. Повторная сборка заменяет `textures/` этой папки. `-FromRaw <папка>` пересобирает всё из готовой raw-копии без игры. `-GameDir` и `-Out` — как у `GodWayExport.ps1`.

### Гардероб (TASK-052, [tasks/TASK-052-wardrobe-costumes.md](tasks/TASK-052-wardrobe-costumes.md))
```lua
ModelExport = { Wardrobe = true, Textures = true, GeometryMeshes = 0 },
```
- `Wardrobe = true` — разовая проба при входе в мир **не выполняется**. Модуль ждёт панель из `WardrobePanels` (по умолчанию `{ "Fashion_Main_Panel" }`, uid из хука `UIComponent.Open`). Гардероб открывает **только корень** панели — компонент, у которого `userWidget` назван uid; дочерние компоненты с тем же uid только считаются (`child_opens` при открытом, `child_opens_closed` при закрытом). Если 5 дочерних открытий пришли, а корня не было ни разу — `[AbsruModel] wardrobe no root uid=… widget=…` (TASK-053).
- Закрытие (TASK-053): событие `Close`/`Destroy`/`OnDestroy`/`Dispose` того же корневого объекта (`M.OnPanelClose` из обёртки `UIComponent` в `Init.lua`), `close_reason = "event:<метод>"`. Запасной путь — опрос `IsVisible()` и `GetVisibility()` (Collapsed/Hidden) корневого `userWidget`, «закрыто» 3 скана подряд → `poll:<проверки>`. `IsInViewport` у панели KGUI всегда `false`, он только пишется в `open_check`.
- `PreviewClasses` (по умолчанию `{ "BP_LocalCharacter_C" }`) — классы актёра превью гардероба (TASK-053).
- `ScanSec` (1) — период скана, пока панель открыта; `StableSec` (2) — сколько подпись должна держаться, чтобы костюм захватили; `MaxFiles` (10000) / `MaxMB` (16000) — потолок PNG на сессию, после него `[AbsruModel] limit …`, у текстур `status = "skipped: limit"` и только JSON. `MaxMB` считает несжатый RGBA (`w·h·4`), а PNG на диске примерно вдвое меньше: при прежних 4000 сессия из 51 костюма остановилась на 1,83 ГБ PNG (TASK-054). `MipWaitMs` и `FrameBudgetMs` — как выше.
- Скан: персонаж игрока (`GetPlayerCharacter`) и `GameplayStatics.GetAllActorsOfClass` для `Character`, `SkeletalMeshActor`, `Pawn`; `Actor` — только при первом скане и только если кроме игрока никого нет. Кандидат — актёр с видимым SkeletalMeshComponent, чей ассет лежит в `/Game/Arts/Character/`. Актёр без такого меша проверяется снова через 10 сканов; новые актёры сверх `FrameBudgetMs` ждут следующего скана (`budget_skips` в `index.json`).
- Подпись костюма — отсортированный список «путь меша | пути верхних MI» по видимым Skeletal/StaticMesh-компонентам (у MID берётся родитель).
- Активный актёр — **слот превью** (TASK-053): актёр класса из `PreviewClasses`; если таких несколько — недавно рендерившийся (`WasRecentlyRendered(0.2)`) и ближайший к камере (`GetPlayerCameraManager → GetCameraLocation`). Актёр превью при смене костюма пересоздаётся с новым путём: слот хранит подпись и таймер, новый путь с той же подписью таймер не сбрасывает. Персонаж игрока берётся, только пока с открытия корня не видели ни одного актёра превью. NPC и другие игроки не выбираются никогда, только пишутся в `scan.json`/`scans.jsonl` (подписываются раз в 10 сканов). Актёры превью и игрок подписываются каждый скан и не упираются в `FrameBudgetMs` и лимит кандидатов.
- Захват: подпись слота держится `StableSec` и ещё не встречалась в сессии → сразу собираются компоненты, скелет (один раз), материалы и очередь текстур (ссылки на объекты сохраняются), затем PNG выгружаются по одной за тик, захваты по очереди. Текстура, уже выгруженная в этой сессии, не выгружается снова (`shared: true`, в `textures.json` — ссылка на тот же файл). Объект, ставший недействительным до экспорта, получает `status = "stale"`. `Texture2DArray`, `TextureCube`, `VolumeTexture`, `TextureRenderTarget*` Canvas не рисует: они не экспортируются, `status = "skipped"`, `reason = <класс>` (TASK-053; так же и в обычном режиме TASK-051, счётчик `unsupported` в `summary`).
- Имя костюма — ассет ведущего меша (SkeletalMesh без `LeaderPoseComponent` с наибольшим числом слотов), при совпадении с другой подписью — `_2`, `_3`.
- Закрытие панели: `userWidget:IsInViewport()` / `IsVisible()` (`false` от любого — закрыта; что сработало — `open_check` в `index.json`). Если ни один не отвечает, скан прекращается через час.

Файлы (`logs/model/wardrobe/`): `scans.jsonl` (TASK-053: строка на каждую смену активного слота и подписи — время, класс, путь, `path_changed`, подпись в сокращении, 5 ближайших к камере кандидатов; до 500 строк), `scan.json` (первый скан первого открытия: все кандидаты с классом, путём, уровнем, расстоянием до камеры, `rendered`, подписью, запросами `GetAllActorsOfClass` — главный файл, если активный актёр выбран не тот), `<костюм>/components.json` (+ `signature`, `leader`, `bones`, `skeleton`), `<костюм>/materials_index.json`, `<костюм>/textures.json`, `textures/<текстура>.png` (общая на сессию), `skeleton.json` (один раз), `index.json` (после каждого захвата: костюмы с `signature`, `actor`, `status`, `comps`, `textures`/`textures_new`/`textures_shared`/`stale`, `ms`; активный актёр, `open_check`, итоги). Если подпапка не создалась — плоские имена `wardrobe+<костюм>+components.json`.

Строки C7.log:
- `[AbsruModel] ready … wardrobe=true panels=Fashion_Main_Panel` — режим включён;
- `[AbsruModel] wardrobe open candidates=<n> active=<класс> via=<причина>` — открыт корень панели;
- `[AbsruModel] wardrobe active=<класс> path_changed=<yes|no> via=<причина> dist=<см> rendered=<bool>` — слот занят новым актёром (`no`) или актёр превью пересоздан (`yes`); `via`: `preview class`, `preview class, rendered, nearest to camera`, `player (no preview actor)`;
- `[AbsruModel] wardrobe no preview actor classes=<классы ближе 2000 см>` — за 10 с после открытия не нашлось ни одного актёра `PreviewClasses` (подсказка для флага);
- `[AbsruModel] costume #<n> name=<имя> comps=<n> textures new=<n> shared=<n> skipped=<n> ms=<n>` — после каждого захвата;
- `[AbsruModel] wardrobe close costumes=<n> textures=<n> mb=<m> reason=<event:…|poll:…|timeout>` — гардероб закрыт и очередь выгрузки пуста;
- ошибки — `[AbsruModel] error stage=wardrobe_…`.

Сбор: `powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -Wardrobe` (или `-Wardrobe -FromRaw <raw>`). Копия, как обычно, в `raw/<дата>/` (вместе с `wardrobe\`), затем `reference/model_export/wardrobe/<костюм>/` — те же `README.md`, `textures/<компонент>/` и `.rebuilt.png`, что в TASK-051, плюс подпись и статус захвата; `wardrobe/index.md` — все собранные костюмы, текстуры, общие для нескольких костюмов, и раздел «Диагностика последней сессии» (открытия корня и дочерних, причина закрытия, классы превью, смены пути актёра превью; копия `last_scans.jsonl`); `wardrobe/costumes.json` — реестр «подпись → папка» (+ `incomplete` — текстур без PNG, `player`). Костюм с подписью из реестра, пришедший из другой raw-копии, пропускается, **кроме неполного** (TASK-054): если в новой копии у него меньше текстур без PNG, он пересобирается в ту же папку. Записи без `incomplete` (до TASK-054) считаются по собранной папке. PNG ищется в текущей raw-копии, затем в других raw-копиях реестра (общая текстура выгружается один раз за сессию), затем в уже собранных `wardrobe/*/textures/`. Из той же raw-копии костюм пересобирается в ту же папку; новый дописывается. В `index.md` — колонка «Неполных», список неполных костюмов, итог «пересобрано как неполные», пометка «возможно промежуточный» у костюмов меньше чем из 6 частей. Костюмы актёров не из `preview_classes` сессии и не игрока (NPC) не собираются, а уже собранные переносятся в `wardrobe/_npc_<имя raw-копии>/` и удаляются из реестра (папки не удаляются). Папки костюмов в игре от прошлых сессий тоже собираются, но новая сессия может перезаписать папку с тем же именем, поэтому `-Wardrobe` лучше запускать после каждой сессии.

## KeyProbe (TASK-055)

Dev-only проба возможностей — **шаг к добыче главного AES-ключа контейнеров**, но сама по себе ключ не ищет, память не дампит и ничего не расшифровывает. Сырого ключа нет в `exe`/`DLL` (проверено побайтово), он собирается в рантайме и живёт только в памяти процесса; решение пользователя — доставать его изнутри игры её же рантаймом (LuaJIT `ffi` читает **свою** память, это не внешний отладчик, безопасно при античите ACE). Проба отвечает, доступны ли для этого `ffi`, системный AES и перечисление своих регионов.

- Флаг: `KeyProbe = true` в `absoluteru_dev.lua` (отдельно от `ModelExport`). Модуль `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruKeyProbe.lua`, грузится в `Init.lua` в блоке `if Loader.DevFlags`, армируется на первом `UIComponent.Open` (как ModelProbe) и один раз за сессию через ~3 с пишет в C7.log строки `[AbsruKey]`. Всё в `pcall`, бюджет на обход памяти 250 мс; без флага модуль молчит и `ffi` не трогает.
- Строки C7.log:
  - `[AbsruKey] ffi=yes` / `ffi=no err=…` — есть ли LuaJIT `ffi`; при `no` проба останавливается;
  - `[AbsruKey] selfread=ok base=0x<hex> mz=4D 5A` — чтение своей памяти: база главного модуля (`GetModuleHandleA(nil)`) и первые два байта (ожидается `MZ`);
  - `[AbsruKey] bcrypt=ok out=<16 байт hex>` — системный AES: `bcrypt.dll`, AES-256-ECB нулевого блока под нулевым ключом (эталон `DC 95 C0 78 A2 40 89 89 AD 48 A2 14 92 84 20 87`), подтверждает нативный AES-оракул без Lua-крипто;
  - `[AbsruKey] regions commit=<n> commit_mb=<m> privrw_mb=<m> image_mb=<m> exe_base=0x<hex> exe_size=0x<hex>` — масштаб своего адресного пространства (коммитнутые читаемые регионы, из них приватные RW и образы; при превышении бюджета — ` capped iters=…`);
  - `[AbsruKey] probe done ffi=<y/n> selfread=<y/n> bcrypt=<y/n> regions=<y/n>` — итог;
  - ошибки шагов — `[AbsruKey] error <шаг>: …`.
- Единственные выводимые байты — 2 байта `MZ` и 16 байт тестового AES-выхода из нулей; это не секреты. Сам ключ-ридер — следующая задача (TASK-056), только если проба зелёная.

## KeyRead (TASK-056)

Dev-only **ридер главного AES-ключа контейнеров** — продолжение зелёной пробы `KeyProbe`. Изнутри штатного рантайма игры (LuaJIT `ffi`, чтение **своей** памяти, не внешний отладчик — безопасно при античите ACE) сканирует собственное адресное пространство процесса и на каждом выровненном смещении берёт 32 байта как кандидат-ключ, проверяя оракулом: `AES-256-ECB(кандидат, 16 нулей)` через `bcrypt.dll` сравнивается с отпечатком ключа `C8 64 4C 29 33 0A 06 6C DE 3F EC E9 D9 47 0E 84` (`docs/TEXTURE_GUIDE.md`). Совпадение — это ключ (ложное срабатывание ~2⁻¹²⁸). Скан идёт по кадрам с жёстким бюджетом (игра не фризится) и возобновляется с курсора.

**Безопасное чтение (фикс после краша первого прогона 2026-11-28).** Список регионов снимается один раз, а скан идёт минутами — к моменту чтения регион мог быть освобождён или сменить защиту (первый прогон упал на странице образа системной DLL `0x7ffb…`). Прямой дереференс кандидата даёт аппаратное access violation, а **LuaJIT `pcall` НЕ ловит SEH-исключения** — поэтому один плохой read ронял весь процесс. Решение: ридер **никогда не дереференсит живую память** — копирует каждый регион постранично в стабильный буфер через `ReadProcessMemory(GetCurrentProcess(), …)`, который на недоступной странице **возвращает FALSE, а не фолтит**; оракул читает только копию, нечитаемые страницы пропускаются (с перешагиванием через «дыру»). `GetCurrentProcess` — псевдо-хендл `-1`, это по-прежнему целиком внутри процесса (своя память, как в TASK-055), внешнего доступа нет, ACE не трогаем.

- Флаги в `absoluteru_dev.lua` (отдельно от `KeyProbe`):
  - `KeyRead = true` — включает ридер. Модуль `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruKeyRead.lua`, грузится в `Init.lua` в блоке `if Loader.DevFlags`. Без флага модуль молчит и `ffi`/память не трогает.
  - `KeyReadStride` (необяз., по умолчанию `16`) — шаг сканирования в байтах. Ключи в аллокаторах почти всегда выровнены на 16, это делит число кандидатов на 16. Если на `16` не нашлось — откат на `8`/`4`/`1` (дольше).
  - `KeyReadBudgetMs` (необяз., по умолчанию `10`) — бюджет времени на один кадр (мс).
- Вывод — в `…\C7\Saved\Mods\logs\key\` через `SaveStringContentToFile` (работает на загрузке, когда C7.log ещё не поднят — урок TASK-055/TASK-007, поэтому модуль **не зависит** от `Log`/Open-хука):
  - `key_found.txt` — **при совпадении**: `key=<32 байта hex>`, адрес, тип региона (`image`/`private`/`mapped`), `protect`. После записи скан останавливается. **Это и есть главный ключ.**
  - `key_scan_progress.txt` — возобновляемый курсор: регион, смещение, число проверенных кандидатов, пройдённые МБ, `status` (`scanning`/`found`/`done`). Перезаписывается по ходу скана (не чаще раза в ~1.5 с). При новом запуске с тем же `stride` ридер пробует продолжить (в пределах одной сессии курсор держится в памяти между кадрами; между перезапусками игры ASLR обычно сдвигает базы и скан начинается заново — это нормально). `status=found` в этом файле означает «уже найдено», повторный скан не запускается.
  - `key_scan_done.txt` — адресное пространство пройдено **без** совпадения (параметры скана). Если так — ключ, возможно, хранится не 32 смежными байтами (развёрнутое расписание или по частям); следующий шаг — отдельная задача (см. TASK-056).
  - `key_scan_error.txt` — любая ошибка в `pcall` (игра продолжает работать).
  - служебные: `key_read_load.txt` (исход загрузки), `key_read_start.txt` (арминг).
- Порядок регионов — от вероятного к объёмному: сперва `MEM_PRIVATE` RW (куча, основной объём ~1.7 ГБ, где расшифрованный ключ почти наверняка и лежит), затем `MEM_IMAGE` writable (статические глобалы), в конце `MEM_MAPPED` readable. Чтение постранично (4 КБ) в буфер 64 КБ через RPM; `BCryptOpenAlgorithmProvider` открывается **один раз** на весь скан; на кандидате — только `GenerateSymmetricKey → Encrypt → DestroyKey`. При `stride=16` полный проход — ориентировочно несколько минут, возможно за пару заходов.
- Проверено смоком на LuaJIT (`temp/luacheck`): на подложенном буфере с известным тестовым ключом оракул находит его и пишет `key_found.txt` с точными 32 байтами; на буфере без ключа — пишет `key_scan_done.txt`; **на регионе с недоступной страницей посередине (RPM возвращает FALSE) скан не падает и находит ключ за «дырой»**. Один `OpenAlgorithmProvider` на скан подтверждён.

## UsmapDump (TASK-057)

Dev-only генератор файла маппингов `.usmap` (UE5) **изнутри игры**. Нужен офлайн-пайплайну `D:\gameDev\c7extract`: игра использует unversioned properties, и CUE4Parse не разбирает свойства без usmap. Публичного usmap нет, стандартные генераторы (Dumper-7/UE4SS) инъектируют в процесс = риск бана ACE — запрещено. Модуль обходит UObject-рефлексию движка из штатного Lua-рантайма (slua-unreal + ffi), читая память **своего же** процесса через `ReadProcessMemory(GetCurrentProcess(), …)` постранично (как KeyRead, TASK-056: `pcall` не ловит SEH, поэтому прямого дереференса живой памяти нет — неверное смещение даёт мусор/пусто, а не краш; внешнего доступа нет, ACE не трогаем).

- Флаги в `absoluteru_dev.lua` (отдельно от `KeyRead`):
  - `UsmapDump = true` — включает дампер. Модуль `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruUsmapDump.lua`, грузится в `Init.lua` в блоке `if Loader.DevFlags`. Без флага молчит, `ffi`/память не трогает.
  - `UsmapBudgetMs` (необяз., по умолчанию `10`) — бюджет времени на один кадр (мс).
  - `UsmapOffsets` (необяз., таблица) — переопределение смещений рефлексии UE5.7 (`Obj_Name`, `Struct_Super`, `Struct_ChildProps`, `FField_Next`, `Name_Blocks` и т.д.) без пересборки. По первому прогону смотреть `usmap_probe.txt` и при необходимости подложить верные смещения сюда.
- Арминг — **позже ключа**: рефлексия требует поднятого UObject-мира, поэтому модуль ждёт `Game.me`/живой UI-менеджер (поллинг по таймеру `NewUIManager:AddTimerWithFunction`), затем идёт фазами `setup → gnames → objarray → walk` с бюджетом кадра.
- Вывод — в `…\C7\Saved\Mods\logs\usmap\` через `SaveStringContentToFile` (работает на загрузке, модуль **не зависит** от `Log`):
  - `C7.usmap` — сам файл маппингов (сырые байты; игровое API может испортить нулевые байты).
  - `C7.usmap.hex` — те же байты в hex (пишется **всегда**); офлайн-скрипт в c7extract пересобирает `.usmap` из hex, если бинарник побился.
  - `usmap_probe.txt` — что разрешила рефлексия: slua-якоря с адресами, найденные `GNames`/`GUObjectArray`, активные смещения, счётчики. По этому файлу настраивается первый прогон (как цикл TASK-055→056).
  - `usmap_progress.txt` — возобновляемый курсор: фаза, сколько объектов пройдено из скольких, собрано структур/энумов. Перезаписывается по ходу (не чаще раза в ~1.5 с).
  - `usmap_done.txt` — usmap записан (размер, число имён/энумов/структур).
  - `usmap_error.txt` — любая ошибка в `pcall` (игра продолжает работать).
  - служебные: `usmap_load.txt` / `usmap_load_init.txt` (исход загрузки), `usmap_start.txt` (арминг).
- Формат: `.usmap` версии 4 (ExplicitEnumValues), сжатие None — читается `FileUsmapTypeMappingsProvider` в CUE4Parse (симметрично `UsmapParser`). Пул имён с dedupe, затем энумы (имя + пары `name,value`), затем структуры (имя, суперкласс, собственные свойства с типами; для Array/Set/Map/Enum/Byte/Struct/Optional — вложенные типы).
- Проверено смоком на LuaJIT: сериализатор (`M._SmokeSerialize(enums, structs)`) не зависит от ffi/движка и даёт корректный бинарник, разбираемый симметрично читателю CUE4Parse (round-trip имён/энумов/структур/вложенных типов).
- **Проверка результата — офлайн, в `D:\gameDev\c7extract`** (не в игре): `$env:USMAP="…\C7.usmap"; dotnet run -c Release -- probe "<путь к SK_…>"`. Успех = пакет грузится, экспорты (USkeletalMesh и т.п.) перечислены. Если `C7.usmap` побит игровым API — пересобрать из `C7.usmap.hex`.
- **Первый прогон в игре — калибровочный:** смещения UE5.7 и опознание `GNames`/`GUObjectArray` подтверждаются только на живом процессе. Если `usmap_error.txt`/`usmap_probe.txt` показывают, что якоря или глобалы не сошлись, — скорректировать `UsmapOffsets` по `usmap_probe.txt` и повторить (как TASK-055→056).

## KsbcTextDump (TASK-061)

Dev-only **выгрузка текста таблиц KSBC** изнутри игры. Сюжетные реплики кат-сцен и часть диалогов лежат не в StringDB, а в `Data/Excel/ksbc/TableData.ksbc` (второй слой — собственный формат NetEase, его разбирает только нативный `ksbc_load`, офлайн не читается, см. TASK-061). Модуль берёт уже разобранные данные из `Game.KsbcMgr.entry` и записывает все строковые значения с CJK. Сверка с батчами — `tools\KsbcTextAudit.ps1`.

- Флаги в `absoluteru_dev.lua`:
  - `KsbcTextDump = true` — включает выгрузку. Модули `AbsruKsbcDump.lua` и `AbsruKsbcTables.lua` (список 1346 таблиц) в `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/`, подключение в `Init.lua` в блоке `if Loader.DevFlags`. Без флага модуль не грузится.
  - `KsbcBudgetMs` (по умолчанию `2`) — бюджет на кадр, мс. `KsbcDelaySec` (`20`) — пауза после входа в мир. `KsbcMaxDepth` (`6`) — глубина обхода полей строки таблицы; `KsbcDialogueDepth` (`16`) — для ассетов диалогов. `KsbcPartKB` (`1024`) — размер части JSONL.
  - `KsbcTextDumpRestart = true` — начать заново, даже если `ksbc_progress.txt` говорит `status=done` (старые части лучше удалить вручную).
  - Только для мок-прогона: `KsbcNodesPerTick` (жёсткий лимит шагов обхода за тик), `KsbcFlushMs` (период сброса).
- Как работает: после первого `UIComponent.Open` модуль ставит таймер `NewUIManager:AddTimerWithFunction`, ждёт `Game.me` и `Game.KsbcMgr.entry`, через `KsbcDelaySec` пишет `ksbc_probe.txt` и начинает обход. Список таблиц: перечисление `entry` (`ksbcpairs`/`pairs`), если удалось (≥ 50 строковых ключей), иначе `AbsruKsbcTables.lua`. `KSBC_Dialogue` (все ассеты DialogueV2, как их читает `DialogueLoader.LoadKSBCAsset`) обходится последним. Строки и поля перебираются игровым `ksbcpairs` (userdata KSBC) и `next` (таблицы Lua); обход — один стек, прерывается в любом узле, не больше `KsbcBudgetMs` за тик. Дополнительно каждый ассет диалога, который игра загружает во время игры, пишется в `ksbc_dialogue_loaded-NNN.jsonl` (обёртка `DialogueLoader.LoadKSBCAsset`, результаты не меняет).
- Вывод — в `…\C7\Saved\Mods\logs\ksbc\` через `SaveStringContentToFile`:
  - `ksbc_text-NNN.jsonl` — `{"t":таблица,"r":ключ строки,"f":путь поля,"s":текст}`, тексты уникальны в пределах таблицы (после возобновления несколько строк таблицы могут повториться);
  - `ksbc_progress.txt` — курсор (таблица, сколько строк пройдено, номер части). При перезапуске игры обход продолжается с этой таблицы в новую часть; `status=done` — повторно не запускается;
  - `ksbc_tables.tsv` — по таблице на строку: тип, строк, уникальных CJK, статус (`ok`/`missing`/`not_iterable`), ошибки итератора;
  - `ksbc_done.txt` — сводка по окончании (таблиц ok/missing, строк, записей, частей, сессий). `cjk_unique_sum` для возобновлённой таблицы считает только последнюю сессию, точное число — `records_written`;
  - `ksbc_probe.txt` — что отдаёт игра: тип `entry`, результат перечисления, наличие `ksbcpairs`/`ksbc2TableDeeply`, образцы ключей `KSBC_Dialogue`, первая строка `CutSceneDialogData` и `DialogueTalkData`;
  - `ksbc_dialogue_loaded-NNN.jsonl`, `ksbc_dialogue_state.txt` — загруженные во время игры диалоги (`t="dialogue_loaded"`, `r` = имя ассета);
  - `ksbc_error.txt` — ошибки в `pcall` (игра продолжает работать); служебные `ksbc_load.txt`, `ksbc_load_init.txt`, `ksbc_start.txt`.
- Сверка: `powershell -File tools\KsbcTextAudit.ps1 -Build <билд>` копирует `logs\ksbc\` в `reference\ksbc_dump\<билд>\raw\` и пишет `REPORT.md` (по таблицам и шаблонам полей, маркеры TASK-061), `summary.json`, `groups\{green,yellow,orange,red}.json`. `-NoCopy` — без копирования; `-Emit batch_NNN_*.json [-EmitGroups red,orange] [-Tables A,B] [-Limit N]` — дописать строки в батч на перевод.
- **v2 (после первого прогона в игре, 05.12.2026):**
  - строки обычной таблицы лежат в `entry[имя].data`, обходятся они (раньше весь `data` считался одной строкой и упирался в лимит узлов); тип в `ksbc_tables.tsv` — `userdata/data`, прочие корневые ключи — в `root_keys=`;
  - каждое скалярное поле userdata KSBC читается ещё и как `obj[key]` (через аксессор KSBC); если там другой текст с CJK, он пишется с путём поля `…@idx`; число таких строк — `idx_hits` в `ksbc_tables.tsv` и `ksbc_done.txt`;
  - ошибка `call next with invalid userdata` (ротация кеша KsbcMgr, в v1 так потерялась часть `KSBC_SpaceData`): контейнер заново достаётся от корня таблицы по пути ключей, обход продолжается после последнего ключа (до 3 раз на уровень), счётчик `recovered`;
  - `ksbc_rows.txt` — типизированный дамп нескольких строк сюжетных таблиц (`CutSceneDialogData`, `DialogueTalkData`, `NoCameraDialogueGossipData`, `GossipData`, `BubbleData`, …): каждое поле с типом и значением, значение аксессора `[idx …]`, те же строки через `TableDataManager:GetRow` и `Game.TableData.GetCutSceneDialogDataRow`, ассеты `KSBC_Dialogue` из `KsbcProbeIds` (по умолчанию `10038034`, фоновая сценка в баре). Пишется один раз за сессию перед обходом (синхронно, разово);
  - хук загрузчика диалогов оборачивает `Load`, `LoadKSBCAsset`, `LoadLuaAsset`; каждый вызов (имя, метод, тип ассета, число CJK) — в `ksbc_dialogue_state.txt`, даже без текста;
  - в `ksbc_progress.txt` есть `dumper=v2`; прогресс другой версии считается чужим, обход начинается заново. `KsbcTextAudit.ps1` читает только части до `part=` из прогресса, старые части с большими номерами пропускает.
- Мок-прогон: `temp\ksbc_mock\run.lua` на `temp\luacheck\LuaRun.exe` (сценарии `resume`, `entry`, `dialogue`, `upgrade`).
- Список таблиц `AbsruKsbcTables.lua` сгенерирован из `D:\gameDev\c7extract\out\all_files.txt` (файлы `Data/Excel/Annotation/Anno_*.luac`); после обновления игры пересоздать тем же способом (имена после `Anno_`, по алфавиту, `return { ... }`).
- Выключить: убрать `KsbcTextDump` из `absoluteru_dev.lua`. Папку `logs\ksbc\` можно удалить после `KsbcTextAudit.ps1`.

## DisplayTrap (TASK-061)

Dev-only **ловушка на этапе показа** (этап 1b TASK-061). Выгрузка KSBC реплик Чака не нашла, поэтому модуль ловит китайскую строку в тот момент, когда её передают методу показа, и пишет, кто передал: хук, путь внутри аргументов, ID диалога или кат-сцены, `inShards` и стек Lua.

- Флаги в `absoluteru_dev.lua`:
  - `DisplayTrap = true` включает ловушку. Модуль `AbsruDisplayTrap.lua` лежит рядом с `Init.lua` и подключается в блоке `if Loader.DevFlags`. Без флага модуль не грузится и ни одного хука не ставит (проверено моком, сценарий `noflag`).
  - `DisplayTrapBudgetMs` (по умолчанию `1`): сколько миллисекунд один вызов хука тратит на обход аргументов. При превышении обход бросается, растёт счётчик `aborted`. `DisplayTrapDepth` (`4`) и `DisplayTrapNodes` (`200`) ограничивают глубину и число узлов обхода.
  - `DisplayTrapMaxRecords` (`2000`): записей за сессию. `DisplayTrapFlushSec` (`2`): файлы переписываются не чаще этого периода. `DisplayTrapMarkers = { ... }`: маркеры (по умолчанию `连本带利`, `普通的酒吧`, `找人问问吧`, `也不用担心酒钱`, `魔术师`).
- Что оборачивается (имена классов и методов взяты из байткода игры, выгруженного `c7extract save`, а не угаданы):
  - **показ:** `GossipSystem.PlayBubbleByEidOrUid` / `PlayBottomBubble` / `PlayBubbleByTemplateId` / `PlayBubbleByBubbleId` / `ShowCustomBubbleByUid`, `HeadInfoBubble.ShowCustomBubble`, `HUDAside_Bubble.Refresh`, `Sequence_Panel.ShowDialoguePanel` / `OnSetBottomText` / `SetBottomText` / `ShowContent` / `SetCacheShowDialogueData`, `NPCSequence_Panel.OnRefresh`, `SequencePanelInterface.ShowDialoguePanel`, `SequenceTalk.ShowContent` / `ShowTalkWidget`, DialogueV2: `DialoguePanelInterface.ShowContent` / `ShowOptions` и `Dialogue_Panel.ShowContent` / `ShowOptions`. У `NPCSequence_Panel` (`title_lua`, `subtitle_lua`, `small_lua`) и `SequenceTalk` (`Text_Name_lua`, `Text_Title_lua`, `RTB_TalkContent*_lua`) после вызова читается ещё и текст виджетов, путь записи `view.<виджет>`;
  - **запуски диалогов:** `DialogueManagerV2.PlayDialogue` / `activateNoCameraInstance`, `NoCameraDialogueInstance.Activate` / `DealStateAndEventOnStart`, `DialogueInstanceBase.Activate`, `SceneDialogueTrigger.DelayPlayDialogue` / `AfterEnterWorld`, `LocalClientVibeNpc.AfterEnterWorld`, `CinematicManager.StartPlayCinematic` (V1 и V2). ID попадают в `display_trap_dialogs.txt`. Последний запуск (кроме VibeNpc) прикладывается к каждой записи как `ctx` вместе с `ctx_age_s`;
  - **хелперы строк** `Game.TableData.GetCutSceneDialogDataRow` / `GetDilaogueSeuqenceDataRow` / `GetCutsceneDataRow`: CJK в возвращённой строке. Хелперы из `generatedRowRepairAllowlist` не трогаются;
  - **серверный хотфикс:** `HotfixUtils.PreHotfix` / `ApplyHotfixList` / `HandleRecvHotfix` / `ExecuteHotfix` / `doHotfix` / `PostHotfix`. Пишутся имена, размер содержимого, строки с CJK (до 40 на вызов) и попадания маркеров. После `PostHotfix` записываются списки `GetAppliedHotfixList` / `GetRecvHotfixNameList`. Если содержимое хотфикса сжато, CJK в нём не будет видно;
  - **ветка пропуска `talkcontent`** (`Init.lua`, печать по буквам): `NoteTalkSkip` пишет строку с CJK, у которой нет ключа в шардах, вместе с путём виджета. Растущий текст одного виджета копится и записывается одной строкой, когда сменится или простоит 1,5 с.
- Место в цепочке: хуки показа регистрируются с приоритетом `999000`, то есть ниже ремонта (`1000000`). Ловушка оборачивает оригинал, ремонт оборачивает ловушку, поэтому аргументы видны **после** нашего перевода (`"layer":"inner"`). Если ремонт уже стоял на классе до ловушки, она встаёт снаружи и обходит аргументы после вызова (`"layer":"outer"`): таблицы ремонт переводит на месте. Хотфикс и `TableData` стоят снаружи (`3000000`). Всё работает внутри `pcall`, результаты оригинала возвращаются без изменений, включая `nil` в середине.
- Вывод идёт в `…\C7\Saved\Mods\logs\display\`:
  - `display_trap-NNN.jsonl`: запись `{"at","hook","layer","path","s","inShards","tr"?,"marker"?,"ids","ctx"?,"ctx_age_s"?,"stack"}`. `ids` собираются из `self` (DialogueID, AssetID, uid, eid, TemplateID, …), скалярных аргументов и ID-полей аргументов-таблиц. `tr` пишется, если ключ в шардах есть. Одна запись на пару (хук, текст). Каждая сессия пишет новую часть, часть закрывается на 512 КБ;
  - `display_trap_state.txt`: по хуку статус (`installed` / `pending` = модуль ещё не загружен / `no_method` / `no_class`), слой, `calls`, `cjk`, `records`, `dups`, `in_shards`, `aborted`, `max_ms`;
  - `display_trap_dialogs.txt`, `display_trap_hotfix.txt`, `display_trap_markers.txt` (записи с маркером), `display_trap_error.txt`; служебные `display_trap_load.txt`, `display_trap_load_init.txt`.
- Как читать: найти маркер в `display_trap_markers.txt`, затем посмотреть `hook`, `path` и `stack` (кто передал строку), `ctx`/`ids` (какой диалог или кат-сцена) и `inShards` (есть ли перевод в шардах). Если маркер на экране был, а ни один хук его не поймал, значит, текст ставится мимо Lua (C++ или UMG-биндинг).
- Мок-прогон: `temp\display_mock\run.lua` на `temp\luacheck\LuaRun.exe`, сценарии `noflag`, `main`, `limit`.
- Выключить: убрать `DisplayTrap` из `absoluteru_dev.lua`.

## ServerTextCorpus (TASK-063)

Dev-only **сборщик серверного текста квестов** ([tasks/TASK-063-server-flowchart-text.md](tasks/TASK-063-server-flowchart-text.md)). Боковые реплики «Имя: текст», облачка NPC из флоучартов, титры на чёрном экране и описания шагов присылает сервер готовым китайским текстом, на клиенте его нет. Модуль ловит каждое такое сообщение и копит корпус **между сессиями**.

- Флаги в `absoluteru_dev.lua`:
  - `ServerTextCorpus = true` включает сборщик. Модуль `AbsruServerText.lua` лежит рядом с `Init.lua` и подключается в блоке `if Loader.DevFlags`. Без флага модуль не грузится и ни одного хука не ставит (мок, сценарий `noflag`).
  - `ServerTextMaxRecords` (по умолчанию `5000`): новых записей за сессию. `ServerTextBudgetMs` (`2`): мс на обход аргументов одного вызова (глубина 3, до 200 узлов). `ServerTextFlushSec` (`2`): период перезаписи файлов.
- Что оборачивается (методы класса `FlowchartActionComponent`, модуль `Gameplay.NetEntities.Comps.FlowchartActionComponent`, имена из байткода): `RetMsgFlowchartSay` (13 параметров с `self`; внутри `TableDataManager:GetLangStr` → `SayFun[тип]`: `ASIDE_TALK` → `TalkSystem:ShowCustomAsideTalk`, `BUBBLE` → `GossipSystem:PlayBubbleByEidOrUid`, `BOTTOM_BUBBLE` → `GossipSystem:PlayBottomBubble`), `PlaySingleBlackScreenSubtitles` / `PlayMultiBlackScreenSubtitles` (поле `Text`), `OnMsgChangeTaskStepDescription`, `OnMsgPlayNoCutDialog`. Приоритет `999000`.
  - Запись строится до вызова оригинала, пишется после. Оригинал идёт в `pcall`: запись сохранится, даже если он упадёт, а ошибка пробрасывается дальше. Результаты не меняются.
  - Пока идёт `RetMsgFlowchartSay`, наблюдается `TableDataManager.GetLangStr` (снаружи нашего ремонта, `3000000`): первые 4 вызова (`index`, `result`) прикладываются к записи как `lang`. Так видно, что сервер шлёт именно сырой текст, а не ID, и что вернул ремонт.
- Вывод идёт в `…\C7\Saved\Mods\logs\server_text\`:
  - `corpus-NNN.jsonl`: запись `{"at","session","hook","path","s","inShards","tr"?,"args","type"?,"speaker"?,"quest"?,"lang"?}`. `args` — скалярные аргументы (`<cjk>` вместо текста), `type` — имя `SAY_TEXT_TYPE` (из `Shared.Const.FlowchartConst`), совпавшее с аргументом, `speaker` — `Name`/`Title` строки `NpcInfo` для числового аргумента, `quest` — скалярные поля `Game.QuestSystem` с Quest/Ring/Step/Task в имени. Каждая сессия пишет новую часть, на 512 КБ часть делится (`corpus-NNN-1.jsonl`). Если прочитать прошлое состояние не удалось (первая сессия или не работает `LoadFile`), часть называется `corpus-001-<дата-время>.jsonl` и прошлые не затираются;
  - `seen.txt`: хэш каждого текста, уже попавшего в корпус. Повтор считается как `dup` и не пишется. Без чтения `seen.txt` дедуп только внутри сессии (`seen_loaded=false` в состоянии), сводный дедуп делает `ServerTextHarvest.ps1`;
  - `server_text_state.txt`: `part`, `previous_state_read`, `seen_loaded`, `class`, `lang_hook`, `say_types` и по хуку статус (`installed` / `pending` / `no_method` / `no_class`), `calls`, `cjk`, `records`, `dups`, `in_shards`, `lang`, `aborted`, `max_ms`;
  - `server_text_quest_keys.txt`: ключи и типы `Game.QuestSystem` (раз за сессию), чтобы выбрать точные геттеры квеста; `server_text_error.txt`; служебные `server_text_load.txt`, `server_text_load_init.txt`.
- Сбор: `powershell -ExecutionPolicy Bypass -File tools\ServerTextHarvest.ps1` копирует файлы в `reference\server_text\<билд>\raw\` (билд — наибольший числовой в `Saved\kscache`, или `-Build`), сводит части с дедупом, сверяет с батчами (точный ключ, как `lookupGeminiText`): `known` / `pending` / `new`. Пишет `REPORT.md` и `corpus_unique.tsv`. `-Emit batch_NNN_*.json` дописывает `new`-строки в батч для `/translate-pack` и кладёт `emit_<батч>.tsv` (id, тип, говорящий, квест, соседние реплики) рядом с корпусом.
- Мок-прогон: `temp\servertext_mock\mock.lua <AbsruServerText.lua>` на `temp\luacheck\LuaRun.exe`: сценарии `noflag`, `nolib`, `main` (две сессии, дедуп между ними), `limit`, `error`, `noload`, `latelang`; `dump <папка>` пишет одну сессию на диск для проверки `ServerTextHarvest.ps1`.
- Выключить: `ServerTextCorpus = false` или убрать строку из `absoluteru_dev.lua`.

## Чек-лист проверки в игре
1. Установить сборку v2.9.9-RU (`build\Lord-of-Mysteries-Russian-Patch.exe`: он возьмёт `patch_payload` из репозитория).
2. **Сначала без флагов:** запустить игру, пройти пару экранов. В `Saved\Logs\C7.log` должна быть строка `v2.9.9-RU active hooks_installed=` и **не должно быть** `[AbsruDiag]`; строк `[CPDDRuntimeFix]`, кроме этой, `cyrillic font mode=…`, `text fit mode=…` (и, возможно, `text fit prepass=…`) и ошибок, быть не должно. Папка `Saved\Mods\logs\` не появилась. Субъективно подвисаний не больше, чем на v2.9.0.
3. Скопировать шаблон флагов (выше) в `…\C7\Saved\Mods\lua\absoluteru_dev.lua`.
4. Запустить игру. В C7.log найти `[AbsruDiag] session=… dir=…`; если там `disabled:` или есть `[CPDDRuntimeFix] diagnostics unavailable`, прислать эти строки. **При включённых флагах в C7.log видны строки `[CPDDRuntimeFix]` от `reportVerbose`** (например, `installed post-refresh widget repair for …`, `registered v2.9.9-RU`, `text fit shrunk|fail|noeffect size … budget=… text=…`, `menu button without short label enum=… text=…` — кнопка Esc-меню без короткой подписи, её `ButtonEnum` добавляется в `shortMenuLabels`).
5. Пройти экраны (на каждом 3–5 с; списки прокрутить; вкладки переключить): логин и выбор сервера → главный HUD → Esc-меню (все пункты) → сумка + подсказка предмета → снаряжение (перековка/наследование) → навыки и таланты → детали персонажа (обе вкладки характеристик) → задания (доска, список) → диалог с NPC (с выбором ответа) → магазин и биржа (лоты, аукцион) → гильдия (участники, права, события) → стиль/гардероб → настройки (графика) → статистика/DPS → Автошахматы: главное меню, энциклопедия (таланты, снаряжение, фигуры, поиск), матч (HUD, карточки, итоги) → печати/слияние → активности.
6. Постоять 30–40 с на любом экране (сброс на диск раз в 30 с), затем закрыть игру. В C7.log должны быть строки `[AbsruDiag] flush #…` с `tick_ms_max` не больше ~3.
7. В репозитории: `powershell -ExecutionPolicy Bypass -File tools\CollectDiagLogs.ps1`. Открыть `reference\logs\<дата>\report\REPORT.md`.
8. Чтобы выключить диагностику, удалить `Saved\Mods\lua\absoluteru_dev.lua`. Папку `Saved\Mods\logs\` можно удалить вручную.

**Маршрут проверки подгонки текста (TASK-011, v2.9.7):** магазин (карточки товаров, «В неделю 0/70», 2–3 вкладки и прокрутка) → задания (главы, вкладки «Основной квест» / «Побочный квест», описание) → подземелья («Предпросмотр наград») → HUD (подписи кнопок, навыков, счётчики) → Путь Бога, Сумка, Активности, Боевой пропуск, Спутники (текст при открытии — сразу русский) → логин и выбор сервера → Автошахматы (синергии матча, энциклопедия) → Esc-меню (без изменений). Если экран хуже, чем в v2.9.6, — `TextFit = "legacy"` и/или `EarlyNested = false`, тот же экран ещё раз. С v2.9.8 `legacy` — режим по умолчанию; проверка режима `cap` — [tasks/TASK-013-text-fit-cap.md](tasks/TASK-013-text-fit-cap.md), раздел «Проверка». Смотреть `fit.md`, `late.md`, `overflow_top.md`, `REPORT.md`. Полный чек-лист — [tasks/TASK-011-text-fit.md](tasks/TASK-011-text-fit.md), раздел «Проверка».

**Выяснится по первой сессии:** создаёт ли `SaveStringContentToFile` папку `logs/` (если нет — файлы в `Saved\Mods\` с тем же префиксом `absru-`, видно по `dir=` в маркере), какие API доступны (`session.json → api`), реальная цена тика (`budget.tick_ms_max`).
