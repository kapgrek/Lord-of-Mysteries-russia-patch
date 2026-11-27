# TASK-051: Выгрузка текстур надетого костюма в PNG

Дорожная карта: [ROADMAP.md](ROADMAP.md) (строку добавляет чат исполнения). Основа: [TASK-050](TASK-050-model-probe.md) (проба моделей) и конвейер «текстура → RT → PNG» из [TASK-018](TASK-018-godway-export.md).

Статус: **исполнено 2026-11-27, ждёт проверки в игре** (ход исполнения — в конце файла).

## Цель
Выгрузить в PNG все текстуры материалов персонажа игрока (костюм, тело, голова, волосы, аксессуары) в полном разрешении, с правильной гаммой. Рядом положить описание: какой текстуре какой материал, слот и параметр соответствуют. Это референс для собственной модели в Blender: по текстурам видны UV-раскладка, распределение разрешения, стиль покраски и набор масок.

Решение пользователя (2026-11-27): геометрию дальше не копаем, делаем текстуры.

## Что установлено (проба TASK-050, `reference/model_export/raw/2026-11-27_1753/`)
- Актёр `BP_PlayerCharacter_C` через `GameplayStatics.GetPlayerCharacter`. 8 компонентов SkeletalMesh: ведущий `CharacterMesh0` (`SK_F_visionary_Coat_004`, 21 слот), `BodyLower`, `Leg`, `Shoe`, `Hair`, `Head`, `EarAccessory_1/2`. Морфов нет.
- `components.json` → `components[].materials[].chain[]`: цепочка MID → MIC → … → Material с `TextureParameterValues` (путь, имя, размер, `SRGB`). Пример: `M_Cloth_S` — `Albedo`, `Albedo_UV2`, `Normal`, `NRM_UV2`, `PBRMask`, `Mask2`, `AdditionMask`, `Multicolor_NoiseTex`; `M_CharacterBodySkin` — `BaseColor`, `Normal`, `Mask`, `Aging_Normal_Body`. Одежда 1024², шум 512², служебные сэмплеры `C7_*Sampler` 1–4 px.
- Одна и та же текстура встречается во многих слотах и в LOD1-материалах: уникальных намного меньше, чем пар (слот, параметр).
- Геометрия недоступна: `CopyMeshFromSkeletalMesh` → «Source Meshes are not available at Runtime».
- Рабочий конвейер TASK-018 (`AbsruAssetExport.lua`): `createTarget` → `ClearRenderTarget2D` → `beginCanvas` / `K2_DrawTexture(..., BLEND_Opaque)` / `endCanvas` → `exportTarget` (`ExportRenderTarget`) → `releaseTarget`. Формат RT по флагу текстуры `SRGB`: `true` → `RTF_RGBA8_SRGB`, `false` → `RTF_RGBA8`. Перед экспортом `SetForceMipLevelsToBeResident(30, 0)` и ожидание (`MIP_WAIT_MS = 2000`), см. `prepareTexture` / `exportTextureItem`. `ExportTexture2D` не работает (файл 0 байт). Эти функции пока лежат только в `AbsruAssetExport.lua`, в `AbsruExportUtil.lua` их нет.

## План

### Шаг 1. RT-конвейер в `AbsruExportUtil.lua`
Перенести из `AbsruAssetExport.lua` в `AbsruExportUtil.lua` (без изменения поведения) всё, что нужно для экспорта одной Texture2D: `createTarget`, `releaseTarget`, `clearTarget`, `newDrawContext`, `beginCanvas`, `endCanvas`, `exportTarget`, подготовку мипов (часть `prepareTexture`). Состояние (`S.job`, контекст мира, функции записи) передавать параметром или через небольшой объект-контекст, а не через глобальные `S` модуля. После переноса мок TASK-018 (`temp/export_mock/run_all.ps1`) должен проходить без изменений.

