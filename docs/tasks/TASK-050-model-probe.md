# TASK-050: Проба выгрузки моделей персонажа и костюмов из памяти игры

Дорожная карта: [ROADMAP.md](ROADMAP.md) (строку добавляет чат исполнения). Родственная задача: [TASK-018](TASK-018-godway-export.md), откуда переиспользуется подход «читаем из памяти, без AES-ключа».

Статус: **исполнено 2026-11-27, ждёт пробы в игре** (ход исполнения — в конце файла). Версия патча не менялась, релиза нет.

## Цель
Понять, что из моделей персонажа и костюма (модульная одежда) можно выгрузить из работающей игры через Lua-мод, и выгрузить то, что получится. Нужно пользователю как референс для собственной модели в Blender: устройство модульного костюма, скелет, пропорции, материалы. Если получится, то ещё и сама геометрия (OBJ).

Это **проба** (один короткий заход в игру). Полная выгрузка (все костюмы, текстуры PNG, веса) — отдельная задача после результата пробы.

Решение пользователя: **без AES-ключа и без инъекций.** В игре стоит ACE (`Binaries\Win64\AntiCheatExpert\ACE-*.sys`), поэтому RenderDoc, Ninja Ripper и подобное исключены. Работает только штатный путь Lua-мода, как у CPDD и TASK-018.

## Что установлено (только чтение файлов игры, 2026-11-27)
- `C7-Win64-Shipping.exe` содержит строки (ASCII и UTF-16): `GeometryScript`, `CopyMeshFromSkeletalMesh`, `CopyMeshFromStaticMesh`, `GetSectionFromStaticMesh`, `KismetProceduralMeshLibrary` (только UTF-16), `ProceduralMeshComponent`, `MeshDescription`, `bAllowCPUAccess`, `GetRefPosePosition` (только ASCII). `GetSkinnedVertexPosition` нет. Значит, плагины GeometryScripting и ProceduralMeshComponent вкомпилированы. **Доступны ли их UFUNCTION из slua и отдают ли они данные в cooked-сборке, не проверено:** у мешей без CPU-доступа рантайм-копия может вернуть ошибку или пустой меш.
- Персонаж игрока в Lua: `Game.me` (сущность), `Game.me.CppEntity` (C++-обёртка с методами `KAPI_*`: `KAPI_GetLocation`, `KAPI_Actor_GetComponentByClass` → id компонента). Объект по id: `Game.ObjectActorManager:GetObjectByID(id)` (или `import("KGObjectActorManager")`). Образец: `Init.lua:7224-7273` (`sceneTextObjectByID`, `liveSceneTextWidgetComponent`).
- Готовая инфраструктура в `AbsruAssetExport.lua`: `warn`, `get`, `callMethod`, `importSafe`, `objectPath`/`objectName`/`className`, `describe`, `metaKeys`, `eachPair`, `count`/`item` (TArray), `materialParams` (`:580`, цепочка MID → MIC → Material), `loadObject` (`:717`), `schedule` (`:1724`, таймер `Game.NewUIManager:AddTimerWithFunction`), создание UObject (`newWidget`, `:787`: `Game.ObjectActorManager:KGNewObject` → `NewObject`), запись файлов (`E.Start`, `:3593-3625`: `LuaFunctionLibrary.SaveStringContentToFile`, проверка записи через `LoadFile`), world context (`GetContextObject`, `:1056`). Правило slua из TASK-018: out-параметры передаются **экземплярами** структур, не типами и не `nil`; UPROPERTY метатаблица не перечисляет, поля пробуются по имени.
- Подключение dev-модулей: `Init.lua:1429-1453` (внутри `if Loader.DevFlags`, после старта `AbsruDiagnostics`).

## План

### Шаг 1. Модуль `AbsruModelProbe.lua`
Новый файл `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruModelProbe.lua`. Грузится в `Init.lua` в том же блоке `if Loader.DevFlags`, **только если** `Loader.DevFlags.ModelExport` — непустая таблица и `runtimeFixes.Diag` запущен (нужен `EncodeJson`). Без флага модуль не загружается, у игроков ничего не меняется.

Общие хелперы не копировать построчно: вынести из `AbsruAssetExport.lua` в таблицу `E.Util` (или в новый маленький `AbsruExportUtil.lua`, на выбор исполнителя) и использовать в обоих модулях. Поведение `AbsruAssetExport` при этом не меняется (мок-прогон TASK-018 должен проходить).

