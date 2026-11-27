# ModelExport.ps1 — сбор результатов пробы моделей и текстур персонажа из игры
# (TASK-050 docs/tasks/TASK-050-model-probe.md, TASK-051 docs/tasks/TASK-051-costume-textures.md).
#
# Из игры только ЧИТАЕТ: Saved/Mods/logs/model/** (или Saved/Mods/logs/model-*, если модуль не смог
# создать подпапку), строки [AbsruModel] из Saved/Logs/C7.log и Saved/Mods/lua/absoluteru_dev.lua.
# В папке игры ничего не создаёт, не меняет и не удаляет. Всё пишется в reference/model_export/.
#
# -ProbeOnly   копия результатов в raw/<yyyy-MM-dd_HHmm>/ и probe_summary.md: актёр и способ,
#              компоненты (меш, ведущий, слоты материалов, морфы), кости, итог каждого способа
#              копирования геометрии, OBJ с числом вершин и граней.
# без ключа    то же и сборка <имя ведущего меша>/ (режим ModelExport.Textures, TASK-051):
#              textures/<компонент>/ и textures/_shared/ (PNG проверены по заголовку), JSON,
#              README.md (компонент → меш → слоты → текстуры, flat, не прогруженные мипы,
#              каналы масок, проверка normal map; для «сырого» BC5 с B ≈ 0 — копия *.rebuilt.png).
# -FromRaw <папка>  пересборка из готовой raw-копии, без игры.
# -Wardrobe    режим ModelExport.Wardrobe (TASK-052): копия в raw/<дата>/ (с wardrobe\), сборка
#              wardrobe/<костюм>/ (как выше, по костюму), wardrobe/index.md (все костюмы, общие
#              текстуры) и реестр wardrobe/costumes.json: повторный сбор не дублирует костюмы с той же
#              подписью, а дописывает новые. Сочетается с -FromRaw; с -ProbeOnly — только копия.
#
# Примеры:
#   powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1
#   powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -ProbeOnly
#   powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -FromRaw reference\model_export\raw\2026-11-27_1900
#   powershell -ExecutionPolicy Bypass -File tools\ModelExport.ps1 -GameDir temp\fake_game -Out temp\model_test
param(
    [string]$GameDir,
    [string]$Out,                  # по умолчанию reference/model_export
    [switch]$ProbeOnly,
    [string]$FromRaw,
    [switch]$Wardrobe
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Web.Extensions

$repo = Split-Path $PSScriptRoot -Parent
function Resolve-Full([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
}
$Out = Resolve-Full $(if ($Out) { $Out } else { Join-Path $repo 'reference\model_export' })
if (-not $GameDir -and (Test-Path 'D:\Games\GMZZLauncher\Game\C7')) { $GameDir = 'D:\Games\GMZZLauncher\Game\C7' }
$GameDir = Resolve-Full $GameDir
$FromRaw = Resolve-Full $FromRaw
if ($FromRaw) {
    if (-not (Test-Path -LiteralPath $FromRaw -PathType Container)) { throw "Папка -FromRaw не найдена: '$FromRaw'." }
} elseif (-not $GameDir -or -not (Test-Path -LiteralPath (Join-Path $GameDir 'Saved'))) {
    throw "Папка игры не найдена: '$GameDir'. Укажите -GameDir <...\C7> или -FromRaw <папка raw>."
}

# Никогда не писать в папку игры.
function Assert-OutsideGame([string]$path) {
    if (-not $GameDir) { return }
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
if ($FromRaw) {
    $raw = $FromRaw
    Assert-OutsideGame $raw
    $logFile = Join-Path $raw 'C7_AbsruModel.log'
    $logLines = @(if (Test-Path -LiteralPath $logFile) { [IO.File]::ReadAllLines($logFile, $utf8) | Where-Object { $_ -ne '' } })
    Write-Host "Пересборка из $raw (строк [AbsruModel]: $($logLines.Count))"
} else {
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
}

# 2. Сводка пробы (не для -Wardrobe) ---------------------------------------------------------------
if (-not $Wardrobe) {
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

$texturesState = Get-V $probe 'textures'
if ($null -ne $texturesState) {
    $report.Add('')
    $report.Add('## Текстуры (TASK-051)')
    $report.Add('')
    $report.Add('Итог стадии `textures`: ' + (Format-Cell $texturesState))
}

$summary = Join-Path $raw 'probe_summary.md'
Write-Text $summary (($report -join "`n") + "`n")
Write-Host "Сводка: $summary"

}

if ($ProbeOnly) { return }

# 3. Сборка текстур костюма (TASK-051) ------------------------------------------------------------
# Статистика PNG и пересборка Z normal map — на C#: циклы по пикселям в PowerShell слишком медленные.
Add-Type -AssemblyName System.Drawing
if (-not ('AbsruPng' -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
public static class AbsruPng {
    // Ширина и высота из IHDR; null, если сигнатура не PNG.
    public static int[] Header(string path) {
        byte[] head = new byte[24];
        using (FileStream f = File.OpenRead(path)) { if (f.Read(head, 0, 24) < 24) return null; }
        byte[] sig = { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
        for (int i = 0; i < 8; i++) if (head[i] != sig[i]) return null;
        int w = (head[16] << 24) | (head[17] << 16) | (head[18] << 8) | head[19];
        int h = (head[20] << 24) | (head[21] << 16) | (head[22] << 8) | head[23];
        return new int[] { w, h };
    }
    static byte[] Pixels(Bitmap bmp) {
        Rectangle r = new Rectangle(0, 0, bmp.Width, bmp.Height);
        BitmapData d = bmp.LockBits(r, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try {
            byte[] buf = new byte[d.Stride * d.Height];
            Marshal.Copy(d.Scan0, buf, 0, buf.Length);
            byte[] px = new byte[bmp.Width * bmp.Height * 4];
            for (int y = 0; y < bmp.Height; y++) Buffer.BlockCopy(buf, y * d.Stride, px, y * bmp.Width * 4, bmp.Width * 4);
            return px;
        } finally { bmp.UnlockBits(d); }
    }
    // R, G, B, A: среднее, стандартное отклонение, минимум, максимум (BGRA в памяти).
    public static double[] Stats(string path) {
        using (Bitmap bmp = new Bitmap(path)) {
            byte[] px = Pixels(bmp);
            double[] sum = new double[4], sq = new double[4], min = { 255, 255, 255, 255 }, max = new double[4];
            int n = px.Length / 4;
            int[] order = { 2, 1, 0, 3 };
            for (int i = 0; i < n; i++) {
                for (int c = 0; c < 4; c++) {
                    double v = px[i * 4 + order[c]];
                    sum[c] += v; sq[c] += v * v;
                    if (v < min[c]) min[c] = v;
                    if (v > max[c]) max[c] = v;
                }
            }
            double[] o = new double[16];
            for (int c = 0; c < 4; c++) {
                double mean = sum[c] / n;
                o[c * 4] = mean;
                o[c * 4 + 1] = Math.Sqrt(Math.Max(0, sq[c] / n - mean * mean));
                o[c * 4 + 2] = min[c];
                o[c * 4 + 3] = max[c];
            }
            return o;
        }
    }
    // Копия с восстановленным Z = sqrt(1 - x^2 - y^2) из R, G (оригинал не меняется).
    public static void RebuildZ(string src, string dst) {
        using (Bitmap bmp = new Bitmap(src)) {
            int w = bmp.Width, h = bmp.Height;
            byte[] px = Pixels(bmp);
            for (int i = 0; i < w * h; i++) {
                double x = px[i * 4 + 2] / 255.0 * 2 - 1, y = px[i * 4 + 1] / 255.0 * 2 - 1;
                double z = Math.Sqrt(Math.Max(0, 1 - x * x - y * y));
                px[i * 4] = (byte)Math.Round((z * 0.5 + 0.5) * 255);
                px[i * 4 + 3] = 255;
            }
            using (Bitmap o = new Bitmap(w, h, PixelFormat.Format32bppArgb)) {
                BitmapData d = o.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
                try {
                    for (int y = 0; y < h; y++) Marshal.Copy(px, y * w * 4, IntPtr.Add(d.Scan0, y * d.Stride), w * 4);
                } finally { o.UnlockBits(d); }
                o.Save(dst, ImageFormat.Png);
            }
        }
    }
}
'@
}

function Get-SafeName([string]$name) { return ($name -replace '[^\w\-\.]', '_') }
function Test-NormalTexture($rec) {
    $compression = [string](Get-V $rec 'CompressionSettings')
    $name = ([string](Get-V $rec 'name')).ToLowerInvariant()
    return ($compression -eq '1' -or $compression -like '*Normal*' -or $name -match '_n$|_nrm|normal')
}
function Get-ParamKind([string]$param) {
    $p = $param.ToLowerInvariant()
    if ($p -match 'normal|nrm') { return 'normal' }
    if ($p -match 'mask') { return 'mask' }
    if ($p -match 'albedo|basecolor|diffuse|color') { return 'albedo' }
    return 'other'
}

function Format-Stats($stats) {
    if ($null -eq $stats) { return '—' }
    $parts = foreach ($c in 0..3) {
        $label = 'RGBA'[$c]
        $mean, $sd = $stats[$c * 4], $stats[$c * 4 + 1]
        if ($sd -lt 2) { '{0}: const {1:0}' -f $label, $mean } else { '{0}: {1:0}±{2:0} [{3:0}..{4:0}]' -f $label, $mean, $sd, $stats[$c * 4 + 2], $stats[$c * 4 + 3] }
    }
    return ($parts -join '; ')
}
function Format-Link([string]$relPath) {
    if (-not $relPath) { return '—' }
    return "[$((Split-Path $relPath -Leaf))]($relPath)"
}

# TASK-054: где искать PNG из textures.json. Сначала текущая raw-копия, затем другие raw-копии из
# реестра гардероба (общая текстура выгружается один раз за сессию), затем уже собранные папки
# wardrobe/<костюм>/textures/ (по имени файла) и прежние PNG пересобираемого костюма.
$script:texRoots = @()
$script:builtTex = @{}
function Find-RawFile([string]$rel) {
    $relWin = $rel.Replace('+', '/').Replace('/', '\')
    foreach ($root in @($raw) + $script:texRoots) {
        $path = Join-Path $root $relWin
        if (Test-Path -LiteralPath $path) { return $path }
    }
    $leaf = Split-Path $relWin -Leaf
    if ($script:builtTex.ContainsKey($leaf) -and (Test-Path -LiteralPath $script:builtTex[$leaf])) { return $script:builtTex[$leaf] }
    return $null
}
function Add-BuiltTextures([string]$dir) {
    if (-not (Test-Path -LiteralPath $dir)) { return }
    foreach ($file in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.png') {
        if ($file.Name -like '*.rebuilt.png') { continue }
        $known = $script:builtTex[$file.Name]
        if ($null -eq $known -or -not (Test-Path -LiteralPath $known)) { $script:builtTex[$file.Name] = $file.FullName }
    }
}
# Неполные текстуры: в textures.json есть путь PNG (или статус skipped: limit), а файла нет нигде.
function Get-Incomplete($texJson) {
    $count = 0
    foreach ($rec in Get-List (Get-V $texJson 'textures')) {
        $rels = @('file', 'file_linear' | ForEach-Object { Get-V $rec $_ } | Where-Object { $_ })
        $missing = @($rels | Where-Object { $null -eq (Find-RawFile $_) }).Count -gt 0
        if ($missing -or ($rels.Count -eq 0 -and [string](Get-V $rec 'status') -like 'skipped: limit*')) { $count++ }
    }
    return $count
}
# Неполные в уже собранной папке (записи реестра до TASK-054, без поля incomplete).
function Get-BuiltIncomplete([string]$dir) {
    $tex = Read-Json (Join-Path $dir 'textures.json')
    if ($null -eq $tex) { return 0 }
    $have = @{}
    if (Test-Path -LiteralPath (Join-Path $dir 'textures')) {
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $dir 'textures') -Recurse -File) { $have[$file.Name] = $true }
    }
    $count = 0
    foreach ($rec in Get-List (Get-V $tex 'textures')) {
        $rel = Get-V $rec 'file'
        if ($rel) { if (-not $have.ContainsKey((Split-Path $rel.Replace('+', '/') -Leaf))) { $count++ } }
        elseif ([string](Get-V $rec 'status') -like 'skipped: limit*') { $count++ }
    }
    return $count
}

# Сборка одного костюма: JSON из $src, PNG по путям textures.json (Find-RawFile),
# результат в $costume (textures/<компонент>/, textures/_shared/, README.md).
# $intro — строки README после заголовка. Возвращает число текстур, текстур с проблемами и неполных.
function Build-Costume([string]$src, [string]$costume, [string]$meshName, [string]$leader, [string[]]$intro) {
$texJson = Read-Json (Join-Path $src 'textures.json')
$indexJson = Read-Json (Join-Path $src 'materials_index.json')
Assert-OutsideGame $costume
$prevTextures = Join-Path $costume 'textures_prev'
if (Test-Path -LiteralPath (Join-Path $costume 'textures')) {
    # Пересборка: старые PNG этой сборки заменяются (папка в reference/, не в игре). До конца сборки
    # они лежат в textures_prev/: новая raw-копия может не содержать общую текстуру (TASK-054).
    if (Test-Path -LiteralPath $prevTextures) { Remove-Item -LiteralPath $prevTextures -Recurse -Force }
    Rename-Item -LiteralPath (Join-Path $costume 'textures') -NewName 'textures_prev'
    Add-BuiltTextures $prevTextures
}
$incomplete = 0

$texList = @(Get-List (Get-V $texJson 'textures'))
$rows = @()            # одна запись на текстуру: куда скопирована и что проверено
$fileByPath = @{}      # путь объекта текстуры -> относительный путь PNG в сборке
foreach ($rec in $texList) {
    $uses = @(Get-List (Get-V $rec 'uses'))
    $comps = @($uses | ForEach-Object { Get-V $_ 'component' } | Sort-Object -Unique)
    $folder = if ($comps.Count -eq 1) { Get-SafeName $comps[0] } else { '_shared' }
    $row = [ordered]@{
        name = Get-V $rec 'name'; path = Get-V $rec 'path'; folder = $folder; components = $comps
        params = @($uses | ForEach-Object { Get-V $_ 'param' } | Sort-Object -Unique)
        w = Get-V $rec 'w'; h = Get-V $rec 'h'; status = Get-V $rec 'status'; files = @(); problems = @()
        normal = (Test-NormalTexture $rec); stats = $null; normal_verdict = $null
    }
    $missing = ($null -eq (Get-V $rec 'file') -and [string]$row.status -like 'skipped: limit*')
    foreach ($field in 'file', 'file_linear') {
        $rel = Get-V $rec $field
        if (-not $rel) { continue }
        $source = Find-RawFile $rel
        if ($null -eq $source) {
            $row.problems += "$field нет в raw ($rel)"
            $missing = $true
            continue
        }
        $leaf = Split-Path $source -Leaf
        $target = Join-Path $costume ("textures\$folder\$leaf")
        Assert-OutsideGame $target
        New-Item -ItemType Directory -Force (Split-Path $target -Parent) | Out-Null
        Copy-Item -LiteralPath $source -Destination $target -Force
        $relOut = "textures/$folder/$leaf"
        $row.files += $relOut
        if ($field -eq 'file') { $fileByPath[[string](Get-V $rec 'path')] = $relOut }
        $size = [AbsruPng]::Header($target)
        if ($null -eq $size) {
            $row.problems += "$leaf — не PNG (нет сигнатуры)"
            continue
        }
        if ($null -ne $row.w -and ($size[0] -ne [int]$row.w -or $size[1] -ne [int]$row.h)) {
            $row.problems += "$leaf — размер $($size[0])×$($size[1]), в textures.json $($row.w)×$($row.h)"
        }
        if ($field -eq 'file') {
            try {
                $row.stats = [AbsruPng]::Stats($target)
            } catch {
                $row.problems += "$leaf — не читается System.Drawing: $($_.Exception.Message)"
            }
        }
    }
    if ($row.normal -and $null -ne $row.stats) {
        $r, $g, $b = $row.stats[0], $row.stats[4], $row.stats[8]
        if ($b -lt 32) {
            $first = Join-Path $costume ($row.files[0].Replace('/', '\'))
            $rebuilt = [IO.Path]::ChangeExtension($first, $null).TrimEnd('.') + '.rebuilt.png'
            [AbsruPng]::RebuildZ($first, $rebuilt)
            $row.files += 'textures/' + $folder + '/' + (Split-Path $rebuilt -Leaf)
            $row.normal_verdict = ('«сырой» BC5: B ≈ {0:0} → сделана копия {1}' -f $b, (Split-Path $rebuilt -Leaf))
        } elseif ([math]::Abs($r - 128) -lt 24 -and [math]::Abs($g - 128) -lt 24 -and $b -gt 200) {
            $row.normal_verdict = 'похоже на обычную normal map (≈128,128,255)'
        } else {
            $row.normal_verdict = 'не похоже ни на normal map, ни на сырой BC5 — проверить вручную'
        }
    }
    if ($missing) { $incomplete++ }
    $rows += [pscustomobject]$row
}
if (Test-Path -LiteralPath $prevTextures) { Remove-Item -LiteralPath $prevTextures -Recurse -Force }
Add-BuiltTextures (Join-Path $costume 'textures')

foreach ($name in 'components.json', 'skeleton.json', 'textures.json', 'materials_index.json') {
    $source = Join-Path $src $name
    if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination (Join-Path $costume $name) -Force }
}

# README.md ---------------------------------------------------------------------------------------
$readme = New-Object System.Collections.Generic.List[string]
$sumView = Get-V $texJson 'summary'
$readme.Add("# Текстуры костюма $meshName")
$readme.Add('')
$readme.Add("Актёр: ``$(Format-Cell (Get-V $texJson 'actor'))``, ведущий компонент: ``$(Format-Cell $leader)``. Источник: ``$raw``.")
$readme.Add('')
foreach ($line in $intro) { $readme.Add($line) }
if ($intro.Count) { $readme.Add('') }
$readme.Add("Итог в игре: $(Format-Cell $sumView)")
$readme.Add('')
if ($incomplete -gt 0) {
    # TASK-054: PNG нет ни в одной raw-копии (обычно skipped: limit) — костюм стоит снять ещё раз.
    $readme.Add("**Неполный:** у $incomplete текстур нет PNG (лимит MaxFiles/MaxMB или файл не скопирован). Повторный захват этого костюма в новой сессии пересоберёт папку.")
    $readme.Add('')
}
$readme.Add('Текстуры одного компонента лежат в `textures/<компонент>/`, общие для нескольких — в `textures/_shared/`. Описание каждой текстуры — в `textures.json`, параметры материалов по слотам — в `materials_index.json`.')
$readme.Add('')
$readme.Add('## Компоненты и слоты')
$readme.Add('')
$readme.Add('| Компонент | Меш | Слот | Материал | Albedo | Normal | Маски | Прочее |')
$readme.Add('|---|---|---|---|---|---|---|---|')
foreach ($comp in Get-List (Get-V $indexJson 'components')) {
    foreach ($slot in Get-List (Get-V $comp 'slots')) {
        $cells = @{ albedo = @(); normal = @(); mask = @(); other = @() }
        $textures = Get-V $slot 'textures'
        if ($textures -is [System.Collections.IDictionary]) {
            foreach ($param in ($textures.Keys | Sort-Object)) {
                $ref = $textures[$param]
                $file = $fileByPath[[string](Get-V $ref 'path')]
                $cells[(Get-ParamKind $param)] += "$param=$(if ($file) { Format-Link $file } else { Format-Cell (Get-V $ref 'name') })"
            }
        }
        $chain = (Get-List (Get-V $slot 'chain') | ForEach-Object { Get-V $_ 'name' }) -join ' → '
        $readme.Add("| $(Format-Cell (Get-V $comp 'component')) | $(Format-Cell (Get-V $comp 'mesh')) | $(Get-V $slot 'index') $(Format-Cell (Get-V $slot 'slot')) | $(Format-Cell $chain) | $(($cells.albedo -join '<br>')) | $(($cells.normal -join '<br>')) | $(($cells.mask -join '<br>')) | $(($cells.other -join '<br>')) |")
    }
}
$readme.Add('')
$readme.Add('## Все текстуры')
$readme.Add('')
$readme.Add('| Текстура | Размер | Папка | Параметры | Статус | Файлы | Проблемы |')
$readme.Add('|---|---|---|---|---|---|---|')
foreach ($row in $rows) {
    $readme.Add("| $(Format-Cell $row.name) | $($row.w)×$($row.h) | $($row.folder) | $(($row.params -join ', ')) | $(Format-Cell $row.status) | $((($row.files | ForEach-Object { Format-Link $_ }) -join '<br>')) | $(if ($row.problems.Count) { ($row.problems -join '<br>') } else { '—' }) |")
}
$readme.Add('')
$readme.Add('## Подозрительные')
$readme.Add('')
$flat = @($texList | Where-Object { (Get-V $_ 'flat') -eq $true } | ForEach-Object { Get-V $_ 'name' })
$notStreamed = @($texList | Where-Object { $null -ne (Get-V $_ 'streamed') -and (Get-V $_ 'streamed') -ne $true } | ForEach-Object { "$(Get-V $_ 'name') ($(Format-Cell (Get-V $_ 'streamed')))" })
$readme.Add("- ``flat`` (одинаковый цвет во всех точках сетки 4×4 у текстуры больше 64 px — непрогруженный мип или пустая текстура): $(if ($flat.Count) { $flat -join ', ' } else { 'нет' })")
$readme.Add("- ``streamed`` не true (мипы могли не догрузиться — повторить с большим MipWaitMs): $(if ($notStreamed.Count) { $notStreamed -join ', ' } else { 'нет' })")
$failed = @($texList | Where-Object { (Get-V $_ 'status') -ne 'ok' -and (Get-V $_ 'status') -ne 'skipped' } | ForEach-Object { "$(Get-V $_ 'name'): $(Format-Cell (Get-V $_ 'status')) $(Format-Cell (Get-V $_ 'error'))" })
$readme.Add("- Не выгружены: $(if ($failed.Count) { $failed -join '; ' } else { 'нет' })")
# TASK-053: Texture2DArray, TextureCube и т. п. Canvas не рисует — пропущены до экспорта, это не ошибка.
$unsupported = @($texList | Where-Object { (Get-V $_ 'status') -eq 'skipped' } | ForEach-Object { "$(Get-V $_ 'name') ($(Format-Cell (Get-V $_ 'reason')))" })
$readme.Add("- Пропущены (класс не рисуется Canvas): $(if ($unsupported.Count) { $unsupported -join ', ' } else { 'нет' })")
$readme.Add('')
$readme.Add('## Normal map')
$readme.Add('')
$normals = @($rows | Where-Object { $_.normal })
if ($normals.Count -eq 0) { $readme.Add('Normal map не найдены (по CompressionSettings и имени).') }
foreach ($row in $normals) {
    $mean = if ($null -ne $row.stats) { '({0:0}, {1:0}, {2:0})' -f $row.stats[0], $row.stats[4], $row.stats[8] } else { '—' }
    $readme.Add("- **$($row.name)**: средний цвет PNG $mean — $(Format-Cell $row.normal_verdict)")
}
$readme.Add('')
$readme.Add('## Каналы масок')
$readme.Add('')
$readme.Add('Наблюдаемые значения по всему PNG: среднее ± отклонение [мин..макс], `const` — канал постоянен. Смысл каналов здесь не угадывается.')
$readme.Add('')
$readme.Add('| Текстура | Параметры | Каналы |')
$readme.Add('|---|---|---|')
foreach ($row in $rows | Where-Object { @($_.params | Where-Object { (Get-ParamKind $_) -eq 'mask' }).Count -gt 0 }) {
    $readme.Add("| $($row.name) | $(($row.params -join ', ')) | $(Format-Stats $row.stats) |")
}
$readme.Add('')
$readme.Add('## Остальные текстуры: каналы')
$readme.Add('')
$readme.Add('| Текстура | Параметры | Каналы |')
$readme.Add('|---|---|---|')
foreach ($row in $rows | Where-Object { @($_.params | Where-Object { (Get-ParamKind $_) -eq 'mask' }).Count -eq 0 }) {
    $readme.Add("| $($row.name) | $(($row.params -join ', ')) | $(Format-Stats $row.stats) |")
}
Write-Text (Join-Path $costume 'README.md') (($readme -join "`n") + "`n")
$problemCount = @($rows | Where-Object { $_.problems.Count -gt 0 }).Count
Write-Host "Сборка: $costume (текстур: $($rows.Count), с проблемами: $problemCount, неполных: $incomplete)"
return [pscustomobject]@{ textures = $rows.Count; problems = $problemCount; incomplete = $incomplete }
}

if (-not $Wardrobe) {
    $texJson = Read-Json (Join-Path $raw 'textures.json')
    if ($null -eq $texJson) {
        Write-Warning "В '$raw' нет textures.json: проба шла без ModelExport.Textures = true. Собрана только сводка."
        return
    }
    $componentsJson = Read-Json (Join-Path $raw 'components.json')
    $skeletonJson = Read-Json (Join-Path $raw 'skeleton.json')
    $compList = @(Get-List (Get-V $componentsJson 'components'))
    $leader = Get-V $skeletonJson 'leader'
    $leaderComp = @($compList | Where-Object { (Get-V $_ 'name') -eq $leader }) | Select-Object -First 1
    if ($null -eq $leaderComp) { $leaderComp = @($compList | Where-Object { (Get-V $_ 'kind') -eq 'skeletal' }) | Select-Object -First 1 }
    $meshName = Get-V (Get-V $leaderComp 'asset') 'name'
    if (-not $meshName) { $meshName = 'unknown_mesh' }
    Build-Costume $raw (Join-Path $Out (Get-SafeName $meshName)) $meshName $leader @() | Out-Null
    return
}

# 4. Гардероб (TASK-052) --------------------------------------------------------------------------
# Каждый костюм raw/<дата>/wardrobe/<имя>/ -> <Out>/wardrobe/<папка>/. Реестр wardrobe/costumes.json
# хранит подпись -> папку: костюм с уже собранной подписью из другой raw-копии пропускается, из той же
# копии — пересобирается в ту же папку; новый получает имя, при занятом имени — суффикс _2, _3.
# TASK-054: запись хранит incomplete (текстур без PNG). Неполный костюм из другой raw-копии
# пересобирается в ту же папку, если в новой копии неполных меньше. Костюмы актёров не из классов
# превью (NPC) не собираются, а уже собранные переносятся в wardrobe/_npc_<raw>/ и уходят из реестра.
$wardRaw = Join-Path $raw 'wardrobe'
if (-not (Test-Path -LiteralPath $wardRaw)) {
    throw "В '$raw' нет wardrobe\: режим ModelExport.Wardrobe не запускался или гардероб не открывали. Проверьте строки [AbsruModel] wardrobe в C7.log."
}
$wardOut = Join-Path $Out 'wardrobe'
Assert-OutsideGame $wardOut
$registryFile = Join-Path $wardOut 'costumes.json'
$registry = New-Object System.Collections.ArrayList
foreach ($entry in Get-List (Read-Json $registryFile)) { [void]$registry.Add($entry) }
$session = Read-Json (Join-Path $wardRaw 'index.json')
$statusByName = @{}
$order = @{}
foreach ($c in Get-List (Get-V $session 'costumes')) {
    $statusByName[[string](Get-V $c 'name')] = $c
    $order[[string](Get-V $c 'name')] = [int](Get-V $c 'n')
}
$built = 0; $skipped = 0; $rebuiltIncomplete = 0; $npcSkipped = 0; $npcMoved = 0
# Классы превью сессии (TASK-053); NPC — актёр не из них и не персонаж игрока.
$previewSet = @(Get-List (Get-V $session 'preview_classes') | ForEach-Object { [string]$_ })
if ($previewSet.Count -eq 0) { $previewSet = @('BP_LocalCharacter_C') }
function Test-Npc([string]$actor, $player) { return ($actor -and $previewSet -notcontains $actor -and $player -ne $true) }

# Уборка: уже собранные костюмы NPC -> wardrobe/_npc_<имя raw-копии>/ (ничего не удаляется).
foreach ($entry in @($registry)) {
    if (-not (Test-Npc ([string](Get-V $entry 'actor')) (Get-V $entry 'player'))) { continue }
    $folder = [string](Get-V $entry 'folder')
    $source = Join-Path $wardOut $folder
    $rawName = if (Get-V $entry 'raw') { Split-Path ([string](Get-V $entry 'raw')) -Leaf } else { 'unknown' }
    $npcDir = Join-Path $wardOut "_npc_$rawName"
    if (Test-Path -LiteralPath $source) {
        Assert-OutsideGame $npcDir
        New-Item -ItemType Directory -Force $npcDir | Out-Null
        $dest, $n = (Join-Path $npcDir $folder), 1
        while (Test-Path -LiteralPath $dest) { $n++; $dest = Join-Path $npcDir "${folder}_$n" }
        Move-Item -LiteralPath $source -Destination $dest
        Write-Host "NPC перенесён: wardrobe\$folder -> $(Split-Path $npcDir -Leaf)\$(Split-Path $dest -Leaf) (актёр $(Get-V $entry 'actor'))"
    }
    $registry.Remove($entry)
    $npcMoved++
}

# Источники PNG для Find-RawFile: другие raw-копии реестра и собранные папки.
$script:texRoots = @($registry | ForEach-Object { [string](Get-V $_ 'raw') } | Where-Object { $_ -and $_ -ne $raw -and (Test-Path -LiteralPath $_) } | Sort-Object -Unique -Descending)
foreach ($entry in $registry) { Add-BuiltTextures (Join-Path (Join-Path $wardOut ([string](Get-V $entry 'folder'))) 'textures') }

$folders = @(Get-ChildItem -LiteralPath $wardRaw -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'components.json') } |
    Sort-Object @{ Expression = { if ($order.ContainsKey($_.Name)) { $order[$_.Name] } else { 100000 } } }, Name)
foreach ($dir in $folders) {
    $comp = Read-Json (Join-Path $dir.FullName 'components.json')
    $state = $statusByName[$dir.Name]
    if (Test-Npc ([string](Get-V $comp 'actor')) (Get-V $state 'player')) {
        Write-Host "NPC пропущен: $($dir.Name) (актёр $(Get-V $comp 'actor') не из классов превью $($previewSet -join ', '))"
        $npcSkipped++
        continue
    }
    $signature = [string](Get-V $comp 'signature')
    if (-not $signature) { $signature = 'folder:' + $dir.Name }
    $entry = @($registry | Where-Object { (Get-V $_ 'signature') -eq $signature }) | Select-Object -First 1
    $recapture = $false
    if ($null -ne $entry -and (Get-V $entry 'raw') -ne $raw) {
        $prev = Get-V $entry 'incomplete'
        if ($null -eq $prev) { $prev = Get-BuiltIncomplete (Join-Path $wardOut ([string](Get-V $entry 'folder'))) }
        $now = $null
        if ([int]$prev -gt 0) {
            $newTex = Read-Json (Join-Path $dir.FullName 'textures.json')
            if ($null -ne $newTex) { $now = Get-Incomplete $newTex }
        }
        if ($null -eq $now -or $now -ge [int]$prev) {
            $why = if ([int]$prev -gt 0) { "неполный: $prev, в новой копии: $(Format-Cell $now)" } else { 'подпись совпадает' }
            Write-Host "Уже собран: $($dir.Name) -> wardrobe\$(Get-V $entry 'folder') ($why)"
            $skipped++
            continue
        }
        Write-Host "Пересборка неполного: $($dir.Name) -> wardrobe\$(Get-V $entry 'folder') (неполных было $prev, стало $now)"
        $recapture = $true
    }
    if ($null -eq $entry) {
        $base = Get-SafeName $dir.Name
        $folder, $n = $base, 1
        while (@($registry | Where-Object { (Get-V $_ 'folder') -eq $folder }).Count -gt 0) { $n++; $folder = "${base}_$n" }
        $entry = @{ signature = $signature; folder = $folder }
        [void]$registry.Add($entry)
    }
    $compCount =@(Get-List (Get-V $comp 'components')).Count
    $intro = @(
        "Гардероб: костюм ``$($dir.Name)``, актёр ``$(Format-Cell (Get-V $comp 'actor'))`` (``$(Format-Cell (Get-V $comp 'actor_path'))``), компонентов: $compCount, кости: $(Format-Cell (Get-V $comp 'bones')), скелет: ``$(Format-Cell (Get-V $comp 'skeleton'))``.",
        "Статус захвата: $(Format-Cell (Get-V $state 'status')); текстур новых $(Format-Cell (Get-V $state 'textures_new')), общих с прежними костюмами $(Format-Cell (Get-V $state 'textures_shared')), stale $(Format-Cell (Get-V $state 'stale')). Скелет — ``../skeleton.json``.",
        "Подпись: ``$signature``"
    )
    $target = Join-Path $wardOut $entry.folder
    $result = $null
    if (Test-Path -LiteralPath (Join-Path $dir.FullName 'textures.json')) {
        $result = Build-Costume $dir.FullName $target $dir.Name ([string](Get-V $comp 'leader')) $intro
    } else {
        Assert-OutsideGame $target
        New-Item -ItemType Directory -Force $target | Out-Null
        Copy-Item -LiteralPath (Join-Path $dir.FullName 'components.json') -Destination (Join-Path $target 'components.json') -Force
        Write-Text (Join-Path $target 'README.md') ((@("# Костюм $($dir.Name)", '') + $intro + @('', 'textures.json нет: захват не дошёл до материалов.') -join "`n") + "`n")
    }
    $entry['raw'] = $raw
    $entry['name'] = $dir.Name
    $entry['actor'] = Get-V $comp 'actor'
    $leaderRec = @(Get-List (Get-V $comp 'components') | Where-Object { (Get-V $_ 'name') -eq (Get-V $comp 'leader') }) | Select-Object -First 1
    $entry['leader_mesh'] = Get-V (Get-V $leaderRec 'asset') 'name'
    $entry['comps'] = $compCount
    $entry['textures'] = if ($null -ne $result) { $result.textures } else { 0 }
    $entry['problems'] = if ($null -ne $result) { $result.problems } else { 0 }
    $entry['incomplete'] = if ($null -ne $result) { $result.incomplete } else { 0 }
    $entry['player'] = (Get-V $state 'player') -eq $true
    $entry['status'] = Get-V $state 'status'
    $entry['built'] = (Get-Date -Format 'yyyy-MM-dd HH:mm')
    $built++
    if ($recapture) { $rebuiltIncomplete++ }
}
$skeletonSrc = Join-Path $wardRaw 'skeleton.json'
if ((Test-Path -LiteralPath $skeletonSrc) -and -not (Test-Path -LiteralPath (Join-Path $wardOut 'skeleton.json'))) {
    Copy-Item -LiteralPath $skeletonSrc -Destination (Join-Path $wardOut 'skeleton.json')
}
foreach ($name in 'index.json', 'scan.json', 'scans.jsonl') {
    $source = Join-Path $wardRaw $name
    if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination (Join-Path $wardOut ("last_" + $name)) -Force }
}
# Значения из PowerShell обёрнуты в PSObject: JavaScriptSerializer видит в них циклы.
$plain = foreach ($e in $registry) {
    $h = @{}
    foreach ($k in @($e.Keys)) { $v = $e[$k]; if ($null -ne $v) { $v = $v.PSObject.BaseObject }; $h[[string]$k] = $v }
    $h
}
Write-Text $registryFile ($json.Serialize(@($plain)))

# index.md: все костюмы реестра и текстуры, общие для нескольких костюмов.
$md = New-Object System.Collections.Generic.List[string]
$md.Add('# Костюмы из гардероба (TASK-052, TASK-053, TASK-054)')
$md.Add('')
$md.Add("Собрано костюмов: $($registry.Count). Последний сбор: ``$raw`` (новых или пересобранных: $built, из них пересобрано как неполные: $rebuiltIncomplete; пропущено как уже собранные: $skipped; NPC пропущено: $npcSkipped, перенесено в ``_npc_*``: $npcMoved).")
$md.Add('')
$md.Add('Каждая папка — один костюм: `README.md` (компоненты → слоты → текстуры), `components.json`, `materials_index.json`, `textures.json`, `textures/<компонент>/`. Скелет общий: `skeleton.json`.')
$md.Add('')
$incompleteList = @($registry | Where-Object { [int](Get-V $_ 'incomplete') -gt 0 } | ForEach-Object { [string](Get-V $_ 'name') })
$md.Add("Неполные (снять ещё раз): $(if ($incompleteList.Count) { $incompleteList -join ', ' } else { 'нет' }).")
$md.Add('')
$md.Add('| # | Костюм (ведущий меш) | Актёр | Частей | Текстур | С проблемами | Неполных | Статус | Собран | Заметка |')
$md.Add('|---|---|---|---|---|---|---|---|---|---|')
$usedBy = @{}
$i = 0
foreach ($entry in $registry) {
    $i++
    $folder = [string](Get-V $entry 'folder')
    # Меньше 6 частей — часто кадр посреди смены костюма (например, *_2 без верха).
    $note = if ($null -ne (Get-V $entry 'comps') -and [int](Get-V $entry 'comps') -lt 6) { 'возможно промежуточный' } else { '' }
    $md.Add("| $i | [$folder]($folder/README.md) | $(Format-Cell (Get-V $entry 'actor')) | $(Format-Cell (Get-V $entry 'comps')) | $(Format-Cell (Get-V $entry 'textures')) | $(Format-Cell (Get-V $entry 'problems')) | $(Format-Cell (Get-V $entry 'incomplete')) | $(Format-Cell (Get-V $entry 'status')) | $(Format-Cell (Get-V $entry 'built')) | $(Format-Cell $note) |")
    $tex = Read-Json (Join-Path (Join-Path $wardOut $folder) 'textures.json')
    foreach ($rec in Get-List (Get-V $tex 'textures')) {
        $key = [string](Get-V $rec 'name')
        if (-not $usedBy.ContainsKey($key)) { $usedBy[$key] = New-Object System.Collections.Generic.List[string] }
        if (-not $usedBy[$key].Contains($folder)) { $usedBy[$key].Add($folder) }
    }
}
$md.Add('')
$md.Add('## Общие текстуры')
$md.Add('')
$shared = @($usedBy.Keys | Where-Object { $usedBy[$_].Count -gt 1 } | Sort-Object @{ Expression = { -$usedBy[$_].Count } }, @{ Expression = { $_ } })
if ($shared.Count -eq 0) { $md.Add('Нет: каждая текстура встречается в одном костюме.') } else {
    $md.Add('| Текстура | Костюмов | Где |')
    $md.Add('|---|---|---|')
    foreach ($key in $shared) { $md.Add("| $key | $($usedBy[$key].Count) | $(($usedBy[$key] -join ', ')) |") }
}
$md.Add('')
# TASK-053: как гардероб открывался, закрывался и какой актёр показывал костюм (index.json последней сессии).
$md.Add('## Диагностика последней сессии')
$md.Add('')
if ($null -eq $session) { $md.Add('`wardrobe/index.json` нет.') } else {
    $activeView = Get-V $session 'active'
    $md.Add("- Открытий гардероба (корень панели): $(Format-Cell (Get-V $session 'opens')); открытий дочерних компонентов при открытом: $(Format-Cell (Get-V $session 'child_opens')), при закрытом: $(Format-Cell (Get-V $session 'child_opens_closed')); сканов: $(Format-Cell (Get-V $session 'scans')).")
    $md.Add("- Закрытие: $(Format-Cell (Get-V $session 'close_reason')); последняя проверка видимости: $(Format-Cell (Get-V $session 'open_check')).")
    $md.Add("- Классы превью: $(Format-Cell ((@(Get-List (Get-V $session 'preview_classes'))) -join ', ')); смен пути актёра превью: $(Format-Cell (Get-V $session 'preview_path_changes')); смен подписи: $(Format-Cell (Get-V $session 'signature_changes')).")
    $md.Add("- Последний активный актёр: $(Format-Cell (Get-V $activeView 'class')) (``$(Format-Cell (Get-V $activeView 'path'))``), причина: $(Format-Cell (Get-V $activeView 'via')).")
    $md.Add('- Подробно по каждой смене костюма: `last_scans.jsonl` (активный слот и 5 ближайших к камере кандидатов).')
}
$md.Add('')
$md.Add('## C7.log')
$md.Add('')
foreach ($line in $logLines) { $md.Add('    ' + ($line -replace '^.*?\[AbsruModel\]', '[AbsruModel]')) }
Write-Text (Join-Path $wardOut 'index.md') (($md -join "`n") + "`n")
Write-Host "Гардероб: $wardOut (в реестре $($registry.Count), собрано сейчас $built, из них неполных пересобрано $rebuiltIncomplete, пропущено $skipped, NPC пропущено $npcSkipped, перенесено $npcMoved, неполных в реестре $($incompleteList.Count))"
