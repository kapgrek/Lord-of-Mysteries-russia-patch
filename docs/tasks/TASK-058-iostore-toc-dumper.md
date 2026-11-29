# TASK-058: Снятие IoStore-TOC (.utoc) изнутри игры (Lua/FFI-скан памяти, безопасно)

Дорожная карта: [ROADMAP.md](ROADMAP.md). Родственное: [TASK-057](TASK-057-usmap-dumper.md) (дампер `.usmap` — тот же каркас FFI/скана памяти, переиспользуем), [TASK-056](TASK-056-key-reader.md) (AES-ключ снят), [TASK-050/051](TASK-050-model-probe.md) (ModelProbe — геометрию из рантайма не отдаёт). Внешний контекст: офлайн-пайплайн `D:\gameDev\c7extract` (`STATUS.md`).

Статус: **стратегия Б реализована 2026-11-29, ждёт одного финального прогона в игре (в гардероб).**
Модуль `patch_payload/.../cpdd_runtime_fixes/AbsruTocDump.lua` на каркасе TASK-057 (FFI safe-reads
через `ReadProcessMemory(GetCurrentProcess())`, постраничный скан committed RW PRIVATE/MAPPED-регионов,
бюджет кадра, вывод через `LuaFunctionLibrary.SaveStringContentToFile`); загрузка подключена в
`Init.lua` по флагу `TocDump` (+ `OnPanelOpen`-арминг).

**Калибровочный прогон (2026-11-29) опроверг стратегию А.** В памяти `FIoStoreTocResource` — это НЕ
непрерывный образ файла `.utoc`: 144-байтный заголовок — одна аллокация, а каждая секция (ChunkIds,
OffsetLengths, perfect-hash, CompressionBlocks, Metas, DirectoryIndex) — ОТДЕЛЬНАЯ куча, доступная
через указатель TArray{Data,Num,Max}. Блоб от магии захватывал только Header+ChunkIds (офлайн-сверка
дампа pakchunk0 с эталоном `pakchunk0-Windows.utoc`: прочие секции в блобе НЕ найдены, self-референсов
указателей 0).

Реализована **стратегия Б** (следование по указателям): по магии находим `FIoStoreTocHeader`
(валидация TocHeaderSize=144, CompBlkEntrySize=12, MethodNameLen=32, разумный TocEntryCount), затем в
PRIVATE/MAPPED ищем сам struct по сигнатуре TArray — два подряд TArray с `Num == TocEntryCount`, где
ptr0 указывает на настоящий ChunkIds (байт типа чанка ≤15). Каждую секцию сопоставляем по её `Num`,
копируем буфер по кадрам и пересобираем **байт-точный** `.utoc` в порядке файла. Секция методов
восстанавливается литералом `methodCount × 32` байта `"Oodle"` (из pakchunk0; переопределяется флагом
`TocMethods`). `metaElemSize` = 24 для version ≥ 8 (переопределяется `TocMetaElem`). DirectoryIndex
включается, если найден TArray с `Num == dirIndexSize`; иначе в выходном заголовке зануляется
`DirectoryIndexSize` и снимается флаг `Indexed`, чтобы CUE4Parse монтировал по ChunkId (fallback).

**Указатели чисты** (как FProperty в TASK-057): ACE обфусцирует записи `GUObjectArray`, но обычные
heap-указатели контейнеров читаются штатно — смоук это подтверждает.

**НЕ однократный:** пересканирует при каждом открытии панели/гардероба (`TocRescan`, по умолчанию
вкл.), пока не снят многосекционный (`partitions ≥ 6`) TOC класса pakchunk9999; уже снятые ContainerId
пропускаются. `TocDumpAll` по умолчанию вкл. — снимает каждый новый валидный TOC. `toc_probe.txt`
логирует **все** найденные TOC (валидные + отбракованные с причиной и 64-б контекстом) и разрешённые
указатели секций.