Флаг в `absoluteru_dev.lua`:
```lua
ModelExport = { Probe = true, DelaySec = 10, GeometryMeshes = 1 },
```
- Запуск без панели: таймер раз в 2 с ждёт `Game.me` и актёра игрока, затем через `DelaySec` выполняет стадии, **одна стадия за тик**, всё через `pcall`. Один раз за сессию.
- Вывод: `Saved/Mods/logs/model/` (запасной вариант `logs/model-`, как у TASK-018). `probe_model.json` перезаписывается до и после каждой стадии (при падении видно стадию).
- Ошибки: `[AbsruModel] error stage=<стадия>: …` (первые 3 на стадию), после 200 модуль отключается.

Стадии:
1. **`api`.** Записать, что импортируется и какие методы есть (через `get`, тип значения). Классы-кандидаты (имена в UE различаются по версиям, пробовать все): `GeometryScriptLibrary_StaticMeshFunctions` (в UE5 там `CopyMeshFromStaticMesh` **и** `CopyMeshFromSkeletalMesh`), `GeometryScriptLibrary_SkeletalMeshFunctions`, `GeometryScriptLibrary_SceneUtilityFunctions` (`CopyMeshFromComponent`), `GeometryScriptLibrary_MeshQueryFunctions` (`GetVertexCount`, `GetNumTriangleIDs`, `GetAllVertexPositions`, `GetAllTriangleIDs`, `GetTriangleIndices`, `GetTriangleUVs`, `GetNumUVSets`, `GetTriangleNormals`/`GetTriangleNormalTangents`, `GetTriangleMaterialID`), `GeometryScriptLibrary_ListUtilityFunctions` (`ConvertVectorListToArray`, `ConvertIndexListToArray`, `ConvertTriangleListToArray`, `GetVectorListLength`), `GeometryScriptLibrary_MeshBoneWeightFunctions` (`MeshHasBoneWeights`, `GetVertexBoneWeights`), `GeometryScriptLibrary_MeshMaterialFunctions`, `KismetProceduralMeshLibrary` (`GetSectionFromStaticMesh`), `DynamicMesh` (класс для `NewObject`), `GameplayStatics`, `SkeletalMeshComponent`, `StaticMeshComponent`, `SkinnedMeshComponent`, `GroomComponent`, `ChildActorComponent`.
2. **`actor`.** Найти актёра игрока, перепробовать и записать, что сработало: `GameplayStatics.GetPlayerCharacter(ctx, 0)`, `GetPlayerPawn(ctx, 0)`, поля/методы `Game.me` и `Game.me.CppEntity` с `Actor`/`actor`/`GetActor`/`KAPI_*Actor*` в имени (перечень ключей через `metaKeys`/`eachPair`, первые 200), `ObjectActorManager:GetObjectByID`. Проверка, что это игрок: `K2_GetActorLocation()` ≈ `Game.me.CppEntity:KAPI_GetLocation()` (записать оба). Записать класс и путь актёра, `GetAttachedActors` (класс, путь).
3. **`components`.** У актёра и у прикреплённых актёров: `K2_GetComponentsByClass(SkeletalMeshComponent | StaticMeshComponent | GroomComponent)` (если нет — `KAPI_Actor_GetComponentByClass` + `GetObjectByID`, а также `GetChildrenComponents(true)` от `K2_GetRootComponent()`). По каждому → `components.json`:
   - имя, класс, видимость, `GetAttachParent` + `GetAttachSocketName`, относительный трансформ;
   - ассет меша: `SkeletalMesh` / `SkinnedAsset` / `GetSkeletalMeshAsset()` / `GetStaticMesh()` — путь и имя;
   - **модульность:** `LeaderPoseComponent` / `MasterPoseComponent` (имя ведущего компонента), `AnimClass`/`GetAnimInstance()` класс, `PhysicsAssetOverride`/`GetPhysicsAsset()`;
   - материалы: `GetNumMaterials`, `GetMaterialSlotNames`, по каждому `GetMaterial(i)` → `materialParams` (имена и значения scalar/vector/texture по цепочке; у текстур — путь, размер, `SRGB`);
   - у ассета: число LOD (`GetNumLODs`/`GetLODNum`), у StaticMesh `GetNumVertices(0)`, `GetNumTriangles(0)`, `GetNumSections(0)`, `bAllowCPUAccess`; у SkeletalMesh — имена морфов (`GetAllMorphTargetNames` или поле `MorphTargets`), `Skeleton` (путь);
   - Groom (если найдётся): путь ассета, только запись.
