# ServerTextHarvest.ps1 — корпус серверного текста квестов (TASK-063, этап 2).
#
# Источник: Saved\Mods\logs\server_text\ в игре — его пишет dev-сборщик AbsruServerText.lua
# (флаг ServerTextCorpus в absoluteru_dev.lua): corpus-*.jsonl, seen.txt, server_text_state.txt и др.
# Папка игры только читается (AGENTS.md §1).
#
# Что делает:
#   1. Копирует файлы сборщика в reference\server_text\<билд>\raw\ (части корпуса уникальны по сессии,
#      одноимённые файлы перезаписываются — это та же часть, дописанная игрой).
#   2. Сводит все части reference\server_text\<билд>\raw\corpus-*.jsonl, дедуп по тексту.
#   3. Сверяет каждую строку с батчами по семантике ShardCompiler.cs / рантайма (копия из StringDbGaps.ps1):
#      known — перевод есть в шардах; pending — строка в батче без перевода; new — нет нигде.
#      Только точный ключ и обрезка как в lookupGeminiText (без нечёткого поиска, TASK-063 этап 4).
#   4. Пишет reference\server_text\<билд>\REPORT.md и corpus_unique.tsv.
#   5. -Emit batch_NNN_*.json: дописывает new-строки в батч (source_cn, пустые ref_en и target_ru) для
#      /translate-pack и кладёт рядом с корпусом emit_<батч>.tsv: id, тип, говорящий, квест, соседние реплики.
#      Контекст в сам батч не идёт: формат батча строгий, а ref_en попадает в ключи шардов.
#
# Примеры:
#   powershell -ExecutionPolicy Bypass -File tools\ServerTextHarvest.ps1
#   powershell -ExecutionPolicy Bypass -File tools\ServerTextHarvest.ps1 -Emit batch_054_server_text.json
#   powershell -ExecutionPolicy Bypass -File tools\ServerTextHarvest.ps1 -NoCopy -Build 2356988   (только свести то, что уже в reference)