Проверено: оба смоука на LuaJIT зелёные — `M._SmokeHeader` (разбор заголовка, сверка с реальными
фактами pakchunk0: ContainerId `81e4dd3d9595e447`, entry 5050, flags 0x0B, metaElem 24) и
`M._SmokeStruct` (синтетический `FIoStoreTocResource` в памяти ffi → scanStruct+gatherStruct+dumpStep
собирают `.utoc` **байт-в-байт**, 386/386). `VerifyPatch.ps1` зелёный. Версия патча не поднималась,
коммиты локальные (не пушены). Осталось: один заход пользователя — зайти в игру, открыть гардероб,
забрать `<ContainerId>.utoc(.hex)` из `Saved/Mods/logs/toc/`.

## Зачем
Костюмы (детальная геометрия 66 нарядов) лежат в контейнере **pakchunk9999** (IoStore `.ucas`,
на диске ~37 ГБ: `pakchunk9999-Windows.ucas` + `_s1..s18` + `optional` + `ext`). Офлайн-пайплайн
c7extract монтирует IoStore через `.utoc` (оглавление: `ChunkId → смещение/длина` в `.ucas`).

**Офлайн-разведка 2026-11-29 (исчерпана):**
- На диске всего **2** `.utoc`: `global.utoc` (974 б) и `pakchunk0-Windows.utoc` (638 КБ).
  У pakchunk9999 `.utoc` **нет вообще** — NetEase его файлом не кладёт.
- `.ucas` — **штатное UE-AES-шифрование**: наш ключ [TASK-056] расшифровывает первый блок чисто
  (`01 00 00 00 64 3a 00 00 …` — несжатый FIoContainerHeader, не мусор). Значит контейнер стандартный,
  в памяти при монтировании поднимается штатный `FIoStoreTocResource`.
- `pakchunk9999-Windows.upak` (2.5 ГБ) — legacy-pak с **обфусцированным NetEase футером**
  (magic `e1 12 6f 5a`, version `0x8000000C`, IndexOffset/IndexSize зашифрованы) + зашифрованный
  индекс. Держит loose-файлы (luac/json/bnk/wem), мешей нет — тупик, CUE4Parse его не берёт.
- `kscache` (1525 файлов / 16 ГБ) — скачанные куски (85-КБ блобы) + два KMF-манифеста (это
  **download**-манифесты: 330043 записи × 48 б с MD5, НЕ IoStore-TOC). Расшифрованного `.utoc`
  там нет (скан голов на магию `-==-` = 0 попаданий).

Вывод: `.utoc` для pakchunk9999 существует **только в памяти работающей игры**. Единственный
безопасный путь его взять — снять `FIoStoreTocResource` из своего процесса штатным Lua/FFI
(как ключ и usmap), **без инъекций/OpenProcess/отладчиков** (ACE = бан). Игру запускает пользователь.

**Один заход снимает ВСЕ костюмы.** TOC — статическое оглавление контейнера, от надетого костюма
не зависит; дамп TOC один раз даёт офлайн-доступ ко всем 66 нарядам. Это ровно то, что нужно:
не 47 заходов, а один.

## Цель формата: `.utoc` (бинарный LE, читатель — CUE4Parse `FIoStoreTocResource.Read`)
Раскладка файла строго по порядку (всё детерминировано счётчиками из заголовка):
```
1) FIoStoreTocHeader (TocHeaderSize = 0x90 = 144 б):
     TocMagic[16]            = "-==--==--==--==-"
     Version u8              (EIoStoreTocVersion; UE5.7 ≈ 8..9)
     Reserved0 u8, Reserved1 u16
     TocHeaderSize u32       = 144
     TocEntryCount u32
     TocCompressedBlockEntryCount u32
     TocCompressedBlockEntrySize u32   = 12
     CompressionMethodNameCount u32
     CompressionMethodNameLength u32   = 32
     CompressionBlockSize u32
     DirectoryIndexSize u32
     PartitionCount u32                (pakchunk9999: 19 — .ucas + _s1..s18)
     ContainerId u64
     EncryptionKeyGuid FGuid(16)
     ContainerFlags u8  (+Reserved)
     TocChunkPerfectHashSeedsCount u32
     PartitionSize u64
     TocChunksWithoutPerfectHashCount u32
     Reserved…
2) FIoChunkId      ChunkIds[TocEntryCount]            (12 б каждый; последний байт = тип чанка 0..10)
3) FIoOffsetAndLength ChunkOffsetLengths[TocEntryCount] (10 б: 5 offset + 5 length, big-endian-упак.)
4) [ver ≥ PerfectHash] u32 ChunkPerfectHashSeeds[…]; i32 ChunkIndicesWithoutPerfectHash[…]
5) FIoStoreTocCompressedBlockEntry CompressionBlocks[…] (12 б: 5 offset, 3 compSize, 3 uncompSize, 1 method)
6) char CompressionMethodNames[Count * Length]        (строки методов: "", "Oodle", "Zlib"…)
7) [ContainerFlags & Signed] блок сигнатур (хеши) — у нас, вероятно, НЕ signed
8) FIoStoreTocEntryMeta ChunkMetas[TocEntryCount]     (хеш+флаги; размер зависит от Version)
9) DirectoryIndex (DirectoryIndexSize б; ЗАШИФРОВАН AES-ключом, если ContainerFlags & Encrypted)
```
Эталон раскладки/версий — **CUE4Parse `IoStore/FIoStoreTocResource.cs` + `EIoStoreTocVersion`**
(именно он читает результат в c7extract). Писатель должен быть ему симметричен.