4. **`skeleton`.** Для ведущего SkeletalMeshComponent → `skeleton.json`: `GetNumBones`, по индексу `GetBoneName(i)`, `GetParentBone(name)`, трансформ кости в пространстве компонента (`GetSocketTransform(name, 2)`, RTS_Component = 2), `GetRefPosePosition(i)` если есть, `GetAllSocketNames`. Отдельно — у каждого ведомого компонента число костей и совпадает ли скелет с ведущим.
5. **`geometry`.** Для первых `GeometryMeshes` мешей (по возрастанию числа вершин/треугольников из стадии 3, если известно; иначе голова или волосы раньше тела) перепробовать способы копирования в `UDynamicMesh` (создать через `NewObject`, как `newWidget`) и записать по каждому `outcome`, сообщения `Debug` (если передавался), число вершин и треугольников:
   1. `CopyMeshFromSkeletalMesh(asset, mesh, options, LOD, outcome, debug)` с `FGeometryScriptMeshReadLOD.LODType` = `RenderData` (3), затем `MaxAvailable` (0), `LODIndex = 0`;
   2. `CopyMeshFromComponent(component, mesh, options, bTransformToWorld=false, …)` — у SkinnedMeshComponent это может дать позированную сетку из render data;
   3. для StaticMesh — `CopyMeshFromStaticMesh` (те же LODType) и `KismetProceduralMeshLibrary.GetSectionFromStaticMesh(mesh, 0, section, …)` с out-массивами экземплярами.
   Первый способ с ненулевыми вершинами → OBJ `meshes/<компонент>.obj`: `v`, `vt` (UV0), `vn`, `usemtl <слот>` по `GetTriangleMaterialID`, `f v/vt/vn`. Данные брать пакетно (`GetAllVertexPositions` → `ConvertVectorListToArray`), строить строку по частям с бюджетом `FrameBudgetMs` за тик, писать одним `SaveStringContentToFile`. Если UV/нормали недоступны — OBJ только с `v`/`f` и пометка в JSON. Веса: `MeshHasBoneWeights` и `GetVertexBoneWeights` для первых 100 вершин — только факт доступности и пример в JSON.
   Потолок: 300 000 вершин на меш и 64 МБ на пробу; превышение → пропуск с пометкой.
6. **`done`.** Строка в C7.log:
   `[AbsruModel] probe actor=<класс|nil> via=<способ> comps=<n> skel=<n костей> leader=<имя|nil> gs=<ok|missing> copy=<способ:вершины|fail> obj=<файл|none> json=<путь>`.

### Шаг 2. Сбор `tools/ModelExport.ps1 -ProbeOnly`
UTF-8 с BOM. Копирует **из игры** (только чтение) `Saved/Mods/logs/model/**` (или `logs/model-*`) и строки `[AbsruModel]` из `Saved/Logs/C7.log` в `reference/model_export/raw/<yyyy-MM-dd_HHmm>/`. Пишет там `probe_summary.md`: актёр и способ, таблица компонентов (меш, ведущий, слоты материалов, морфы), число костей, итог каждого способа копирования, список OBJ с числом вершин/граней (по строкам `v`/`f`). Без `-ProbeOnly` — сообщение «полная выгрузка не реализована». Проверить на `temp/fake_game`.

### Шаг 3. Документы
- `docs/DIAGNOSTICS.md`: раздел «ModelExport (TASK-050)»: флаг, стадии, файлы, строка в C7.log.
- `docs/PROJECT_MAP.md`: строки для `AbsruModelProbe.lua` и `tools/ModelExport.ps1` (и `AbsruExportUtil.lua`, если вынесен).
- `ROADMAP.md`: строка TASK-050. Версию патча **не поднимать**, релиз не собирать: модуль dev-only.

## Ограничения
- Lua — UTF-8 без BOM, LF. В `Init.lua` новых локальных верхнего уровня не добавлять (VerifyPatch), подключение — внутри существующего блока `if Loader.DevFlags`. В модуле — не больше ~180 локальных в главном чанке (константы в одной таблице, как `K` в TASK-018).
- Все вызовы движка через `pcall`. Нет `io.open`, запись только в `Loader.Root .. "logs/model/"`.
- Игру не запускать, в папку игры не писать (AGENTS.md §1). Проверку в игре делает пользователь.
- Всё полученное — ассеты NetEase: только `reference/` (не в git).