param(
    [string]$GameDir = 'D:\Games\GMZZLauncher\Game\C7',
    [string]$Build,          # по умолчанию — наибольший числовой билд в Saved\kscache\ (7+ цифр)
    [switch]$NoCopy,         # не копировать из игры, только свести reference\server_text\<билд>\raw\
    [string]$Emit            # имя батча batch_NNN_*.json: дописать new-строки
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Web.Extensions

$repo = Split-Path $PSScriptRoot -Parent
$batchesDir = Join-Path $repo 'source\translation_batches'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$ordinal = [StringComparer]::Ordinal
$cjkRegex = New-Object regex ('[' + [char]0x3400 + '-' + [char]0x9FFF + ']'), 'Compiled'
$cyrRegex = New-Object regex ('[' + [char]0x0400 + '-' + [char]0x04FF + ']'), 'Compiled'

# --- Билд и папки ------------------------------------------------------------------------------------
$sourceDir = Join-Path $GameDir 'Saved\Mods\logs\server_text'
if (-not $Build) {
    $kscache = Join-Path $GameDir 'Saved\kscache'
    if (Test-Path -LiteralPath $kscache) {
        $best = Get-ChildItem -LiteralPath $kscache -Directory | Where-Object { $_.Name -match '^\d{7,}$' } |
            Sort-Object { [long]$_.Name } | Select-Object -Last 1
        if ($best) { $Build = $best.Name }
    }
    if (-not $Build) { throw 'Билд не определён: укажите -Build' }
    Write-Host "Билд: $Build (наибольший в Saved\kscache)"
}
if ($Build -notmatch '^[\w\.\-]+$') { throw "Недопустимый -Build: $Build" }
$outDir = Join-Path $repo ("reference\server_text\" + $Build)
$rawDir = Join-Path $outDir 'raw'
[void](New-Item -ItemType Directory -Force -Path $rawDir)

# --- 1. Копия из игры (только чтение источника) ---------------------------------------------------------
$copied = 0
if (-not $NoCopy) {
    if (-not (Test-Path -LiteralPath $sourceDir)) {
        throw "В игре нет $sourceDir — сборщик ещё не запускался (флаг ServerTextCorpus, AbsruServerText.lua)"
    }
    foreach ($f in Get-ChildItem -LiteralPath $sourceDir -File) {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $rawDir $f.Name) -Force
        $copied++
    }
    Write-Host "Скопировано файлов: $copied -> $rawDir"
}

# --- 2. Свод частей корпуса -------------------------------------------------------------------------------
$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength = [int]::MaxValue
$parts = @(Get-ChildItem -LiteralPath $rawDir -File -Filter 'corpus-*.jsonl' | Sort-Object Name)
if ($parts.Count -eq 0) { throw "Нет частей корпуса в $rawDir" }

function Get-Field($o, [string]$name) {
    if ($o -is [System.Collections.Generic.IDictionary[string,object]] -and $o.ContainsKey($name)) { return $o[$name] }
    return $null
}
function Format-Compact($value) {
    if ($null -eq $value) { return '' }
    if ($value -is [string]) { return $value }
    return $json.Serialize($value)
}
# Квест: первое числовое поле с Quest в имени, иначе всё поле quest одной строкой.
function Get-QuestKey($quest) {
    if ($quest -isnot [System.Collections.Generic.IDictionary[string,object]]) { return '' }
    foreach ($k in @($quest.Keys | Sort-Object)) {
        if ($k -match 'Quest' -and $quest[$k] -is [ValueType]) { return "$k=$($quest[$k])" }
    }
    return Format-Compact $quest
}
# Функции PowerShell разворачивают массив из одного элемента: speaker / type приходят и массивом, и одним значением.
function Get-SpeakerName($speaker) {
    if ($speaker -is [System.Collections.Generic.IDictionary[string,object]]) { $speaker = @(,$speaker) }
    if ($speaker -is [System.Collections.IEnumerable] -and $speaker -isnot [string]) {
        foreach ($sp in $speaker) {
            $n = Get-Field $sp 'name'
            if ($n) { return [string]$n }
        }
        foreach ($sp in $speaker) {
            $id = Get-Field $sp 'id'
            if ($null -ne $id) { return "id=$id" }
        }
    }
    return ''
}
function Get-TypeName($types) {
    if ($types -is [string]) { return ($types -replace '^arg\d+=', '') }
    if ($types -is [System.Collections.IEnumerable] -and $types -isnot [string]) {
        return (@($types | ForEach-Object { ([string]$_) -replace '^arg\d+=', '' }) -join ',')
    }
    return ''
}

$records = New-Object 'System.Collections.Generic.List[object]'
$badLines = 0
foreach ($part in $parts) {
    $index = 0
    foreach ($line in [IO.File]::ReadAllLines($part.FullName, [Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $o = $json.DeserializeObject($line) } catch { $badLines++; continue }
        $s = [string](Get-Field $o 's')
        if (-not $s) { continue }
        $records.Add([pscustomobject]@{
            part = $part.Name; index = $index; at = [string](Get-Field $o 'at'); hook = [string](Get-Field $o 'hook')
            path = [string](Get-Field $o 'path'); s = $s
            type = Get-TypeName (Get-Field $o 'type'); speaker = Get-SpeakerName (Get-Field $o 'speaker')
            quest = Get-QuestKey (Get-Field $o 'quest'); questRaw = Format-Compact (Get-Field $o 'quest')
            args = Format-Compact (Get-Field $o 'args'); lang = Format-Compact (Get-Field $o 'lang')
            inShardsGame = [bool](Get-Field $o 'inShards')
        })
        $index++
    }
}
$unique = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)
foreach ($r in $records) {
    if (-not $unique.ContainsKey($r.s)) {
        $unique[$r.s] = [pscustomobject]@{ rec = $r; count = 1; status = ''; ru = ''; batch = '' }
    } else {
        $unique[$r.s].count++
    }
}

# --- 3. Батчи с семантикой ShardCompiler.cs (копия StringDbGaps.ps1) ----------------------------------------
function Expand-JsonEscape([string]$s) {
    if ([string]::IsNullOrEmpty($s)) { return '' }
    return $s.Replace('\"', '"').Replace('\\', '\').Replace('\r', "`r").Replace('\n', "`n").Replace('\t', "`t").
        Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0027', "'").Replace('\u0026', '&')
}
function Get-TrimmedKey([string]$s) {
    return $s.Trim([char[]]@(' ', "`t", "`n", [char]11, [char]12, "`r"))
}
$shard = New-Object 'System.Collections.Generic.Dictionary[string,string]' ($ordinal)
$batchKeyInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)
$trimmedPending = New-Object 'System.Collections.Generic.List[object]'
$maxId = 0
$itemRegex = [regex]'"id"\s*:\s*"([^"]+)"\s*,\s*"source_cn"\s*:\s*"((?:\\"|[^"])*)"\s*,\s*"ref_en"\s*:\s*"((?:\\"|[^"])*)"\s*,\s*"target_ru"\s*:\s*"((?:\\"|[^"])*)"'
foreach ($file in Get-ChildItem -LiteralPath $batchesDir -Filter 'batch_*.json' | Sort-Object Name) {
    $isBatch28 = $file.Name -like 'batch_028*'
    $text = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8)
    foreach ($m in $itemRegex.Matches($text)) {
        $id = $m.Groups[1].Value
        $cn = Expand-JsonEscape $m.Groups[2].Value
        $en = Expand-JsonEscape $m.Groups[3].Value
        $ru = Expand-JsonEscape $m.Groups[4].Value
        $n = 0; if ([int]::TryParse($id, [ref]$n) -and $n -gt $maxId) { $maxId = $n }
        $info = @{ batch = $file.BaseName; id = $id; ru = $ru }
        if ($cn) {
            $shard[$cn] = $(if ($ru) { $ru } else { $en })
            if (-not $batchKeyInfo.ContainsKey($cn) -or $ru) { $batchKeyInfo[$cn] = $info }
            $t = Get-TrimmedKey $cn
            if ($t -and $t -ne $cn) { $trimmedPending.Add(@($t, $cn)) }
        }
        if ($en -and $ru) {
            if ($isBatch28 -or -not $shard.ContainsKey($en)) { $shard[$en] = $ru }
            $t = Get-TrimmedKey $en
            if ($t -and $t -ne $en) { $trimmedPending.Add(@($t, $en)) }
        }
    }
}
foreach ($pair in $trimmedPending) {
    if (-not $shard.ContainsKey($pair[0]) -and $shard.ContainsKey($pair[1])) {
        $shard[$pair[0]] = Get-TrimmedKey $shard[$pair[1]]
    }
}
$compilerText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ShardCompiler.cs'), $utf8)
$aliasBlock = [regex]::Match($compilerText, '(?s)var explicitAliases = new Dictionary<string, string> \{(.*?)\n\s*\};')
foreach ($m in [regex]::Matches($aliasBlock.Groups[1].Value, '\{\s*"((?:\\.|[^"\\])*)"\s*,\s*"((?:\\.|[^"\\])*)"\s*\}')) {
    $k = $m.Groups[1].Value.Replace('\"', '"').Replace('\n', "`n").Replace('\r', "`r").Replace('\\', '\')
    $v = $m.Groups[2].Value.Replace('\"', '"').Replace('\n', "`n").Replace('\r', "`r").Replace('\\', '\')
    $shard[$k] = $v
}
# Точный ключ, \r и обрезка пробелов — как lookupGeminiText; без нечёткого поиска.
function Find-Exact([string]$value) {
    if ([string]::IsNullOrEmpty($value)) { return $null }
    if ($shard.ContainsKey($value)) { return $shard[$value] }
    $normalized = $value.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($shard.ContainsKey($normalized)) { return $shard[$normalized] }
    $t = Get-TrimmedKey $normalized
    if ($t -and $shard.ContainsKey($t)) { return $shard[$t] }
    return $null
}

$counts = [ordered]@{ known = 0; pending = 0; new = 0 }
foreach ($u in $unique.Values) {
    $s = $u.rec.s
    $tr = Find-Exact $s
    if ($null -ne $tr -and $cyrRegex.IsMatch($tr)) {
        $u.status = 'known'; $u.ru = $tr
    } elseif ($batchKeyInfo.ContainsKey($s) -or $batchKeyInfo.ContainsKey((Get-TrimmedKey $s))) {
        $u.status = 'pending'
        $info = $(if ($batchKeyInfo.ContainsKey($s)) { $batchKeyInfo[$s] } else { $batchKeyInfo[(Get-TrimmedKey $s)] })
        $u.batch = "$($info.batch)#$($info.id)"
    } else {
        $u.status = 'new'
    }
    $counts[$u.status]++
}

# --- 4. Отчёт ----------------------------------------------------------------------------------------------
function Format-Cell([string]$s) {
    return ($s -replace '\|', '\|' -replace "`r?`n", '\n')
}
function Format-Tsv([string]$s) {
    return ($s -replace "`t", ' ' -replace "`r?`n", '\n')
}

$tsv = New-Object 'System.Collections.Generic.List[string]'
$tsv.Add("status`tcount`thook`ttype`tspeaker`tquest`tfirst_part`tfirst_at`tbatch`ttext`tru")
foreach ($u in $unique.Values) {
    $r = $u.rec
    $tsv.Add((@($u.status, $u.count, $r.hook, $r.type, $r.speaker, $r.quest, $r.part, $r.at, $u.batch, $r.s, $u.ru) |
        ForEach-Object { Format-Tsv ([string]$_) }) -join "`t")
}
[IO.File]::WriteAllLines((Join-Path $outDir 'corpus_unique.tsv'), $tsv, $utf8)

function Get-GroupTable($items, [scriptblock]$key, [string]$title) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add("## $title"); $lines.Add('')
    $lines.Add('| Значение | Всего | known | pending | new |'); $lines.Add('|---|---:|---:|---:|---:|')
    $groups = $items | Group-Object -Property $key | Sort-Object Count -Descending | Select-Object -First 40
    foreach ($g in $groups) {
        $name = $(if ($g.Name) { $g.Name } else { '—' })
        $k = @($g.Group | Where-Object { $_.status -eq 'known' }).Count
        $p = @($g.Group | Where-Object { $_.status -eq 'pending' }).Count
        $n = @($g.Group | Where-Object { $_.status -eq 'new' }).Count
        $lines.Add("| $(Format-Cell $name) | $($g.Count) | $k | $p | $n |")
    }
    $lines.Add('')
    return $lines
}

$items = @($unique.Values)
$md = New-Object 'System.Collections.Generic.List[string]'
$md.Add("# Серверный текст квестов — билд $Build")
$md.Add('')
$md.Add("Сформировано: $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Источник: ``$rawDir`` (TASK-063).")
$md.Add('')
$md.Add("- Частей корпуса: $($parts.Count) ($((@($parts | ForEach-Object Name)) -join ', '))")
$md.Add("- Записей: $($records.Count), уникальных текстов: $($unique.Count), битых строк JSON: $badLines")
$md.Add("- known (перевод в шардах): $($counts.known); pending (в батче без перевода): $($counts.pending); **new: $($counts.new)**")
$md.Add('- Сверка: точный ключ, `\r` и обрезка пробелов, как `lookupGeminiText`; нечёткого поиска нет.')
$md.Add('')
foreach ($l in (Get-GroupTable $items { $_.rec.hook + $(if ($_.rec.type) { ' / ' + $_.rec.type } else { '' }) } 'По хукам и типам')) { $md.Add($l) }
foreach ($l in (Get-GroupTable $items { $_.rec.quest } 'По квестам (первое поле *Quest* из Game.QuestSystem)')) { $md.Add($l) }
foreach ($l in (Get-GroupTable $items { $_.rec.speaker } 'По говорящим')) { $md.Add($l) }
$md.Add('## Новые строки (первые 200)'); $md.Add('')
$md.Add('| Хук / тип | Говорящий | Квест | Текст |'); $md.Add('|---|---|---|---|')
foreach ($u in ($items | Where-Object { $_.status -eq 'new' } | Select-Object -First 200)) {
    $r = $u.rec
    $md.Add("| $(Format-Cell ($r.hook -replace '^FlowchartActionComponent\.', '') + $(if ($r.type) { ' / ' + $r.type } else { '' })) | $(Format-Cell $r.speaker) | $(Format-Cell $r.quest) | $(Format-Cell $r.s) |")
}
$md.Add('')
$md.Add('Полный список: `corpus_unique.tsv` в этой же папке.')
[IO.File]::WriteAllLines((Join-Path $outDir 'REPORT.md'), $md, $utf8)
Write-Host ("Записей {0}, уникальных {1}: known {2}, pending {3}, new {4}" -f $records.Count, $unique.Count, $counts.known, $counts.pending, $counts.new)
Write-Host "Отчёт: $(Join-Path $outDir 'REPORT.md')"

# --- 5. -Emit -------------------------------------------------------------------------------------------------
function Format-JsonText([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            "`n" { [void]$sb.Append('\n') }
            "`r" { [void]$sb.Append('\r') }
            "`t" { [void]$sb.Append('\t') }
            ([char]8) { [void]$sb.Append('\b') }
            ([char]12) { [void]$sb.Append('\f') }
            default {
                if ([int]$ch -lt 0x20) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) }
            }
        }
    }
    return '"' + $sb.ToString() + '"'
}