## План

### Шаг 1. Флаг и арминг (по образцу TASK-057)
Флаг в `absoluteru_dev.lua`: `TocDump = true` (+ опц. `TocBudgetMs`, `TocDumpAll = true`). Модуль
`AbsruTocDump.lua` в `patch_payload/.../cpdd_runtime_fixes/`, загрузка в `Init.lua` по образцу
`UsmapDump`/`KeyRead`. Арминг — после входа в мир/главное меню (контейнеры pakchunk9999 монтируются
при старте/загрузке; раньше тела персонажа — не нужен, TOC уже в памяти к меню). Всё в `pcall`,
бюджет кадра, вывод через `LuaFunctionLibrary.SaveStringContentToFile`.

### Шаг 2. Найти TOC в памяти — скан магии (переиспользовать каркас TASK-057)
Из `AbsruUsmapDump.lua` берём как есть: `S.rpm`/`S.proc` (`ReadProcessMemory(GetCurrentProcess())`),
`readMem/readPtr/readU32/readU16`, постраничный обход committed **readable+writable** регионов
(`scanNames`/`scanSlots`/`scanObjArray` — там уже есть перечисление регионов и чтение блоками).
- Сканировать PRIVATE+MAPPED RW-регионы на 16-байтную магию `2d 3d 3d 2d 2d 3d 3d 2d 2d 3d 3d 2d 2d 3d 3d 2d`.
- Каждое попадание = кандидат `FIoStoreTocHeader`. Валидация: `TocHeaderSize == 144`,
  `TocEntryCount` в разумных пределах (1..5e6), `CompressionMethodNameLength == 32`,
  `TocCompressedBlockEntrySize == 12`. Прочитать `ContainerId`, `PartitionCount`, `PartitionSize`,
  `DirectoryIndexSize`, `ContainerFlags` — записать в `toc_probe.txt`.
- `TocDumpAll`: снять **каждый** валидный TOC (global, pakchunk0, pakchunk9999, …optional, …ext) —
  офлайн сматчим по `ContainerId`. Это и даёт «всё за один заход».

### Шаг 3. Снять байты TOC — две стратегии (сначала А)
**А. Непрерывный блоб (приоритет, самый надёжный).** UE читает весь `.utoc` в один буфер; если
байты сразу после заголовка выглядят как `ChunkIds` (каждый 12-й байт — тип 0..10) и далее структура
совпадает, значит файл-образ лежит **непрерывно**. Тогда посчитать полный размер `.utoc` по счётчикам
заголовка (все секции 1–9 выше) и выгрузить ровно столько байт от адреса магии = готовый `.utoc`.
Проверку «непрерывности» делает исполнитель на живом процессе (сверить offset секции 5/6 по счётчикам
с реально читаемыми данными).