## Проверка
**Автоматическая:** `VerifyPatch.ps1` OK; без `ModelExport` модуль не грузится (`require` только в ветке флага); мок-прогон на Lua 5.4 (`temp/luacheck/LuaRun.exe`) с заглушками: (а) GeometryScript отсутствует, (б) копия возвращает 0 вершин, (в) копия возвращает маленький меш (куб) → корректный OBJ; мок TASK-018 (`temp/export_mock/run_all.ps1`) без ошибок после выноса хелперов; `ModelExport.ps1 -ProbeOnly` на `temp/fake_game`.

**Чек-лист для пользователя:**
1. В `…\C7\Saved\Mods\lua\absoluteru_dev.lua` (рядом с `Enabled = true`) добавить `ModelExport = { Probe = true, DelaySec = 10, GeometryMeshes = 1 },`.
2. Запустить игру, зайти персонажем в мир, постоять **30 с** на месте (лучше без боя), выйти.
3. В `Saved\Logs\C7.log` найти `[AbsruModel] probe …`; ошибки — `[AbsruModel] error stage=…`. Если игра упала, это тоже результат: стадию покажет `probe_model.json`.
4. Запустить `tools\ModelExport.ps1 -ProbeOnly`, принести `reference/model_export/raw/<дата>/probe_summary.md` в чат анализа.

## Ход исполнения (2026-11-27)
- **Шаг 1.** Хелперы вынесены в новый `AbsruExportUtil.lua` (дословно, тем же скриптом построчного переноса): `nowMs`, `stamp`, `warn`, `clip`, `importSafe`, `get`, `callMethod`, `objectPath`/`objectName`/`className`, `count`/`item`, `describe`, `metaKeys`, `eachPair`, `pairsDump`, `expand`, `shortName`, `safeName`, `toBool`, `mb`, `textureSize`, `materialParams` (список полей — `U.MATERIAL_ARRAYS`), `loadObject`. В `AbsruAssetExport.lua` на их месте `local U = require(…AbsruExportUtil)` и локальные псевдонимы — число локальных то же (159). Новый `AbsruModelProbe.lua` (67 локальных) подключается в `Init.lua` внутри блока `if Loader.DevFlags`, после AssetExport, только при непустой таблице `ModelExport` и запущенной диагностике; ошибка старта → `[CPDDRuntimeFix] model probe unavailable: …`. В `VerifyPatch.ps1` добавлены проверки обоих модулей (пороги 60 и 180).
- Отличия от плана, сделанные по ходу: (1) порядок мешей — по группе имени (голова/волосы/лицо → прочее → тело), внутри группы скелетные части раньше статических, затем по вершинам LOD0: у SkeletalMesh число вершин заранее неизвестно, а при `GeometryMeshes = 1` главный вопрос — читается ли скелетный костюм, а не шляпа; (2) UV и нормали берутся пакетно по вершинам (`GetMeshPerVertexUVs`, `GetMeshPerVertexNormals`, классы `MeshUVFunctions`/`MeshNormalsFunctions` добавлены в стадию `api`), материал треугольника — `GetAllTriangleMaterialIDs`; поштучные `GetTriangleUVs`/`GetTriangleNormals` только записываются в `api`; (3) пробуются **все** способы копирования (для отчёта), OBJ строится из первого успешного; (4) перед каждой попыткой копирования `probe_model.json` перезаписывается с `geometry.current` — при падении игры видно, на каком меше и способе.
- **Шаг 2.** `tools/ModelExport.ps1 -ProbeOnly` (UTF-8 с BOM): копия `logs/model/**` или `logs/model-*` (плоские `meshes+x.obj` → `meshes\x.obj`), строк `[AbsruModel]` и `model probe unavailable` из C7.log и `absoluteru_dev.lua` в `reference/model_export/raw/<дата>/`, `probe_summary.md`. Без `-ProbeOnly` — ошибка «Полная выгрузка моделей не реализована». Запись в папку игры запрещена проверкой `Assert-OutsideGame`.
- **Шаг 3.** `docs/DIAGNOSTICS.md` (раздел «ModelExport (TASK-050)»), `docs/PROJECT_MAP.md` (строка таблицы и дерево: `AbsruModelProbe.lua`, `AbsruExportUtil.lua`, `ModelExport.ps1`), `docs/tasks/ROADMAP.md` (этап 11).
- **Проверка (автоматическая):**
  - `VerifyPatch.ps1` — OK (Init.lua 182/190, AbsruAssetExport 159/180, AbsruExportUtil 28/60, AbsruModelProbe 67/180, блоки сбалансированы).
  - Lua-интерпретатора на машине не было (`temp/luacheck` очищен вместе с `temp/`). `temp/luacheck/LuaRun.exe` собран заново: маленький C#-хост на `lua51.dll` из OBS Studio — это LuaJIT 2.1, т. е. та же семантика Lua 5.1, что у slua в игре (а не Lua 5.4 из плана).
  - Мок TASK-018 (`temp/export_mock/run_all.ps1`) тоже был удалён. Вместо него `temp/model_mock/asset_regress.lua`: режимы `probe`, `retainer`, `full` прогнаны **до** и **после** выноса хелперов — вывод (все JSON и строки лога) совпадает, кроме пути к файлу в текстах ошибок Lua.
  - `temp/model_mock/model_mock.lua` (заглушки актёра, двух SkeletalMeshComponent с ведущим, StaticMesh-шляпы, оружия, цепочки MID → MIC → Material с текстурой, скелета из 3 костей): (а) GeometryScript нет → `gs=missing copy=fail obj=none`, меши помечены `skipped: no geometry API`; (б) копия даёт 0 вершин → все способы `empty`, outcome и сообщение Debug записаны, `copy=fail`; (в) куб → `copy=skel_asset:RenderData:8 obj=meshes/Head.obj`, OBJ 8 `v`/`vt`/`vn`, 12 `f`, два `usemtl`; (г, дополнительно) GeometryScript пуст, `GetSectionFromStaticMesh` отдаёт массивы → OBJ шляпы из массивов (`v`/`vt`/`f`, пометка про нормали). Ошибок `[AbsruModel] error` нет.
  - `ModelExport.ps1 -ProbeOnly` на `temp/fake_game` (вывод мока (в), `meshes/Head.obj` и плоский `meshes+Hat.obj`) и `temp/fake_game_flat` (`logs/model-*`) — обе папки восстановлены, сводка полная; без ключа и с `-Out` внутри игры — отказ.