### Шаг 2. Режим текстур в `AbsruModelProbe.lua`
Флаг в `absoluteru_dev.lua`:
```lua
ModelExport = { Textures = true, GeometryMeshes = 0, DelaySec = 10 },
```
- `Textures = true` добавляет после стадии `skeleton` стадию `textures`. При `GeometryMeshes = 0` стадия `geometry` пропускается. Остальные стадии и файлы пробы остаются как есть (компоненты и скелет пишутся заново, это нужно для связи с текстурами).
- **Сбор.** Пройти `components[].materials[].chain[].TextureParameterValues` всех компонентов (данные уже собраны стадией `components`). Дедупликация по пути объекта текстуры. На каждую уникальную текстуру — список использований `{ component, slot_index, slot_name, material (верхний MID/MI), param }`.
- **Экспорт.** Очередь: одна текстура за тик. Перед экспортом `SetForceMipLevelsToBeResident(30, 0)` и ожидание `MipWaitMs` (по умолчанию 3000). Записать `IsFullyStreamedIn()`, если метод доступен, иначе `"unknown"`. RT размером `Blueprint_GetSizeX/Y`, формат по `SRGB` (не прочитался → выгрузить оба варианта `.srgb.png` и `.linear.png`), Canvas `BLEND_Opaque`, `ExportRenderTarget` → `textures/<имя текстуры>.png`. Служебные текстуры размером ≤ 8 px выгружать тоже: это дёшево, а в них константные цвета.
- **Проверка уровня мипа:** после экспорта `readPixels` в сетке 4×4 точек. Если все точки одинаковы у текстуры больше 64 px — пометить `flat = true` (подозрение на непрогруженный мип или пустую текстуру).
- **Normal map.** Записать `CompressionSettings` каждой текстуры. Canvas у текстур `TC_Normalmap` (BC5) может сам восстанавливать Z и переводить в 0..1. Что получилось, зафиксировать: у `*_N`/`*_NRM` — средний цвет по точкам `readPixels` (ожидается около (128,128,255)). Без перекодирования в Lua: офлайн-скрипт это проверит и при необходимости пересоберёт.
- `textures.json`: по каждой текстуре `path`, `name`, `file`, `w`, `h`, `SRGB`, `CompressionSettings`, `LODGroup`, `AddressX/Y`, `rt_format`, `streamed`, `flat`, `pixels` (сетка), `uses[]`.
- `materials_index.json`: по каждому компоненту и слоту — цепочка материалов (имена), scalar/vector-параметры верхнего MID (действующие значения через `K2_GetScalarParameterValue`/`K2_GetVectorParameterValue` по именам из цепочки) и ссылки на текстуры по параметрам. Это нужно, чтобы потом собрать похожий материал в Blender.
- Потолок: 300 файлов и 400 МБ (по несжатому RGBA), иначе `[AbsruModel] limit …` и остановка.
- Строка в C7.log: `[AbsruModel] textures done=<n> failed=<n> flat=<n> streamed_unknown=<n> mb=<m> json=…`.

### Шаг 3. Сбор `tools/ModelExport.ps1` (без `-ProbeOnly`)
1. Скопировать из игры (только чтение) `logs/model/**` и строки `[AbsruModel]` в `reference/model_export/raw/<дата>/` — как в `-ProbeOnly`.
2. Собрать `reference/model_export/<имя ведущего меша, например SK_F_visionary_Coat_004>/`:
   - `textures/<компонент>/<текстура>.png`. Текстура, общая для нескольких компонентов, лежит в `textures/_shared/`.
   - Проверка PNG: сигнатура, размер по заголовку совпадает с `textures.json`.
   - Normal map: средний цвет по PNG (`LockBits`). Если похоже на «сырой» BC5 (B ≈ 0), записать в отчёт и сделать копию `<имя>.rebuilt.png` с восстановленным Z = sqrt(1 − x² − y²) (только копия, оригинал не трогать).
   - `components.json`, `skeleton.json`, `textures.json`, `materials_index.json`.
   - `README.md`: таблица «компонент → меш → слоты → текстуры (albedo / normal / маски)», список `flat` и `streamed != true`, что такое `Mask2`/`PBRMask`/`AdditionMask` по наблюдаемым каналам (средние R/G/B/A — какой канал чем занят, без догадок о смысле).
3. `-FromRaw <папка>` — пересборка без игры.

