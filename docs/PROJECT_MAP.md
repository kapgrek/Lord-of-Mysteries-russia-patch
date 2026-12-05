# Карта проекта AbsoluteRU (Project & Codebase Map)

Единый навигатор по файловой структуре, компонентам и точкам входа кодовой базы **AbsoluteRU** (Lord of the Mysteries / C7 Russian Localization Patch). Правила работы агента описаны в [AGENTS.md](../AGENTS.md).

---

## 1. Быстрый роутер задач (Quick Routing)

| Задача / Компонент | Где искать (Файлы и папки) | Что там находится |
| :--- | :--- | :--- |
| **Логика перехвата UI, шрифты, хуки строк** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/Init.lua` | Хуки `TranslateDatabaseString`, вычисление FNV-1a хешей, загрузка шардов, автоисправление верстки UMG; размер текста — подгонка замером `runtimeFixes.TextFit` (TASK-011) |
| **Мод-лоадер / перехватчик `package.loaders`** | `patch_payload/Saved/Mods/bootstrap.lua` | Точка входа модов, подмена модулей (`external_searcher`), `merge_overlay`, флаг `DiagnosticsMode` |
| **Нативный загрузчик (Bridge)** | `patch_payload/bridge/LaunchInstance.native-bridge.padded.oodle`<br>`patch_payload/bridge/cache-startup.oodle`<br>`patch_payload/Binaries/Win64/lua/Launch/Base/CPDDTranslation.lua` | 4660-байтный патч-блок для базового `pakchunk0`, 5258-байтный блок для `Saved/kscache/<ver>/pakchunk0` (хотпатч, `supported_game.json → cache_launch`, TASK-032) и скрипт первичной инициализации |
| **Исходные тексты для перевода** | `source/translation_batches/batch_*.json`<br>`source/translation_batches/BATCH_MANIFEST.md` | Батчи строк (`target_ru`, `source_cn`, `ref_en`): `batch_001…027` (основной массив), `batch_028_autochess` (энциклопедия Автошахмат, EN-ключи с приоритетом), `batch_029_cpdd_264`, `batch_030_stringdb_aliases` (алиасы ключей StringDB), `batch_031_autochess_stringdb`, `batch_032_stringdb_ui`, `batch_033_autochess_stringdb_2`, `batch_034_stringdb_s5` (TASK-019: строки, видимые в сессии s5). **Source of Truth** для текстов |
| **Канон терминов и глоссарии** | `source/glossary/*.json`<br>`docs/GLOSSARY.md` | Пути, Последовательности, персонажи, артефакты, географические названия |
| **Компиляция строк в шарды игры** | `tools/ShardCompiler.cs` (+ `.ps1`) | Распределение строк из `batch_*.json` по 1024 шардам `RuntimeTextGemini_*.lua`. `.exe` собирается `tools/BuildTools.ps1` |
| **Пакеты StringDB (быстрый старт, TASK-033)** | `source/stringdb/stringdb_keys.json`<br>`tools/ShardCompiler.cs` (`StringDbPacks`)<br>`Init.lua` (`stringDbPack`) | Ключи cn всех модулей StringDB из игры (`StringDbGaps.ps1 -ImportKeys`) → `StringDbPack<суффикс>.lua` = готовый итог шага 3 `TranslateDatabaseString` (C#-порт `lookupGeminiText` ∘ `lookupGeminiTextFuzzy`), плюс всегда `StringDbPackIndex.lua`. Сверка порта с игрой: `ShardCompiler.exe -CheckResolved reference\stringdb_dump\<билд>\resolved.json` (0 расхождений). После обновления игры — `docs/DIAGNOSTICS.md` |
| **Нарезка чанков и импорт переводов** | `tools/BatchHelper.ps1` | `-Action Export` (чанк в `temp/temp_chunk.json`), `Import` (с автокомпиляцией шардов), `Stats`, `Dashboard`; батч по номеру `-Batch N` или имени `-BatchFile batch_031_….json` |
| **Термины и глоссарий** | `tools/GlossaryCheck.ps1`, `source/glossary/combat_stats.json` | Сверка `target_ru` с боевыми характеристиками: `-Report`, `-FixShort`, `-Export`/`-Import` (чанки для агента `ru-translator`), `-ExportNew -BatchFile` (новые строки, `mode = "new"`, `terms` + `names` из глоссариев), `-Glossary <файл>` (другой глоссарий со схемой `terms`, по умолчанию `combat_stats.json`; `scan_markup: true` — искать внутри `{…}`, TASK-022), `-BuildDoc` (пересборка `docs/GLOSSARY.md`, включая все глоссарии со схемой `terms`); скиллы `/glossary-check`, `/translate-chunk` (сценарий «Новые строки») |
| **Непереведённые строки StringDB** | `tools/StringDbGaps.ps1` | Промахи `src=stringdb` из логов диагностики, сверка побайтно с семантикой ShardCompiler, категории (Автошахматы, UI, навыки…), `-Report`, `-Emit <батч> -Category … [-OnScreen]`, `-EmitData <батч> -Fields …` (китайский из данных KSBC), `-EmitProbe <батч>` (шаблоны карточек Автошахмат из `session.json → probes`, TASK-020), `-EmitList <батч> -ListFile <txt>` (строки списком: `WidgetText`, английские алиасы Blueprint, TASK-022), `-Aliases <батч>` |
| **Валидация тегов и плейсхолдеров** | `tools/VerifyBatch.ps1`<br>`tools/VerifyPatch.ps1` | Теги `<Highlight>`, `%s`, `%d`, `{0}`, макросы `{*d,…}`, `{{player.name}}` (ERR), числа и хвосты `b` (WARN), `WARN en_target` — английский в `target_ru` (≥ 6 латинских слов, при китайском `source_cn` ≥ 3, и больше 2× кириллических; отладочные `source_cn` пропускаются, TASK-023), `WARN en_plural` — «русское слово + s»; синтаксис Lua |
| **Базы данных Excel (диалоги, квесты)** | `patch_payload/Saved/Mods/lua/cpdd_translation/Data/Excel/LanguageData/` | 38 таблиц строк **в байткоде LuaJIT** (`1B 4C 4A`), несмотря на расширение `.lua`. В `.gitattributes` помечены как `binary` |
| **Текстуры и виджеты IoStore** | `patch_payload/Saved/Mods/BakedText/blocks.bin`<br>`patch_payload/Saved/Mods/BakedText/manifest.json`<br>`tools/BakedTextManager.ps1` | 39 МБ пропатченных блоков для `.ucas` файлов контейнеров UE5 |
| **Движок и графический инсталлятор** | `installer/Program.cs`<br>`installer/PatcherBackend.cs`<br>`installer/InstallerCore.cs`<br>`installer/GameOptions.cs`<br>`installer/PayloadSource.cs`<br>`installer/LogCollector.cs`<br>`installer/InstallerLog.cs`<br>`installer/KsLocalCache.cs`<br>`installer/AppInfo.cs`<br>`installer/supported_game.json` | `Program.cs`: `Main`, CLI, `--payload`. `PatcherBackend.cs`: поиск папки игры (диски × пути CPDD, реестр, последняя папка в `%LOCALAPPDATA%\LotmRussianPatch\settings.json`), статус, установка/удаление, запуск Combat Meter. `InstallerCore.cs`: проверка версии игры (sha256 всего `pakchunk0`), блок моста, бэкап в `Saved/RussianPatchBackups/`, установка и удаление только своих файлов (`installed_files.json`), BakedText; `.disabled` после старого переключения RU↔EN чинится установкой. `GameOptions.cs`: `cpdd_patcher_settings.lua` в формате CPDD, блок Visual Clarity в `Engine.ini`. `PayloadSource.cs`: `--payload` → zip рядом с exe (точное имя) → релиз GitHub (sha256 по `release.json`) → проверенный кеш. `LogCollector.cs`: кнопка «Отправить логи» — 3 последних `Saved\Logs\C7*.log` и `info.txt` (версии, `AssetsVersion.txt`, `InspectPak`/`InspectCache`, папки хотпатчей `kscache`, sha манифестов) в `AbsoluteRU_logs` рядом с exe (иначе на Рабочем столе), адресат — `telegram_dm` (t.me/KapGrek). `InstallerLog.cs`: журнал окна и CLI в `%LOCALAPPDATA%\AbsoluteRU\installer.log` (ротация в `installer.old.log` после 1 МБ, см. `docs/DIAGNOSTICS.md` → «Журнал установщика»). `KsLocalCache.cs`: индекс `Saved/kscache/local.cache` — какие копии блока в паке кеша живые (TASK-038) и поиск записи блока по префиксу ключа `cache_launch.entry_id` (TASK-039, блок может лежать в старой папке после инкрементального хотпатча). `AppInfo.cs`: версия и репозиторий |
| **Самообновление установщика** | `installer/SelfUpdate.cs`<br>`installer/PayloadSource.cs` (`ReleaseManifest.Patcher*`)<br>`installer/Ui/MainWindow.cs` (`SelfUpdateAsync`) | TASK-040. Окно при старте сравнивает последний релиз с `AppInfo.Version`; если он новее — качает exe релиза в `<exe>.new`, сверяет размер и SHA-256 с `release.json → patcher_asset`, переименовывает запущенный exe в `.old`, ставит новый на место и перезапускается с `--updated-from <ver>` (первая строка журнала «Установщик обновлён: …»). Папка exe недоступна для записи → `%LOCALAPPDATA%\LotmRussianPatch\installer\`. Не работает при `--payload`, `--no-self-update`, `LOTM_PATCH_REPO`, в CLI и повторно после `--updated-from` (защита от цикла). `.old`/`.new` удаляются при следующем запуске. Ручной откат: удалить exe и переименовать `<exe>.old` обратно (пока новый exe не запускался второй раз) |
| **Окно установщика (WPF)** | `installer/Ui/*.xaml`, `installer/Ui/*.cs`<br>`installer/links.json`<br>`installer/HowToPlay.md`, `installer/howto/*.png` | XAML без `x:Class`, встраивается ресурсом и грузится `XamlReader` (сборка `csc`, без .NET SDK); события подключаются в `MainWindow.cs` по `ElementNames`. `Theme.xaml` — общая тёмная тема, `UiKit.cs` — диалоги и тёмный заголовок, `FolderPicker.cs` — `IFileOpenDialog`. Ссылки соцсетей — `links.json` (только https на t.me, boosty.to, discord.gg, github.com). «Как играть» — `HowToPlay.md` → `FlowDocument` |
| **Тесты установщика** | `tools/InstallerCoreTests.cs` | Сценарии `InstallerCore`, `GameOptions`, `PayloadSource`, разметки окон, `links.json` и `HowToPlay.md` на поддельных pak из случайных байт в `temp/installer-tests/` (включая поддельный `Saved/kscache`: установка, удаление, неизвестный манифест, два совпадения, откат, мёртвые/живые копии по `local.cache`, инкрементальный хотпатч и `entry_id`, формат 2), самообновление (`IsNewer`, чужой SHA-256, подмена, запасная папка, очистка `.old`); `--check-payload <dir>` проверяет распакованный zip данных, `--probe-cache <dir>` — `InspectCache` на копии реальной папки в `temp/` |
| **Синхронизация с CPDD** | `tools/SyncCpdd.ps1`<br>`vendor/cpdd/` | Скачать релиз CPDD → сравнить с базой (`vendor/cpdd/BASE.json`) и `patch_payload/` → отчёт `reference/cpdd/<tag>/SYNC_REPORT.md` → `-Apply` выбранных компонентов (verbatim, 3-way merge `Init.lua`/`bootstrap.lua`, `state.json`, новые строки шардов в батч, `supported_game.json` с `cache_launch`, `bridge/cache-startup.oodle`, байткод-компаньоны `*.lua.compat.luac` только для файлов, равных CPDD-шным, реестр `vendor/cpdd/companions.json`). База задаётся по компонентам: `BASE.json → component_bases` держит ключи, оставшиеся на старом релизе (сейчас `Init.lua`, шарды и BakedText на v2.6.4) |
| **Английский ориентир (squid 2.8.x)** | `tools/RefEnSync.ps1`<br>`tools/lib/EnglishRef.ps1`<br>`tools/NameVariants.ps1` | Lani27 закончился на 2.7.6; продолжение mystery-squid распаковано в `reference/cpdd-english/squid-v2.8.4/`. `RefEnSync` подбирает EN для `source_cn` (точный ключ, нормализованный ExtraText/LetterText, NumberText с числами, многострочная запись построчно) и проверяет теги и плейсхолдеры. **`ref_en` — ключ EN→RU в шардах** (`ShardCompiler.cs`), поэтому непустые `ref_en` без `-AllowReplace` не заменяются. Отчёты в `reference/` |
| **Сборка и публикация релиза** | `tools/PackageRelease.ps1`<br>`installer/build_installer.ps1`<br>`tools/BuildTools.ps1` | Установщик, `lom-russian-patch-data.zip` (+ `supported_game.json`, `owned_files.json` в корне zip), `release.json` (+ `min_installer_version`, `supported_base_paks`, `base_launch_block`, `owned_files`; без `supported_game.json` формата 2 сборка падает) и bundle в `build/`. `-DataOnly -BuildDir temp\x` собирает только zip данных. С `-Publish`: черновик → загрузка assets (`--clobber`, повторяемо) → публикация как latest; `-WhatIfPublish` только печатает поиск релиза (через `gh api`, с черновиками) и команды `gh` |
| **Диагностика для разработки** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruDiagnostics.lua`<br>`tools/CollectDiagLogs.ps1`<br>`docs/DIAGNOSTICS.md` | Модуль сбора (хуки, непереведённое, переполнение, шрифты, текстуры); включается только файлом `Saved/Mods/lua/absoluteru_dev.lua` в игре. `CollectDiagLogs` копирует логи ИЗ игры в `reference/logs/<дата>/` и строит отчёты в `report/` |
| **Выгрузка ассетов «Божий путь» (TASK-018)** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruAssetExport.lua`<br>`tools/GodWayExport.ps1`<br>`docs/DIAGNOSTICS.md` (раздел AssetExport) | Dev-only (флаг `AssetExport` в `absoluteru_dev.lua`): пробы (`Probe = true` / `"retainer"`) и полная выгрузка текстур, атласов, материалов, раскладки, дорожки и кадров RetainerBox из памяти игры. `GodWayExport.ps1` копирует ИЗ игры в `reference/godway_export/raw/`, режет спрайты, пишет `manifest.json` и `summary.md` |
| **Проба моделей персонажа и костюмов, текстуры костюма, костюмы гардероба (TASK-050–054)** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruModelProbe.lua`<br>`patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruExportUtil.lua`<br>`tools/ModelExport.ps1`<br>`docs/DIAGNOSTICS.md` (раздел ModelExport) | Dev-only (флаг `ModelExport` в `absoluteru_dev.lua`): актёр игрока, компоненты модульного костюма (меш, ведущий компонент, материалы по цепочке MID → MIC → Material, морфы), скелет и проба копирования геометрии GeometryScript → OBJ; при `Textures = true` — PNG всех текстур материалов, `textures.json`, `materials_index.json`. `AbsruExportUtil.lua` — общие хелперы выгрузок (`get`, `callMethod`, `describe`, `materialParams`…) и RT-конвейер «текстура → PNG» (`createTarget`, `canvasCopy`, `exportTarget`, `readPixels`, `prepareMips`), их использует и `AbsruAssetExport.lua`. `ModelExport.ps1` копирует ИЗ игры в `reference/model_export/raw/<дата>/` и пишет `probe_summary.md`; без `-ProbeOnly` собирает `reference/model_export/<меш>/` (текстуры по компонентам, README); `-FromRaw` — пересборка без игры. При `Wardrobe = true` вместо разовой пробы — скан открытой панели `Fashion_Main_Panel`: каждый новый показанный костюм (подпись мешей и MI) выгружается в `logs/model/wardrobe/<костюм>/`, общие текстуры — один раз за сессию; `ModelExport.ps1 -Wardrobe` собирает `reference/model_export/wardrobe/<костюм>/`, `index.md` и реестр `costumes.json`. TASK-053: гардероб открывает только корень панели, закрывает `Close`/`Destroy` корня (`M.OnPanelClose` из обёртки `UIComponent` в `Init.lua`), актёр — слот превью `PreviewClasses` (`BP_LocalCharacter_C`), NPC не захватываются. TASK-054: реестр хранит `incomplete`, неполный костюм пересобирается из новой raw-копии, NPC переносятся в `wardrobe/_npc_<raw>/` |
| **FFI-проба доступа к своей памяти (TASK-055)** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruKeyProbe.lua`<br>`docs/DIAGNOSTICS.md` (раздел KeyProbe) | Dev-only (флаг `KeyProbe = true` в `absoluteru_dev.lua`): проба возможностей на пути к AES-ключу контейнеров — пишет в C7.log строки `[AbsruKey]`: есть ли LuaJIT `ffi`, читается ли своя память (`MZ` по базе модуля), работает ли системный AES (`bcrypt`, нулевой блок), объём своих коммитнутых регионов (`VirtualQuery`). **Только проба**: ключ не ищется, память не дампится, ничего не расшифровывается. Ключ-ридер — отдельная задача (TASK-056) |
| **Ридер главного AES-ключа контейнеров (TASK-056)** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruKeyRead.lua`<br>`docs/DIAGNOSTICS.md` (раздел KeyRead) | Dev-only (флаг `KeyRead = true` в `absoluteru_dev.lua`, + `KeyReadStride` 16, `KeyReadBudgetMs` 10): сканирует свою память по кадрам и опознаёт 32-байтовый ключ оракулом `AES-256-ECB(кандидат, 16 нулей)` через `bcrypt` (отпечаток из `docs/TEXTURE_GUIDE.md`), `OpenAlgorithmProvider` один раз на скан; регионы PRIVATE RW → IMAGE → MAPPED; вывод в `Saved/Mods/logs/key/` — `key_found.txt` (ключ hex, адрес, регион), возобновляемый `key_scan_progress.txt`, `key_scan_done.txt`, `key_scan_error.txt`. **Безопасное чтение** (фикс краша первого прогона): регионы копируются постранично через `ReadProcessMemory(GetCurrentProcess())` (на недоступной странице FALSE, не access violation — `pcall` не ловит SEH), оракул читает только копию. Всё в `pcall`, жёсткий бюджет кадра, не зависит от `Log`/UI (файловый вывод, арминг собственным таймером как у ModelProbe). Продолжение зелёной пробы TASK-055 |
| **Дополнительные моды (DPS Meter, Чат, DLSS 5)** | `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/DesktopChat.lua`<br>`patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/Dlss5.lua`<br>`patch_payload/Saved/Mods/ExternalDpsMeter/` | Мод чата для ПК, разблокировка DLSS 5 (CPDD 2.7.6, `Dlss5Unlock`, по умолчанию выкл., лог `[LOMDlss5]`) и автономный счетчик урона |
| **Правила и защита ИИ-агента** | `AGENTS.md`<br>`.claude/settings.json`<br>`.claude/hooks/` | Регламент; permissions; хук-сторож папки игры и Stop-хук перекомпиляции шардов |
| **Задачи и уроки** | `docs/tasks/TASK-xxx.md`<br>`docs/LESSONS.md` | Планы из аналитического чата; разбор прошлых инцидентов |
| **Временные файлы агента (Scratch)** | `temp/` | Промежуточные файлы и одноразовые скрипты (пользователь может очистить) |
| **Внешние справочные материалы** | `reference/` | Английский патч CPDD, выгрузки из игры (не в git, не очищается) |

---

## 2. Иерархическое дерево репозитория

```
AbsoluteRU/
├── AGENTS.md                  # Правила для ИИ-агентов (~40 строк)
├── README.md                  # Общее описание проекта и инструкция для пользователей
├── .gitattributes             # eol=lf для .lua/.json; байткод cpdd_translation — binary
├── .gitignore                 # build/, *.exe, temp/*, reference/
├── .ignore                    # Исключения для поиска (шарды, BakedText, temp, reference, build)
├── .claude/
│   ├── settings.json          # permissions (allow/deny) и хуки
│   └── hooks/
│       ├── guard-game.ps1     # PreToolUse: блок изменений папки игры, запуска установщика/игры, force-push
│       └── recompile-shards.ps1 # Stop: ShardCompiler + VerifyBatch для изменённых батчей
│
├── docs/                      # Документация проекта
│   ├── PROJECT_MAP.md         # [ЭТОТ ФАЙЛ] Полная карта репозитория и правила поиска
│   ├── LESSONS.md             # Уроки прошлых инцидентов (ложные фиксы, хуки классов, кэши, CRLF)
│   ├── DIAGNOSTICS.md         # Диагностика для разработки: файл флагов, что собирается, форматы, чек-лист
│   ├── tasks/                 # TASK-xxx.md из аналитических чатов (шаблон в tasks/README.md)
│   ├── ARCHITECTURE.md        # Архитектурный отчет: мост, хуки package.loaders, LRU-кэш
│   ├── GLOSSARY.md            # Каноничный глоссарий терминов, Путей и Последовательностей
│   ├── TRANSLATION_GUIDE.md   # Руководство по форматированию, UMG-тегам, плейсхолдерам и чанкам для ИИ
│   ├── AI_TRANSLATOR_PROMPT.md# Оптимальный системный промпт для переводчика
│   ├── DESIGN_NOTES.md        # Заметки по реверс-инжинирингу и бэклог задач
│   └── TEXTURE_GUIDE.md       # Инструкция по замене текстур и шрифтов
│
├── source/                    # Исходные материалы перевода (Source of Truth)
│   ├── glossary/              # Машиночитаемые JSON-глоссарии
│   │   ├── pathways_and_sequences.json # 22 Пути и все 220 Последовательностей
│   │   ├── characters_and_factions.json # Имена, фракции, божества
│   │   ├── locations_and_geography.json # Города, страны, континенты
│   │   └── terms_and_items.json         # Артефакты, ритуалы, системные термины
│   ├── stringdb/
│   │   └── stringdb_keys.json # Ключи cn модулей StringDB текущего билда (StringDbGaps -ImportKeys; коммитится; из него ShardCompiler строит пакеты)
│   └── translation_batches/   # batch_001.json ... batch_027.json, batch_028_autochess.json ... batch_037_stringdb_s5_p5.json, batch_038_s5_t023.json (TASK-023 пачка 1), batch_039_retranslate_en.json (бывшие «английские» target_ru, TASK-023 пачка 2), batch_040_retranslate_en2.json (короткие «английские» и en_plural, TASK-023 пачка 3), batch_041_t024.json (TASK-024 пачка 1: EmitList + EmitData s3), batch_042_t025.json (TASK-025: совет Автошахмат на экране загрузки, EmitList)
│       └── BATCH_MANIFEST.md  # Манифест прогресса по всем батчам
│
├── patch_payload/             # Полезная нагрузка патча, внедряемая в клиент игры
│   ├── bridge/
│   │   ├── LaunchInstance.native-bridge.padded.oodle # 4660-байтный патч для pakchunk0
│   │   └── cache-startup.oodle # 5258-байтный мост для pakchunk0 в Saved/kscache/<ver>/
│   ├── Binaries/Win64/lua/Launch/Base/
│   │   └── CPDDTranslation.lua # Стартовый шлюз входа в Mods/bootstrap.lua
│   └── Saved/Mods/            # Основной каталог модификаций
│       ├── bootstrap.lua      # Мод-лоадер (хук package.loaders, merge_overlay, DiagnosticsMode)
│       ├── manifest.lua       # Список активных модов
│       ├── translation-overrides.lua # Ручные оверрайды единичных строк
│       ├── BakedText/         # Блочный патч контейнеров IoStore (.ucas)
│       │   ├── blocks.bin     # Бинарные пропатченные блоки (39 МБ)
│       │   └── manifest.json  # Таблица смещений и контрольных сумм
│       ├── ExternalDpsMeter/  # Мод боевого лога и счетчика урона (сторонний .exe — единственный бинарник в git)
│       └── lua/
│           ├── cpdd_translation/ # Базы данных строк (Overlay) — 46 файлов байткода LuaJIT
│           │   ├── Data/Excel/LanguageData/ # 38 файлов StringDB_CN_Data_*.lua
│           │   ├── Data/Config/             # Константы и конфигурации
│           │   └── Framework/, Gameplay/, Launch/, Shared/
│           └── mods/
│               └── cpdd_runtime_fixes/      # Рантайм-мод локализации
│                   ├── Init.lua             # Ядро перехвата строк и UI Repair
│                   ├── AbsruDiagnostics.lua # Диагностика для разработки (только при Saved/Mods/lua/absoluteru_dev.lua)
│                   ├── AbsruAssetExport.lua # Выгрузка «Божьего пути» (dev-флаг AssetExport, TASK-018)
│                   ├── AbsruModelProbe.lua  # Проба моделей и текстуры костюма (dev-флаг ModelExport, TASK-050/051/052)
│                   ├── AbsruExportUtil.lua  # Общие хелперы dev-выгрузок и RT-конвейер (TASK-050/051)
│                   ├── AbsruKeyProbe.lua    # FFI-проба доступа к своей памяти (dev-флаг KeyProbe, TASK-055)
│                   ├── AbsruKeyRead.lua     # Ридер AES-ключа контейнеров (dev-флаг KeyRead, TASK-056)
│                   ├── AbsruUsmapDump.lua   # Генератор .usmap из UObject-рефлексии (dev-флаг UsmapDump, TASK-057)
│                   ├── DesktopChat.lua      # Адаптация окна чата для ПК
│                   ├── Dlss5.lua            # Разблокировка DLSS 5 (Dlss5Unlock, TASK-049)
│                   ├── DpsMeter.lua         # Встроенный счетчик урона
│                   ├── DpsTelemetry.lua     # Телеметрия боя
│                   ├── EngineIniBridge.lua  # Мост параметров движка
│                   ├── ServerScheduleFix.lua# Коррекция серверных таймеров
│                   ├── WidgetNameIndex.lua  # Индекс виджетов интерфейса
│                   ├── RuntimeTextGemini_000.lua ... _3ff.lua # [1024 ШАРДА] (Генерируются!)
│                   ├── StringDbPack*.lua    # Пакеты StringDB по модулям + StringDbPackIndex.lua (Генерируются ShardCompiler, TASK-033)
│                   └── LanguageSourceIndex_00.lua ... _ff.lua  # [256 ИНДЕКСОВ] (Генерируются!)
│
├── tools/                     # Утилиты автоматизации (*.exe не в git — собирает BuildTools.ps1)
│   ├── BuildTools.ps1         # Сборка всех tools/*.exe из .cs (csc .NET 4)
│   ├── BatchHelper.ps1        # Экспорт чанков в temp/, импорт переводов, статистика
│   ├── ShardCompiler.cs/.ps1  # Компилятор батчей в 1024 шарда RuntimeText и пакеты StringDbPack*.lua (-CheckResolved <resolved.json>)
│   ├── VerifyBatch.ps1        # Валидатор плейсхолдеров и тегов в батчах
│   ├── VerifyPatch.ps1        # Полная проверка синтаксиса и целостности патча (мосты, компаньоны *.compat.luac, Init.lua + AbsruDiagnostics.lua)
│   ├── CollectDiagLogs.ps1    # Логи диагностики ИЗ игры -> reference/logs/<дата>/, отчёты в report/
│   ├── ModelExport.ps1        # Модели/текстуры ИЗ игры -> reference/model_export/raw/<дата>/, <меш>/README.md, -Wardrobe (TASK-050/051/052)
│   ├── GlossaryCheck.ps1      # Сверка перевода с глоссарием: -Report/-FixShort/-Export/-ExportNew/-Import/-BuildDoc [-Glossary]
│   ├── StringDbGaps.ps1       # Промахи StringDB из логов диагностики -> категории, -Report, -Emit [-OnScreen]/-EmitData/-EmitProbe/-EmitList/-Aliases в батч; -ImportKeys (выгрузка StringDbDump -> source/stringdb/stringdb_keys.json)
│   ├── StringDbOffline.ps1    # TASK-060: StringDB из паков (LuaJIT .luac) -> reference/stringdb_offline/<билд>/stringdb.json (-Extract); сверка с батчами -> groups/*.json + summary.json
│   ├── BakedTextManager.ps1   # Управление блоками BakedText для IoStore
│   ├── AutoTranslate.ps1      # Машинный перевод батчей (Google Translate / DeepL Free API)
│   ├── FixCapitalization.cs/.ps1 # Исправление регистра первой буквы
│   ├── MergeOldTranslation.cs/.ps1 # Слияние старых переводов
│   ├── MergeTranslated.cs     # Слияние переведенных чанков
│   ├── SyncCpdd.ps1           # Сверка с релизом CPDD: отчёт и применение компонентов (удалённое upstream — только с -AllowRemoval)
│   ├── RefEnSync.ps1          # TASK-062: ref_en из словарей squid 2.8.4; -Apply заполняет только пустые (ref_en — ключ EN->RU в шардах)
│   ├── NameVariants.ps1       # TASK-062: отчёт о вариантах имён в target_ru против Citrus Team и канона TASK-036
│   ├── lib/EnglishRef.ps1     # Разбор словарей squid (Lua), подбор EN по правилам a–d (RefEnSync, KsbcTextAudit -Emit)
│   ├── InstallerCoreTests.cs  # Тесты InstallerCore на поддельных папках игры в temp/
│   ├── LuaDataCheck.cs        # Офлайн-сверка парсера данных Init.lua (parseDataLiteral) с семантикой Lua 5.1 на всех шардах, индексах и пакетах StringDB
│   └── PackageRelease.ps1     # Сборка релиза в build/ (+ -Publish в GitHub Release, -DataOnly)
│
├── installer/                 # Исходный код автономного установщика (*.exe не в git)
│   ├── Program.cs             # Main, CLI, --payload; окно — Ui/MainWindow
│   ├── PatcherBackend.cs      # Поиск папки игры, статус, установка/удаление, Combat Meter
│   ├── InstallerCore.cs       # Установка/обновление/удаление для папки игры
│   ├── GameOptions.cs         # cpdd_patcher_settings.lua и блок Visual Clarity в Engine.ini
│   ├── PayloadSource.cs       # Откуда пакет: --payload, zip рядом с exe, GitHub, кеш
│   ├── LogCollector.cs        # «Отправить логи»: C7*.log + info.txt + cache-block-*.bin в AbsoluteRU_logs и AbsoluteRU_logs.zip рядом с exe
│   ├── InstallerLog.cs        # Журнал установщика: %LOCALAPPDATA%\AbsoluteRU\installer.log
│   ├── KsLocalCache.cs        # Разбор Saved/kscache/local.cache: живые куски пака кеша
│   ├── SelfUpdate.cs          # Самообновление exe до последнего релиза (patcher_asset из release.json)
│   ├── AppInfo.cs             # Версия и репозиторий
│   ├── Ui/                    # WPF: Theme.xaml, MainWindow, HowToPlayWindow, FolderPicker, UiKit, Links
│   ├── links.json             # Ссылки на соцсети (встраивается в exe)
│   ├── HowToPlay.md, howto/   # Текст и картинки окна «Как играть» (встраиваются в exe)
│   ├── supported_game.json    # Поддерживаемая сборка игры (генерирует SyncCpdd, встраивается в exe и кладётся в zip)
│   ├── build_installer.ps1    # Сборка EXE (csc + WPF, XAML/тексты как ресурсы; по умолчанию в build/)
│   └── AssemblyInfo.cs, app.ico, app.manifest
│
├── vendor/cpdd/               # Нетронутая база CPDD для 3-way merge (BASE.json с component_bases, <tag>/Init.lua, bootstrap.lua, state.json, release.json; companions.json — sha .lua для скопированных компаньонов)
│
├── build/                     # [не в git] Результаты PackageRelease: exe, payload zip, release.json, bundle
├── reference/                 # [не в git, не очищается] Внешние материалы
│   ├── cpdd/<tag>/            # Релизы CPDD для SyncCpdd (release.json, zip, unpacked/, SYNC_REPORT.md)
│   ├── cpdd-english/          # Английский патч CPDD 2.6.1 (exe и распакованный eng_stable/)
│   ├── logs/<yyyy-MM-dd_HHmm>/ # Копии логов диагностики из игры (CollectDiagLogs) + report/; logs/aggregate/ — сводный отчёт
│   └── tools/                 # Разовые утилиты для работы с reference (DumpEnglishStrings)
└── temp/                      # [не в git] Временная папка (Scratch). Безопасна для очистки!
```

---

## 3. Правила эффективного поиска для ИИ-агента

### Главная проблема: «Шардовый потоп» (Shard Flooding)
В каталоге `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/` лежат **1 280 автоматически генерируемых файлов**: 1024 шарда `RuntimeTextGemini_*.lua` и 256 индексов `LanguageSourceIndex_*.lua`. Поиск без фильтра забивает выдачу шардами, и нужные исходные файлы в неё не попадают.

### Исключения
Файл `.ignore` в корне уже исключает шарды, `BakedText/`, `temp/`, `reference/` и `build/` для инструментов на базе ripgrep (Grep/Glob в Claude Code). Если инструмент `.ignore` не учитывает, исключения нужно указать явно:

```json
"Excludes": [
  "**/RuntimeTextGemini_*",
  "**/StringDbPack*",
  "**/LanguageSourceIndex_*",
  "**/BakedText/**",
  "temp/**",
  "reference/**",
  "build/**",
  ".git/**"
]
```

### Таргетированный поиск по компонентам
1. **Логика хуков UI и рантайма:** искать только в `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/Init.lua` или `patch_payload/Saved/Mods/bootstrap.lua`.
2. **Строка перевода:** искать в батчах `source/translation_batches/`, а не в шардах `RuntimeTextGemini_*.lua`.
3. **Инструмент или утилита:** ограничивать поиск папкой `tools/`.
4. **Код установщика:** ограничивать поиск папкой `installer/`.
5. **Термины и имена персонажей:** смотреть `source/glossary/` или `docs/GLOSSARY.md`.
6. **Таблицы `cpdd_translation/`:** это байткод, текстовый поиск по ним бесполезен. Для исходного английского текста смотреть `reference/cpdd-english/`.