- Не проверено: всё, что зависит от реальной игры (доступность UFUNCTION GeometryScript из slua, соглашения slua по out-параметрам и спискам GeometryScript, отдаёт ли cooked-меш вершины). Это и есть проба.
- **Первая проба в игре (2026-11-27 17:34) зависла на `waiting for player`.** Файлы `model-state.txt` и `probe_model.json` записаны в 17:34:25 (`reference/model_export/raw/2026-11-27_1740/`), строк `[AbsruModel]` в C7.log нет: первые строки Lua в логе появляются только в 17:34:43, `Game.NewUIManager` — в 17:34:46, первая панель — в 17:34:47. При загрузке Init.lua таймера ещё нет, `schedule(K.WAIT_SEC, waitPlayer)` вернул false, и модуль выключился (`disable("timer unavailable")`). Запись об этом тоже потерялась, потому что Log тогда ещё не работал.
- **Исправление (2026-11-27):** `Start` больше не выключает модуль без таймера. Ожидание игрока взводит `arm(by)`: сначала при `Start` (`armed_by = "start"`), а если таймера нет — при первом `UIComponent.Open` (новая `M.OnPanelOpen`, вызов в `Init.lua` рядом с `AssetExport.OnPanelOpen`, `armed_by = "panel"`). Неудачная попытка взвести таймер в ошибки не идёт (`schedule(…, quiet)`). Строка `[AbsruModel] ready armed_by=…` пишется при взводе, а не при `Start`. До взвода в `probe_model.json` стоит `status = "waiting for timer"`, после — `armed_by`, `armed_at`, `status = "waiting for player"`. Проверка: `VerifyPatch.ps1` — OK (AbsruModelProbe 68/180); моки (а)–(г) без изменений результата (`armed_by=start`); новый мок (д): `Game.NewUIManager = nil` при `Start` → `START true`, 0 тиков, ошибок `timer` нет, модуль не выключен; после возврата менеджера и трёх `OnPanelOpen` — одна строка `ready armed_by=panel`, все стадии `ok`, `status = "done"`, OBJ головы записан.

## После пробы (не в этой задаче)
- Если геометрия читается: полная выгрузка всех мешей персонажа, текстуры PNG конвейером TASK-018 (линейный RT для normal/масок), веса, FBX/GLB-сборка офлайн; затем — превью-актёр гардероба (перебор костюмов без надевания).
- Если не читается: выгрузка «чертежей» (компоненты, скелет, материалы, текстуры) и скриншоты с разных ракурсов для формы.
