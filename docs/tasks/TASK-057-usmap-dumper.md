# TASK-057: Генерация .usmap изнутри игры (Lua/FFI-рефлексия, безопасно)

Дорожная карта: [ROADMAP.md](ROADMAP.md). Родственное: [TASK-056](TASK-056-key-reader.md) (чтение AES-ключа изнутри игры — исполнено, ключ извлечён), [TASK-055](TASK-055-key-ffi-probe.md) (проба FFI). Внешний контекст: офлайн-пайплайн `D:\gameDev\c7extract` (см. `D:\gameDev\c7extract\STATUS.md`).

Статус: **исполнено 2026-11-28; ждёт первого (калибровочного) прогона в игре.** Модуль `patch_payload/Saved/Mods/lua/mods/cpdd_runtime_fixes/AbsruUsmapDump.lua` (флаг `UsmapDump`, грузится в `Init.lua`), `VerifyPatch.ps1` зелёный, оба Lua-файла компилируются на LuaJIT, смоук сериализатора (`M._SmokeSerialize`) на LuaJIT даёт корректный `.usmap` v4 (round-trip имён/энумов/структур/вложенных типов, симметрично `UsmapParser` CUE4Parse). Документы (`DIAGNOSTICS.md`, `ROADMAP.md`, `PROJECT_MAP.md`) обновлены. Версия патча не поднята, коммиты локальные (не пушить). Реальная проверка — офлайн в `c7extract` после прогона пользователем в игре (чек-лист ниже). Первый прогон калибровочный: смещения UE5.7 и опознание `GNames`/`GUObjectArray` подтверждаются только на живом процессе; при расхождении корректировать `UsmapOffsets` по `usmap_probe.txt` (как цикл TASK-055→056).

Реализация против исходного наброска: формат — **версия 4 (ExplicitEnumValues)**, а не 0; длина имени — `u16` (LongFName), а не `u8`; у энума число значений — `u16`, значение — `u64`; `superIdx`/типовые ссылки — индексы в пул имён (`u32`, `0xFFFFFFFF` = нет). Сверено по читателю CUE4Parse 1.2.2 (`MappingsProvider/Usmap/UsmapParser.cs`, `EPropertyType.cs`), который и есть потребитель в `c7extract`.

## Зачем
Офлайн-извлечение мешей/текстур LOTM (C7) доведено до единственного блокера: игра кукается с
**unversioned properties** (UE5.7), поэтому CUE4Parse не может разобрать свойства без файла
маппингов `.usmap`. Публичного usmap нет, в игре его нет, генератора в CUE4Parse нет.
Стандартная генерация (Dumper-7/UE4SS) требует **инъекции в процесс = риск бана ACE — запрещено**.
Единственный безопасный путь — собрать usmap **изнутри штатного Lua-рантайма игры** (slua-unreal,
LuaJIT), обходя UObject-рефлексию движка так же, как это делает Dumper-7, но без внешнего доступа.

Безопасность — как в TASK-055/056: только `require('ffi')`/штатный Lua внутри самой игры, никаких
внешних процессов, отладчиков, OpenProcess, Cheat Engine. Игру запускает пользователь. В папку игры
из репозитория не писать. Всё в `pcall`, бюджет кадра, файловый вывод (логгер на верхнем уровне
`Init.lua` ещё не поднят — писать через `LuaFunctionLibrary.SaveStringContentToFile`).

## Формат .usmap (целевой)
Бинарный, little-endian. Структура (версия Usmap **0**, со сжатием None):
```
magic   u16 = 0x30C4
version u8  = 0 (Initial)   // при необходимости поднять
compression u8 = 0 (None)
compSize u32, decompSize u32   // при None равны размеру полезной нагрузки
--- payload: ---
NameCount u32, затем NameCount раз: u8 len + bytes (UTF-8)   // пул имён
EnumCount u32, затем на каждый enum: nameIdx u32, u8 valueCount, на каждое: u8 len + name... (или индексы в пул)
StructCount u32, затем на каждый struct:
    nameIdx u32
    superIdx u32 (0xFFFFFFFF если нет)
    u16 propCount (с учётом наследования? нет — только собственные)
    u16 serializablePropCount
    на каждое свойство: u16 schemaIdx, u8 arrayDim, nameIdx u32, u8 propType (+вложенные типы для Array/Map/Struct/Enum)
```
Точную раскладку свести по эталону: исходники **UnrealMappingsDumper** (mcbabel) и чтение usmap в
CUE4Parse (`CUE4Parse/FileProvider/.../Usmap*`, `UsmapParser`/`UsmapProperties`) — читатель и писатель
должны быть симметричны. Проверять итог загрузкой в c7extract (см. ниже).

## План
### Шаг 1. Флаг и арминг (по образцу TASK-056)
Флаг в `absoluteru_dev.lua`: `UsmapDump = true`. Загрузка в `Init.lua` по образцу `KeyRead` (без
зависимости от `Log`). Модуль `AbsruUsmapDump.lua` в `patch_payload/.../cpdd_runtime_fixes/`. Арминг —
через таймер/первый тик, когда движок и UObject-мир подняты (в отличие от ключа, рефлексия требует
живого `GUObjectArray`/реестра классов — ориентироваться на момент после входа в мир/главное меню).