### Шаг 4. Документы
`docs/DIAGNOSTICS.md` (раздел ModelExport: флаг `Textures`, `MipWaitMs`, файлы, строка лога), `docs/PROJECT_MAP.md`, `ROADMAP.md`. Версию не поднимать, релиз не собирать.

## Ограничения
Как в TASK-050: Lua — UTF-8 без BOM, LF; всё через `pcall`; запись только в `Loader.Root .. "logs/model/"`; игру не запускать и в её папку не писать; ассеты NetEase — только `reference/` (не в git).

## Проверка
**Автоматическая:** `VerifyPatch.ps1`; мок TASK-018 после переноса конвейера; мок TASK-050 (сценарии a–e) и новый мок стадии `textures` (3 текстуры, одна общая для двух компонентов, одна с `SRGB = nil`, одна «плоская»); `ModelExport.ps1` и `-FromRaw` на `temp/fake_game` с маленькими PNG, включая normal map с B = 0.

**Чек-лист для пользователя:**
1. Переустановить пакет: `build\Lord-of-Mysteries-Russian-Patch.exe --payload D:\gameDev\AbsoluteRU\patch_payload` (игра закрыта).
2. В `absoluteru_dev.lua` заменить строку `ModelExport` на `ModelExport = { Textures = true, GeometryMeshes = 0, DelaySec = 10 },`.
3. Надеть нужный костюм, зайти в мир, стоять на месте **2 минуты**, выйти. В C7.log искать `[AbsruModel] textures done=…`.
4. `tools\ModelExport.ps1`, открыть `reference/model_export/<меш>/README.md`.

## Дальше (не в этой задаче)
Перебор костюмов через превью гардероба без надевания.