**Б. Реконструкция из TArray (запас).** Если буфер освобождён и остались раздельные `TArray`
(`FIoStoreTocResource`: указатели на ChunkIds/OffsetLengths/CompressionBlocks/Meta/DirectoryIndex),
пройти по указателям и собрать `.utoc` секциями в нужном порядке. **Риск:** NetEase ACE обфусцирует
указатели (в GUObjectArray raw-скан давал 0 — см. TASK-057). Если и тут указатели закодированы —
сначала снять схему кодирования (как в usmap-калибровке), иначе Б неприменим, остаётся А.

### Шаг 4. Запись
Писать байты в `Saved/Mods/logs/toc/<ContainerId>.utoc` **и** hex-дубль `<ContainerId>.utoc.hex`
(игровой файловый API рвёт на `\0` — hex пересоберём офлайн, как с `C7.usmap.hex`). Плюс `toc_probe.txt`
(все найденные TOC: ContainerId, счётчики, флаги, адрес, вердикт А/Б) и `toc_error.txt`.
Квантовать по кадрам (TocEntryCount большой → секции читать блоками, курсор в `toc_progress.txt`).

### Шаг 5. Офлайн-сборка и проверка (делаю я, не в игре)
1. Пересобрать `.utoc` из `.hex` (если бинарник побит).
2. Положить рядом с `.ucas` под штатным именем партиции (`pakchunk9999-Windows.utoc` рядом с
   `pakchunk9999-Windows.ucas`+`_sN`); сматчить по ContainerId.
3. c7extract: `dotnet C7Extract.dll --paks <dir> list` → костюмные `SK_F_*_Coat_*` должны
   проиндексироваться; затем `export --uef <пути костюмов>` (geometry: `.uemodel`/glTF + текстуры).
4. Готово = меши 66 костюмов экспортируются офлайн → импорт в Blender на скелет 423 кости
   (`_ref\c7_wardrobe\skeleton.json`).

## Ограничения / риски
- **Обфускация указателей NetEase** бьёт по стратегии Б, не по А (А читает только непрерывные байты
  от найденной магии — указатели не нужны). Поэтому приоритет А.
- `DirectoryIndex` зашифрован — для export по путям его надо расшифровать нашим AES-ключом; CUE4Parse
  это делает сам при наличии ключа в профиле (ключ уже прописан, см. STATUS.md). Если индекс не
  расшифруется — грузить по ChunkId напрямую (у c7extract есть обходной путь загрузки).
- Версия TOC UE5.7 — уточнить по `Version` из `toc_probe.txt` и сверить с `EIoStoreTocVersion`
  CUE4Parse 1.2.2; при расхождении поправить офлайн-ридер секции 8 (Meta) / 4 (perfect hash).
- Бинарная запись через игровое API: hex-дубль обязателен.

## Чек-лист для пользователя (ОДИН заход)
1. Игра закрыта → переустановить пакет (менялся Lua):
   `build\Lord-of-Mysteries-Russian-Patch.exe --payload D:\gameDev\AbsoluteRU\patch_payload`.
2. В `…\C7\Saved\Mods\lua\absoluteru_dev.lua`: `TocDump = true` (ModelExport/UsmapDump можно
   выключить).
3. Запустить игру, **дойти до главного меню / войти в мир**, подождать (дамп идёт в фоне по кадрам).
4. Прислать из `…\C7\Saved\Mods\logs\toc\`: `toc_probe.txt` и `toc_progress.txt` **всегда**;
   при успехе — все `<ContainerId>.utoc` и `.utoc.hex`; при ошибке — `toc_error.txt`.

Первый прогон **калибровочный**: по `toc_probe.txt` подтверждаем, что магия найдена, заголовки
валидны и стратегия А «непрерывна». При расхождении правлю смещения/стратегию без пересборки пакета.

## Ожидаемый исход
Файл(ы) `.utoc`, которые c7extract монтирует рядом с `pakchunk9999*.ucas` → офлайн-экспорт всех
66 костюмов (геометрия + текстуры) → Blender. Безопасность — как TASK-056/057: только штатный
Lua/FFI внутри игры, чтение своей памяти, без внешнего доступа; код — отдельный чат исполнения,
в папку игры из репозитория не писать, коммиты локальные (не пушить).