if ($Emit) {
    if ($Emit -notmatch '^batch_\d{3}[A-Za-z0-9_]*\.json$') { throw "Имя батча должно быть batch_NNN_*.json: $Emit" }
    # соседние реплики: предыдущая и следующая запись той же части корпуса
    $byPart = @{}
    foreach ($r in $records) {
        if (-not $byPart.ContainsKey($r.part)) { $byPart[$r.part] = New-Object 'System.Collections.Generic.List[object]' }
        $byPart[$r.part].Add($r)
    }
    $nextId = $maxId + 1
    $recs = New-Object 'System.Collections.Generic.List[object]'
    $ctx = New-Object 'System.Collections.Generic.List[string]'
    $ctx.Add("id`thook`ttype`tspeaker`tquest`tprev`tnext`ttext")
    foreach ($u in ($items | Where-Object { $_.status -eq 'new' })) {
        $r = $u.rec
        if (-not $cjkRegex.IsMatch($r.s)) { continue }
        $id = '{0:D6}' -f $nextId; $nextId++
        $recs.Add([pscustomobject]@{ id = $id; source_cn = $r.s; ref_en = ''; target_ru = '' })
        $list = $byPart[$r.part]
        $prev = $(if ($r.index -gt 0) { $list[$r.index - 1].s } else { '' })
        $next = $(if ($r.index + 1 -lt $list.Count) { $list[$r.index + 1].s } else { '' })
        $ctx.Add((@($id, $r.hook, $r.type, $r.speaker, $r.quest, $prev, $next, $r.s) | ForEach-Object { Format-Tsv ([string]$_) }) -join "`t")
    }
    if ($recs.Count -eq 0) {
        Write-Host 'Новых строк для записи нет.'
    } else {
        $path = Join-Path $batchesDir $Emit
        $partsJson = New-Object 'System.Collections.Generic.List[string]'
        foreach ($rec in $recs) {
            $partsJson.Add("  {`n    `"id`": $(Format-JsonText $rec.id),`n    `"source_cn`": $(Format-JsonText $rec.source_cn),`n    `"ref_en`": $(Format-JsonText $rec.ref_en),`n    `"target_ru`": $(Format-JsonText $rec.target_ru)`n  }")
        }
        $body = $partsJson -join ",`n"
        if (Test-Path -LiteralPath $path) {
            $old = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Replace("`r`n", "`n").TrimEnd()
            if (-not $old.EndsWith(']')) { throw "Не JSON-массив: $path" }
            $head = $old.Substring(0, $old.Length - 1).TrimEnd()
            $text = $(if ($head -eq '[') { "[`n" + $body + "`n]`n" } else { $head + ",`n" + $body + "`n]`n" })
        } else {
            $text = "[`n" + $body + "`n]`n"
        }
        [IO.File]::WriteAllText($path, $text, $utf8)
        $ctxPath = Join-Path $outDir ('emit_' + [IO.Path]::GetFileNameWithoutExtension($Emit) + '.tsv')
        [IO.File]::WriteAllLines($ctxPath, $ctx, $utf8)
        Write-Host "Записано $($recs.Count) строк в $Emit (id $($recs[0].id)…$($recs[-1].id)); контекст: $ctxPath"
    }
}