## Ход исполнения (2026-11-27)
- **Шаг 1.** В `AbsruExportUtil.lua` перенесены дословно `createTarget`, `releaseTarget`, `exportTarget`, `readPixels`, `newDrawContext` (локальная), `beginCanvas`, `endCanvas`, `canvasCopy`, `clearTarget`, `vector2`, `linearColor`, а из `prepareTexture` — его движковая часть: `U.prepareMips(texture, rec)` (свойства `U.TEXTURE_PROPS`, `SRGB`, `SetForceMipLevelsToBeResident(30, 0)`). Состояние рендера (lib, ctx, targets, format, blendOpaque, кэши contextStruct/canvasSig) передаётся первым аргументом `J`, папка, имя и `fileExists` — аргументами `exportTarget`. В `AbsruAssetExport.lua` на месте функций остались однострочные обёртки над `U.*(S.job, …)`, так что места вызова не менялись. Локальных переменных: 158 (было 159), у `AbsruExportUtil.lua` 31.
- **Шаг 2.** `AbsruModelProbe.lua`: `ModelExport.Textures = true` вставляет стадию `textures` перед `geometry`, `MipWaitMs` по умолчанию 3000, `GeometryMeshes = 0` даёт `geometry.skipped`. `componentInfo` теперь возвращает и объекты материалов слотов. Сбор: цепочка до 4 уровней, действующие значения через `K2_Get*ParameterValue` верхнего материала, если методов нет — первое значение вниз по цепочке (`values_via` в `materials_index.json`). Перекрытые параметры родителя в выгрузку не попадают, берётся только действующая текстура параметра. Дальше всё по плану: дедупликация по пути, `uses[]`, очередь по одной текстуре за тик, два варианта при `SRGB = nil`, сетка 4×4, `flat`, `normal_avg`, потолок 300 файлов / 400 МБ, `textures.json` (перезапись каждые 10 экспортов и в конце), `materials_index.json`, строка `[AbsruModel] textures …`. Плоские имена `textures+x.png`, если `ExportRenderTarget` не создал подпапку (проверка на первом экспорте, как в TASK-018). Строка `ready` дополнена `textures=`, в `config` пробы записаны `Textures` и `MipWaitMs`.
- Отличие от кода TASK-018: в `AbsruAssetExport.lua` из-за приоритета `and`/`or` выражение `rec.streamed = okStream and streamed == true or (okStream and false or "unknown")` записывает `"unknown"`, когда `IsFullyStreamedIn()` вернул `false`. В пробе это исправлено (`false` остаётся `false`). В AssetExport не трогал, чтобы не менять его поведение.
- **Шаг 3.** `tools/ModelExport.ps1`: без `-ProbeOnly` после сводки собирается `reference/model_export/<ведущий меш>/`: `textures/<компонент>/`, `textures/_shared/`, четыре JSON и `README.md`. Проверка PNG по сигнатуре и IHDR, статистика каналов и пересборка Z — C#-класс через `Add-Type` (System.Drawing, LockBits). Normal map со средним B < 32 получает копию `*.rebuilt.png`. `-FromRaw <папка>` пересобирает без игры, папка игры при этом не нужна. Запись в папку игры по-прежнему запрещена. Если `textures.json` нет — предупреждение и только сводка. Повторная сборка заменяет `textures/` в папке меша (это `reference/`, не игра).
- **Шаг 4.** `docs/DIAGNOSTICS.md` (флаг `Textures`, `MipWaitMs`, стадия, файлы, строки лога, сбор), `docs/PROJECT_MAP.md`, `docs/tasks/ROADMAP.md` (строка 12, строка 11 — итог пробы TASK-050).
- **Проверка (автоматическая):**
  - `VerifyPatch.ps1` — OK (Init.lua 182/190, AbsruAssetExport 158/180, AbsruExportUtil 31/60, AbsruModelProbe 79/180).
  - Мок TASK-018 (`temp/model_mock/asset_regress.lua`, файла `temp/export_mock/run_all.ps1` уже нет): режимы `probe`/`retainer`/`full`, а также новый режим `rich` с Canvas API, `FVector2D`/`FLinearColor`, обходом панели с Texture2D и MID (покрывает `createTarget` → `beginCanvas` → `K2_DrawTexture` → `endCanvas` → `exportTarget` → `readPixels` → `releaseTarget` со всеми аргументами). Вывод до и после переноса совпадает, отличаются только номера строк в текстах ошибок Lua и адреса таблиц. Режим `full` в моке не стартует (0 тиков) ни до, ни после: панель-заглушка не проходит проверку корня. `canvasCopy` поэтому покрыт мок-пробой TASK-051, а не TASK-018.
  - Мок TASK-050 (a–e) — итоги без изменений. Новый сценарий (t): `Textures = true`, `GeometryMeshes = 0`, 4 текстуры. `T_Body_D` (SRGB) общая для Body и Head, `T_Body_N` (linear, `CompressionSettings = 1`, readback B = 0), `T_Mask_Flat` (SRGB не читается, один цвет) и `T_Hat_D` (только Hat, `IsFullyStreamedIn = false`). Итог `[AbsruModel] textures done=4 failed=0 flat=1 streamed_unknown=2 mb=21.5`: форматы RT 3/2/3, у маски `.srgb.png` + `.linear.png`, `flat` только у маски, `normal_avg` = [126,122,0], `uses` общей текстуры с обоими компонентами, `Roughness` через K2 = 0.75, остальные значения из цепочки, `geometry.skipped`.
  - `ModelExport.ps1` на `temp/fake_game_tex` (`temp/model_mock/make_fake_tex.ps1`: вывод мока t, PNG 64/32/16/8 px, `T_Hat_D` в плоском режиме `textures+T_Hat_D.png` и намеренно 8×4 вместо 8×8). Сборка `SK_Body_01/`: `_shared/` (D, N, маска ×2), `Hat/T_Hat_D.png`, `T_Body_N.rebuilt.png` (пиксель центра 128,128,255), README с таблицей слотов, `flat`, `streamed`, каналами маски (`R: const 9; G: const 200; B: const 0`). Единственная найденная проблема — намеренное расхождение размера T_Hat_D. `-FromRaw` на той же raw-копии даёт тот же README (кроме строки источника). `-ProbeOnly` останавливается после сводки. `-Out` внутри папки игры отклоняется.
- Не проверено (зависит от игры): работает ли Canvas с текстурами персонажа (BC5/BC7, streaming-мипы) так же, как с UI-текстурами TASK-018; хватает ли 3 с на мипы 1024²; что делает Canvas с `TC_Normalmap` (это и покажет `normal_avg` и README); доступны ли `K2_Get*ParameterValue` у MID персонажа.
