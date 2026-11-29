# TASK-059 — Снятие RENDER-геометрии костюмов из памяти игры (dev-only)

Этап 20 ROADMAP. Прод-патч не меняется, релиза нет, коммиты локальные.

## Проблема

Геометрия 66 костюмов (меши `SK_*`) недоступна офлайн: меши лежат только в IoStore-контейнере
`pakchunk9999*.ucas` (~35 ГБ), чей `.utoc` NetEase на диск не кладёт (TASK-058 снимает его из памяти,
но это отдельный конвейер). Параллельно **провалился** путь через GeometryScript
(`AbsruModelProbe`, TASK-050/051): `CopyMeshFromSkeletalMesh` читает **исходный** меш
(`FMeshDescription`), который в собранной (shipping) игре вырезан → 0 вершин.

## Идея (новый, ранее не пробованный путь)

Читать **рендер-буфер вершин** (`FSkeletalMeshLODRenderData` — то, что реально рисует GPU и у
скелетных мешей обычно имеет CPU-копию) напрямую из живого `UObject` через ту же FFI/offset-рефлексию,
что `AbsruUsmapDump` (TASK-057). slua отдаёт живой `USkeletalMesh` (компоненты игрока / превью
гардероба), `tostring()` открывает его C++-адрес, дальше идём по сырым указателям кучи. Указатели
чисты: ACE обфусцирует записи `GUObjectArray` (TASK-057), но плоские heap-указатели внутри render
data читаются штатно (как `FProperty`).

## Что реализовано

Dev-модуль `patch_payload/.../cpdd_runtime_fixes/AbsruMeshDump.lua` под флагом `MeshDump = true`
(+ `MeshBudgetMs`, `MeshOnce`, `MeshPreviewClasses`). Каркас TASK-057/058: `ensureSetup`,
`enumScanRegions`, безопасные чтения `ReadProcessMemory(GetCurrentProcess())` (pcall не ловит SEH ⇒
прямого дереференса нет), бюджет кадра, арминг через `NewUIManager.AddTimerWithFunction`, повторный
скан по `OnPanelOpen`.

Цепочка разрешается **самовалидирующимся** сканом (публичных offset'ов UE5.7 нет):

```
USkeletalMesh (адрес из slua)
  -> FSkeletalMeshRenderData*   (heap-указатель в первых ~0x1400 байт меша; принимается, только
                                 если ведёт к валидной геометрии)
    -> LODRenderData (TArray{Data,Num,Max}, Num 1..12) -> element[0]  (TIndirectArray => T*)
      -> FPositionVertexBuffer  (сигнатура: Data(ptr) Data2(ptr) Stride==12 NumVertices)
        -> NumVertices * FVector3f (12 б) = рендер-позиции
```

**Главная проверка:** есть ли у рендер-буфера CPU-копия. Если сигнатура `Stride==12` найдена, но её
`Data` = 0 → позиции только на GPU (CPU-копия вырезана) → честно фиксируется как «GPU-only, нужен
RenderDoc». Если `Data` — живой heap-указатель и вершины читаются конечными, вменяемыми float'ами
(разумный bounding box) → путь работает.

Выход в `Saved/Mods/logs/mesh/`:
- `<MeshName>.obj` — примитивный OBJ, только позиции (`v x y z`), сразу открывается в Blender;
- `<MeshName>.bin` — те же позиции сырыми little-endian `FVector3f`;
- `mesh_probe.txt` — по каждому мешу: адрес-якорь, разрешённые указатели rd/lod/posBuffer,
  `NumVertices`, состояние `Data`/`VertexData` (null?), `Stride`, первые вершины, bounding box;
- `mesh_progress.txt` — счётчик «captured N: <имена>»; `mesh_done.txt` / `mesh_error.txt`.

**Пассивный фон (Этап 2):** модуль не одноразовый. После поднятия мира обходит скелетные компоненты
игрока и превью-актёров по таймеру и на каждом открытии панели/гардероба, дедуп по имени меша
(в сессии `S.seen` + между заходами через `BlueprintPathsLibrary.FileExists` по готовому `.obj`), и
авто-дампит каждый **новый** костюмный меш. Залоченные костюмы снимаются, если гардероб рисует их 3D-
превью (меш грузится в память; снимаем всё отрисованное, не фильтруем по «надето»). `MeshOnce = true`
останавливает после первого.

## Проверка

- Смоук на LuaJIT (OBS, `temp/luacheck/LuaRun.exe`) зелёный: синтетический
  `USkeletalMesh → FSkeletalMeshRenderData → LODRenderData[0] → FPositionVertexBuffer` в памяти ffi,
  `resolveMesh` через реальный `RPM(GetCurrentProcess)` находит rd на +0x100, lod-массив на rd+0x08,
  сигнатуру на lod0+0x30, читает 100 вершин, bbox 21.7, `dataNull=false`. Это доказывает корректность
  pointer-follow + сигнатурного скана; промах в игре = неверное предположение о резидентности данных,
  а не ошибка логики.
- `VerifyPatch.ps1` зелёный (Init.lua 182 локальных верхнего уровня, баланс блоков 0).
- Оба файла компилируются `loadfile` на LuaJIT.

## Что сделать пользователю (первый прогон)

Хот-свап (репо-файлы в папку игры копирует пользователь, AGENTS.md §1):

1. Скопировать из репозитория в `D:\Games\GMZZLauncher\Game\C7\Saved\Mods\lua\mods\cpdd_runtime_fixes\`:
   - `AbsruMeshDump.lua` (новый);
   - `Init.lua` (добавлен блок загрузчика TASK-059 и диспетч `OnPanelOpen`).
2. В `D:\Games\GMZZLauncher\Game\C7\Saved\Mods\lua\absoluteru_dev.lua`: выключить `TocDump = false`,
   добавить `MeshDump = true`.
3. Запустить игру, войти в мир (на игроке должен быть надет костюм), открыть гардероб и пролистать
   несколько костюмов (в т.ч. залоченные — чтобы отрисовались их превью).
4. Прислать из `D:\Games\GMZZLauncher\Game\C7\Saved\Mods\lua\logs\mesh\`: `mesh_probe.txt`,
   `mesh_progress.txt`, любой `mesh_error.txt`, и один `*.obj` (например тело/первый костюм).

Что ожидать в `mesh_probe.txt`:
- `-> CPU copy present; streaming N positions …` + ненулевой bbox → **путь работает**, геометрия
  копится в `.obj`/`.bin`;
- `-> CPU COPY STRIPPED … GPU-only` → рендер-буфер без CPU-копии (нужен RenderDoc);
- `-> … NOT resolved` → не нашлись offset'ы/нерезидентна геометрия (тюним по значениям в `mesh_probe.txt`).

## Техдолг / дальнейшее

- Индексы (`MultiSizeIndexContainer`), тангенты/UV (`StaticMeshVertexBuffer`), веса скина —
  на следующий заход, если позиции читаются; сейчас доказываем, что вершины вообще читаются.
- Нормали/триангуляция и конвертация — офлайн после сбора `.bin`.