### Шаг 2. Обход рефлексии через Lua
slua-unreal даёт доступ к UClass/UStruct/UEnum/UProperty. Способы (выбрать рабочий изнутри):
- через `import('ClassName')` / глобальный реестр классов slua; или
- через `StaticFindObject`/`UClass.Load`; или
- обойти `GUObjectArray` по FFI и для каждого `UStruct` прочитать `ChildProperties`/`Children`,
  `SuperStruct`, `PropertiesSize`; для каждого `FProperty` — `Class` (тип), `ArrayDim`, `Offset`,
  `ElementSize`, имя; для контейнеров (Array/Map/Set/Struct/Enum/Object/SoftObject/Byte(enum)) —
  вложенные типы. Имена — через `FName` -> строку (есть в slua).
Собрать: все UStruct (классы и структуры), их суперкласс, собственные свойства с типами; все UEnum
с именами значений. ВАЖНО: для usmap нужны **только layout/тип** свойств, не значения.

### Шаг 3. Бюджет и устойчивость
Обход десятков тысяч классов — тяжёлый. Квантовать по кадрам (бюджет 8–12 мс/тик), курсор прогресса
в файл (`usmap_progress.txt`), всё в `pcall`, ошибки в `usmap_error.txt`. Накапливать в Lua-таблицах,
на финале — сериализовать и записать.

### Шаг 4. Сериализация usmap
Собрать пул имён (dedupe), затем enums, затем structs в формате выше. Писать байты в файл
`Saved/Mods/logs/usmap/C7.usmap` через `SaveStringContentToFile` (как бинарную строку; проверить,
что API не портит нулевые байты — иначе паковать и писать по чанкам / в hex + реконвертировать офлайн).
Если бинарная запись ненадёжна — писать **hex-дамп** `C7.usmap.hex`, а офлайн-скрипт в c7extract
соберёт из него `.usmap`.

### Шаг 5. Проверка офлайн (в c7extract)
```
$env:USMAP="D:\...\C7.usmap"
& $dotnet run -c Release -- probe "C7/Content/Arts/Character/Model/Player/Avatar/M_Avatar/SK_Sun_0"
```
Успех = пакет грузится, экспорты перечислены (USkeletalMesh и т.п.). Дальше — добавить команду
`export` (CUE4Parse.Conversion: glTF/PSK + PNG) и выгрузить меши/текстуры персонажей.

## Ограничения / риски
- Рефлексия требует поднятого UObject-мира — арминг позже, чем у ключа.
- Обход GUObjectArray по FFI — аккуратно с версией UE5.7 (смещения полей UStruct/FProperty); лучше
  опереться на API slua, где возможно, а FFI — как запас.
- Бинарная запись через игровое API: проверить сохранность \0.
- usmap может потребовать обновления после крупных апдейтов игры (как ключ).

## Чек-лист для пользователя (после исполнения)
1. Игра закрыта → переустановить пакет (менялся Lua): `build\Lord-of-Mysteries-Russian-Patch.exe --payload D:\gameDev\AbsoluteRU\patch_payload`.
2. В `…\C7\Saved\Mods\lua\absoluteru_dev.lua`: `UsmapDump = true` (`KeyRead` можно выключить). Опционально `UsmapBudgetMs = 10`.
3. Запустить игру и **войти в мир / главное меню** (рефлексия включается после поднятия UObject-мира, позже ключа). Подождать (дамп идёт в фоне по кадрам; десятки тысяч классов — ориентировочно минуты).
4. Прислать из `…\C7\Saved\Mods\logs\usmap\`: `usmap_probe.txt` и `usmap_progress.txt` **в любом случае**; при успехе — `C7.usmap` и `C7.usmap.hex`; при ошибке — `usmap_error.txt`.
5. Офлайн-проверка (делаю я, не в игре), в `D:\gameDev\c7extract`:
   ```
   $env:USMAP="D:\...\C7.usmap"
   dotnet run -c Release -- probe "C7/Content/Arts/Character/Model/Player/Avatar/M_Avatar/SK_Sun_0"
   ```
   Успех = пакет грузится, перечислены экспорты (USkeletalMesh и т.п.). Если `C7.usmap` побит игровым файловым API — пересоберу `.usmap` из `C7.usmap.hex`.

Первый прогон **калибровочный**: если `usmap_probe.txt` показывает, что `GNames`/`GUObjectArray` или якоря не сошлись (пустой `gnames`/`objarray`, нулевые счётчики) либо `usmap_error.txt` непустой — по данным пробы скорректирую смещения (`UsmapOffsets` в `absoluteru_dev.lua`) и дам повторный прогон, без пересборки.

## Ожидаемый исход
`C7.usmap`, который c7extract принимает и после которого меши/текстуры LOTM экспортируются офлайн.
