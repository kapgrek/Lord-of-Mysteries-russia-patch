# ModelExport.ps1 — сбор результатов пробы моделей персонажа из игры (TASK-050, docs/tasks/TASK-050-model-probe.md).
#
# Из игры только ЧИТАЕТ: Saved/Mods/logs/model/** (или Saved/Mods/logs/model-*, если модуль не смог
# создать подпапку), строки [AbsruModel] из Saved/Logs/C7.log и Saved/Mods/lua/absoluteru_dev.lua.
# В папке игры ничего не создаёт, не меняет и не удаляет. Всё пишется в reference/model_export/.
#
# -ProbeOnly   копия результатов пробы в raw/<yyyy-MM-dd_HHmm>/ и probe_summary.md: актёр и способ,
#              компоненты (меш, ведущий, слоты материалов, морфы), кости, итог каждого способа
#              копирования геометрии, OBJ с числом вершин и граней.
# без ключа    полная выгрузка пока не реализована (отдельная задача после пробы).
#
# Примеры:
#   powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -ProbeOnly
#   powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -ProbeOnly -GameDir temp\fake_game -Out temp\model_test
param(
    [string]$GameDir,
    [string]$Out,                  # по умолчанию reference/model_export
    [switch]$ProbeOnly
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Web.Extensions

if (-not $ProbeOnly) {
    throw 'Полная выгрузка моделей не реализована: запустите с -ProbeOnly (TASK-050).'
}

$repo = Split-Path $PSScriptRoot -Parent
function Resolve-Full([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
}
$Out = Resolve-Full $(if ($Out) { $Out } else { Join-Path $repo 'reference\model_export' })
if (-not $GameDir -and (Test-Path 'D:\Games\GMZZLauncher\Game\C7')) { $GameDir = 'D:\Games\GMZZLauncher\Game\C7' }
$GameDir = Resolve-Full $GameDir
if (-not $GameDir -or -not (Test-Path -LiteralPath (Join-Path $GameDir 'Saved'))) {
    throw "Папка игры не найдена: '$GameDir'. Укажите -GameDir <...\C7>."
}

# Никогда не писать в папку игры.
function Assert-OutsideGame([string]$path) {
    $game = $GameDir.TrimEnd('\') + '\'
    $full = (Resolve-Full $path).TrimEnd('\') + '\'
    if ($full.StartsWith($game, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Запись в папку игры запрещена: $path"
    }
}
Assert-OutsideGame $Out

$utf8 = New-Object System.Text.UTF8Encoding($false)
$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength = [int]::MaxValue
$json.RecursionLimit = 256

function Write-Text([string]$path, [string]$text) {
    Assert-OutsideGame $path
    $dir = Split-Path $path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    [IO.File]::WriteAllText($path, $text.Replace("`r`n", "`n"), $utf8)
}
function Get-V($dict, [string]$key) {
    if ($dict -is [System.Collections.IDictionary] -and $dict.ContainsKey($key)) { return $dict[$key] }
    return $null
}
# Lua пишет пустой массив как {} (если JsonArray недоступен): считаем такой объект пустым списком.
function Get-List($value) {
    if ($null -eq $value) { return @() }
    if ($value -is [System.Collections.IDictionary]) {
        if ($value.Count -eq 0) { return @() }
        return @($value)
    }
    return @($value)
}
function Read-Json([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return $json.DeserializeObject([IO.File]::ReadAllText($path, $utf8))
}
function Format-Cell($value) {
    if ($null -eq $value) { return '—' }
    if ($value -is [bool]) { if ($value) { return 'да' } else { return 'нет' } }
    if ($value -is [System.Collections.IDictionary]) { return ($json.Serialize($value)).Replace('|', '\|') }
    if ($value -is [array]) { return (($value | ForEach-Object { Format-Cell $_ }) -join ', ') }
    $text = [string]$value
    if ($text -eq '') { return '—' }
    return $text.Replace('|', '\|').Replace("`n", ' ')
}
function Format-Vec($v) {
    if ($v -isnot [System.Collections.IDictionary]) { return Format-Cell $v }
    $parts = foreach ($key in 'x', 'y', 'z') { if ($v.ContainsKey($key)) { '{0:0.#}' -f [double]$v[$key] } }
    return '(' + ($parts -join ', ') + ')'
}

# 1. Копирование ИЗ игры -------------------------------------------------------------------------
$gameSaved = Join-Path $GameDir 'Saved'
$logsDir = Join-Path $gameSaved 'Mods\logs'
$raw = Join-Path $Out ('raw\' + (Get-Date -Format 'yyyy-MM-dd_HHmm'))
Assert-OutsideGame $raw
$sources = @()
$modelDir = Join-Path $logsDir 'model'
if (Test-Path -LiteralPath $modelDir) {
    $sources += @(Get-ChildItem -LiteralPath $modelDir -File -Recurse | ForEach-Object {
        [pscustomobject]@{ File = $_; Relative = $_.FullName.Substring($modelDir.Length + 1) } })
}
if (Test-Path -LiteralPath $logsDir) {
    # Запасной вариант модуля: logs/model-<имя> (файлы и подпапка model-meshes\...).
    foreach ($entry in Get-ChildItem -LiteralPath $logsDir -Filter 'model-*') {
        $name = $entry.Name.Substring('model-'.Length)
        if ($entry.PSIsContainer) {
            $sources += @(Get-ChildItem -LiteralPath $entry.FullName -File -Recurse | ForEach-Object {
                [pscustomobject]@{ File = $_; Relative = $name + '\' + $_.FullName.Substring($entry.FullName.Length + 1) } })
        } else {
            $sources += [pscustomobject]@{ File = $entry; Relative = $name }
        }
    }
}
if ($sources.Count -eq 0) {
    throw "В '$logsDir' нет model\ и model-*: проба не запускалась или не смогла ничего записать. Проверьте строки [AbsruModel] и 'model probe unavailable' в C7.log."
}
foreach ($source in $sources) {
    # Плоский режим модуля (подпапка не создалась): "meshes+x.obj" -> meshes\x.obj.
    $target = Join-Path $raw ($source.Relative.Replace('+', '\'))
    Assert-OutsideGame $target
    New-Item -ItemType Directory -Force (Split-Path $target -Parent) | Out-Null
    Copy-Item -LiteralPath $source.File.FullName -Destination $target
}
$logLines = @()
$c7 = Join-Path $gameSaved 'Logs\C7.log'
if (Test-Path -LiteralPath $c7) {
    # Игра держит C7.log открытым: читаем с FileShare.ReadWrite.
    $stream = [IO.File]::Open($c7, 'Open', 'Read', 'ReadWrite')
    try {
        $reader = New-Object IO.StreamReader($stream, $utf8)
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line.Contains('[AbsruModel]') -or $line.Contains('model probe unavailable')) { $logLines += $line }
        }
    } finally { $stream.Dispose() }
}
Write-Text (Join-Path $raw 'C7_AbsruModel.log') (($logLines -join "`n") + "`n")
$flagsFile = Join-Path $gameSaved 'Mods\lua\absoluteru_dev.lua'
if (Test-Path -LiteralPath $flagsFile) { Copy-Item -LiteralPath $flagsFile -Destination (Join-Path $raw 'absoluteru_dev.lua') }
Write-Host "Скопировано из игры: $($sources.Count) файлов, строк [AbsruModel]: $($logLines.Count) -> $raw"

# 2. Сводка пробы ---------------------------------------------------------------------------------
$report = New-Object System.Collections.Generic.List[string]
$report.Add('# Проба моделей персонажа (TASK-050)')
$report.Add('')
$report.Add("Источник: ``$GameDir``, копия: ``$raw``")
$report.Add('')
$report.Add('## C7.log')
$report.Add('')
if ($logLines.Count -eq 0) { $report.Add('Строк `[AbsruModel]` нет.') }
foreach ($line in $logLines) { $report.Add('    ' + ($line -replace '^.*?\[AbsruModel\]', '[AbsruModel]')) }
$report.Add('')

$probe = Read-Json (Join-Path $raw 'probe_model.json')
if ($null -eq $probe) {
    $report.Add('`probe_model.json` нет: модуль не дошёл до записи.')
} else {
    $report.Add('## Ход пробы (probe_model.json)')
    $report.Add('')
    $report.Add("- Статус: **$(Format-Cell (Get-V $probe 'status'))**, последняя стадия: ``$(Format-Cell (Get-V $probe 'stage'))``, версия: $(Format-Cell (Get-V $probe 'version'))")
    $report.Add("- Ожидание игрока: $(Format-Cell (Get-V $probe 'player_wait_s')) с; настройки: $(Format-Cell (Get-V $probe 'config'))")
    $stages = Get-V $probe 'stages'
    if ($stages -is [System.Collections.IDictionary]) {
        $report.Add('- Стадии: ' + (($stages.Keys | ForEach-Object { "``$_``=$($stages[$_])" }) -join ', '))
    }
    $errors = Get-V $probe 'errors'
    if ($errors -is [System.Collections.IDictionary] -and $errors.Count -gt 0) {
        $report.Add('- Ошибки по стадиям: ' + (($errors.Keys | ForEach-Object { "$_=$($errors[$_])" }) -join ', '))
    }
    $current = Get-V (Get-V $probe 'geometry') 'current'
    if ($current) { $report.Add("- **Незавершённое копирование:** ``$current`` (вероятно, на нём игра упала)") }
    $report.Add('')

    $report.Add('### API')
    $report.Add('')
    $report.Add("GeometryScript: **$(Format-Cell (Get-V $probe 'gs'))**")
    $report.Add('')
    $report.Add('| Класс | Импорт | Методы (есть / нет) |')
    $report.Add('|---|---|---|')
    $api = Get-V $probe 'api'
    if ($api -is [System.Collections.IDictionary]) {
        foreach ($class in ($api.Keys | Sort-Object)) {
            $view = $api[$class]
            $methods = Get-V $view 'methods'
            $have = @(); $miss = @()
            if ($methods -is [System.Collections.IDictionary]) {
                foreach ($m in ($methods.Keys | Sort-Object)) { if ($methods[$m] -eq 'function') { $have += $m } else { $miss += $m } }
            }
            $report.Add("| $class | $(Format-Cell (Get-V $view 'imported')) | $(($have -join ', ')) / $(($miss -join ', ')) |")
        }
    }
    $structs = Get-V $probe 'structs'
    if ($structs -is [System.Collections.IDictionary]) {
        $report.Add('')
        $report.Add('Структуры: ' + (($structs.Keys | Sort-Object | ForEach-Object { "``$_``: $(Format-Cell $structs[$_])" }) -join '; '))
    }
    $report.Add('')

    $actor = Get-V $probe 'actor'
    $report.Add('### Актёр игрока')
    $report.Add('')
    if ($null -eq $actor) {
        $report.Add('Стадия `actor` не выполнялась.')
    } else {
        $report.Add("- Найден: **$(Format-Cell (Get-V $actor 'found'))**, способ: ``$(Format-Cell (Get-V $actor 'via'))``, совпадение с Game.me: $(Format-Cell (Get-V $actor 'verified'))")
        $report.Add("- Класс: ``$(Format-Cell (Get-V $actor 'class'))``, путь: ``$(Format-Cell (Get-V $actor 'path'))``")
        $report.Add("- Позиция Game.me (KAPI_GetLocation): $(Format-Vec (Get-V $actor 'entity_location'))")
        $attached = @(Get-List (Get-V $actor 'attached'))
        $report.Add("- Прикреплённые актёры ($($attached.Count)): " + (($attached | ForEach-Object { "``$(Get-V $_ 'class')``" }) -join ', '))
        $report.Add('')
        $report.Add('| Способ | Итог | Класс | Расстояние, см |')
        $report.Add('|---|---|---|---|')
        foreach ($try in Get-List (Get-V $actor 'tries')) {
            $dist = Get-V $try 'dist'
            $report.Add("| $(Format-Cell (Get-V $try 'via')) | $(Format-Cell (Get-V $try 'result')) | $(Format-Cell (Get-V $try 'class')) | $(if ($null -ne $dist) { '{0:0.#}' -f [double]$dist } else { '—' }) |")
        }
    }
    $report.Add('')
}

$components = Read-Json (Join-Path $raw 'components.json')
$report.Add('## Компоненты (components.json)')
$report.Add('')
if ($null -eq $components) {
    $report.Add('`components.json` нет.')
} else {
    $list = @(Get-List (Get-V $components 'components'))
    $report.Add("Всего: $($list.Count)")
    $report.Add('')
    $report.Add('| Компонент | Вид | Владелец | Меш | Ведущий | Сокет | Кости | LOD | Вершины (LOD0) | CPU | Слоты материалов | Морфы |')
    $report.Add('|---|---|---|---|---|---|---|---|---|---|---|---|')
    foreach ($c in $list) {
        $asset = Get-V $c 'asset'
        $slots = @(Get-List (Get-V $c 'slots'))
        $morphs = @(Get-List (Get-V $asset 'morphs'))
        $morphCount = Get-V $asset 'morph_count'
        $morphText = if ($morphs.Count -gt 0) { "$morphCount`: " + (($morphs | Select-Object -First 8) -join ', ') + $(if ($morphs.Count -gt 8) { ', …' } else { '' }) } else { Format-Cell $morphCount }
        $report.Add("| $(Format-Cell (Get-V $c 'name')) | $(Format-Cell (Get-V $c 'kind')) | $(Format-Cell (Get-V $c 'owner')) | $(Format-Cell (Get-V $asset 'name')) | $(Format-Cell (Get-V $c 'leader')) | $(Format-Cell (Get-V $c 'attach_socket')) | $(Format-Cell (Get-V $c 'bones')) | $(Format-Cell (Get-V $asset 'lods')) | $(Format-Cell (Get-V $asset 'verts')) | $(Format-Cell (Get-V $asset 'allow_cpu_access')) | $(Format-Cell $slots) | $morphText |")
    }
    $report.Add('')
    $report.Add('### Материалы')
    $report.Add('')
    foreach ($c in $list) {
        foreach ($m in Get-List (Get-V $c 'materials')) {
            $chain = @(Get-List (Get-V $m 'chain'))
            $names = ($chain | ForEach-Object { "``$(Get-V $_ 'class')`` $((Get-V $_ 'path') -replace '^.*[/.]', '')" }) -join ' → '
            $textures = @()
            foreach ($link in $chain) {
                $tex = Get-V $link 'texture'
                if ($tex -is [System.Collections.IDictionary]) {
                    foreach ($key in $tex.Keys) { $textures += "$key=$((Get-V $tex[$key] 'path') -replace '^.*[/.]', '') $(Get-V $tex[$key] 'w')×$(Get-V $tex[$key] 'h')" }
                }
            }
            $report.Add("- **$(Get-V $c 'name')** [$(Get-V $m 'index')] $(Format-Cell (Get-V $m 'slot')): $names" + $(if ($textures.Count) { '; текстуры: ' + ($textures -join ', ') } else { '' }))
        }
    }
    $report.Add('')
}

$skeleton = Read-Json (Join-Path $raw 'skeleton.json')
$report.Add('## Скелет (skeleton.json)')
$report.Add('')
if ($null -eq $skeleton) {
    $report.Add('`skeleton.json` нет.')
} else {
    $bones = @(Get-List (Get-V $skeleton 'bones'))
    $sockets = @(Get-List (Get-V $skeleton 'sockets'))
    $report.Add("- Ведущий компонент: **$(Format-Cell (Get-V $skeleton 'leader'))**, скелет: ``$(Format-Cell (Get-V $skeleton 'skeleton'))``")
    $report.Add("- Костей: **$(Format-Cell (Get-V $skeleton 'bone_count'))** (записано $($bones.Count)), сокетов: $($sockets.Count)")
    $report.Add('- Первые кости: ' + (($bones | Select-Object -First 12 | ForEach-Object { "$(Get-V $_ 'name')←$(Get-V $_ 'parent')" }) -join ', '))
    $withT = @($bones | Where-Object { (Get-V $_ 'component') -is [System.Collections.IDictionary] }).Count
    $report.Add("- Трансформ в пространстве компонента есть у $withT костей; ref pose — у $(@($bones | Where-Object { $null -ne (Get-V $_ 'ref') }).Count)")
    $report.Add('')
    $report.Add('| Ведомый компонент | Кости | Ведущий | Тот же скелет |')
    $report.Add('|---|---|---|---|')
    foreach ($f in Get-List (Get-V $skeleton 'followers')) {
        $report.Add("| $(Format-Cell (Get-V $f 'name')) | $(Format-Cell (Get-V $f 'bones')) | $(Format-Cell (Get-V $f 'leader')) | $(Format-Cell (Get-V $f 'same_skeleton')) |")
    }
    $report.Add('')
}

$report.Add('## Геометрия')
$report.Add('')
$geometry = Get-V $probe 'geometry'
if ($null -eq $geometry) {
    $report.Add('Стадия `geometry` не выполнялась.')
} else {
    if (Get-V $geometry 'note') { $report.Add("Примечание: $(Get-V $geometry 'note')"); $report.Add('') }
    $report.Add('Порядок мешей: ' + ((Get-List (Get-V $geometry 'order')) -join ', '))
    $report.Add('')
    foreach ($mesh in Get-List (Get-V $geometry 'meshes')) {
        $report.Add("### $(Get-V $mesh 'component') ($(Get-V $mesh 'kind'))")
        $report.Add('')
        $report.Add("Ассет: ``$(Format-Cell (Get-V $mesh 'asset'))``, итог: **$(Format-Cell (Get-V $mesh 'result'))**, для OBJ: $(Format-Cell (Get-V $mesh 'used'))")
        $report.Add('')
        $report.Add('| Способ | Итог | Вершины | Треугольники | Outcome | Сигнатура | Сообщения Debug |')
        $report.Add('|---|---|---|---|---|---|---|')
        foreach ($try in Get-List (Get-V $mesh 'tries')) {
            $messages = (Get-List (Get-V $try 'messages') | ForEach-Object { Get-V $_ 'text' }) -join '; '
            $report.Add("| $(Format-Cell (Get-V $try 'method')) | $(Format-Cell (Get-V $try 'result')) | $(Format-Cell (Get-V $try 'verts')) | $(Format-Cell (Get-V $try 'tris')) | $(Format-Cell (Get-V $try 'outcome')) | $(Format-Cell (Get-V $try 'signature')) | $(Format-Cell $messages) |")
        }
        $details = @()
        foreach ($key in 'positions', 'triangles', 'uvs', 'normals', 'material_ids', 'obj_note') {
            $value = Get-V $mesh $key
            if ($null -ne $value) { $details += "$key=$value" }
        }
        $weights = Get-V $mesh 'weights'
        if ($null -ne $weights) { $details += "веса: валидных $(Get-V $weights 'valid') из первых вершин" }
        if ($details.Count) { $report.Add(''); $report.Add('Данные: ' + ($details -join '; ')) }
        $report.Add('')
    }
}

$report.Add('## OBJ')
$report.Add('')
$objs = @(Get-ChildItem -LiteralPath $raw -Filter '*.obj' -File -Recurse)
if ($objs.Count -eq 0) {
    $report.Add('OBJ нет.')
} else {
    $report.Add('| Файл | v | vt | vn | f | usemtl | Размер, КБ |')
    $report.Add('|---|---|---|---|---|---|---|')
    foreach ($obj in $objs) {
        $n = @{ 'v' = 0; 'vt' = 0; 'vn' = 0; 'f' = 0; 'usemtl' = 0 }
        foreach ($line in [IO.File]::ReadLines($obj.FullName)) {
            $space = $line.IndexOf(' ')
            if ($space -gt 0) {
                $key = $line.Substring(0, $space)
                if ($n.ContainsKey($key)) { $n[$key]++ }
            }
        }
        $rel = $obj.FullName.Substring($raw.TrimEnd('\').Length + 1).Replace('\', '/')
        $report.Add("| $rel | $($n['v']) | $($n['vt']) | $($n['vn']) | $($n['f']) | $($n['usemtl']) | $([math]::Round($obj.Length / 1KB, 1)) |")
    }
    $report.Add('')
    $report.Add('Координаты OBJ — единицы Unreal (см), ось Z вверх, левая система; `vt` = (u, 1 − v). В Blender: импорт OBJ с Up = Z, Forward = −Y (или Y) и масштабом 0.01.')
}

$summary = Join-Path $raw 'probe_summary.md'
Write-Text $summary (($report -join "`n") + "`n")
Write-Host "Сводка: $summary"
