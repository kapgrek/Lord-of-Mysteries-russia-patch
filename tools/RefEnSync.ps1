# RefEnSync.ps1 — TASK-062: обновить ref_en в source/translation_batches/batch_*.json из словарей
# продолжения английского патча mystery-squid 2.8.4 (LineText / ExtraText / NumberText / LetterText).
#
#   powershell -File tools\RefEnSync.ps1            # только отчёт (пишет только в reference/)
#   powershell -File tools\RefEnSync.ps1 -Apply     # + заполнить ПУСТЫЕ ref_en в батчах
#   ... -Apply -AllowReplace                        # + заменить и непустые (по умолчанию нельзя, см. ниже)
#
# ВАЖНО: ref_en — не только справка. ShardCompiler.cs кладёт его в шарды ключом EN->RU, чтобы переводить
# английский текст CPDD (Lani27 2.7.6: оверлеи, BakedText), который игра показывает. Замена непустого ref_en
# английским squid убирает этот ключ, и такая строка в игре останется английской. Поэтому -Apply по умолчанию
# только заполняет пустые ref_en; расхождения с непустыми — в refen_changes.json (applied=no) как материал.
#
# Меняет ТОЛЬКО значение ref_en (на месте, остальной текст файла байт в байт), target_ru и source_cn не трогает.
# Правила подбора EN — tools/lib/EnglishRef.ps1 (a точный ключ, b нормализованный ExtraText/LetterText,
# c NumberText с подстановкой чисел, d многострочная запись построчно). EN отклоняется, если теряет
# теги/плейсхолдеры/переводы строк исходника или содержит CJK. Разница только в пробелах не применяется.
# Отчёт: reference/cpdd-english/squid-v2.8.4/REFEN_REPORT.md, refen_changes.json, refen_rejected.json.
param(
    [switch]$Apply,
    [switch]$AllowReplace,
    [string]$SquidDir = '',
    [int]$Examples = 30
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'lib\EnglishRef.ps1')
$utf8 = New-Object System.Text.UTF8Encoding $false
$batchesDir = Join-Path $root 'source\translation_batches'
$outDir = Join-Path $root 'reference\cpdd-english\squid-v2.8.4'

$ref = Read-SquidDictionaries $SquidDir
Write-Host ("squid: LineText {0}, ExtraText {1}, NumberText {2}, LetterText {3}" -f $ref.Counts.LineText, $ref.Counts.ExtraText, $ref.Counts.NumberText, $ref.Counts.LetterText)

$batchItem = [regex]'\{\s*"id"\s*:\s*"(?<id>[^"]+)"\s*,\s*"source_cn"\s*:\s*"(?<cn>(?:\\.|[^"\\])*)"\s*,\s*"ref_en"\s*:\s*"(?<en>(?:\\.|[^"\\])*)"\s*,\s*"target_ru"\s*:\s*"(?<ru>(?:\\.|[^"\\])*)"\s*\}'
$stats = [ordered]@{ entries = 0; no_cjk = 0; not_covered = 0; same = 0; same_ws = 0; changed = 0; changed_from_empty = 0; applied = 0; rejected = 0 }
$byRule = @{}; $rejByReason = @{}; $rejByRule = @{}
$changes = New-Object 'System.Collections.Generic.List[object]'
$rejected = New-Object 'System.Collections.Generic.List[object]'
$cjk = [regex]'[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]'
$filesChanged = 0

foreach ($f in Get-ChildItem $batchesDir -Filter 'batch_*.json' | Sort-Object Name) {
    $text = [IO.File]::ReadAllText($f.FullName, $utf8)
    $edits = New-Object 'System.Collections.Generic.List[object]'
    foreach ($m in $batchItem.Matches($text)) {
        $stats.entries++
        $cn = ConvertFrom-JsonStringBody $m.Groups['cn'].Value
        if (-not $cjk.IsMatch($cn)) { $stats.no_cjk++; continue }
        $r = Find-SquidEnglish $ref $cn
        if ($null -eq $r) { $stats.not_covered++; continue }
        $old = ConvertFrom-JsonStringBody $m.Groups['en'].Value
        if ($r.Reject) {
            $stats.rejected++
            $rejByReason[$r.Reject] = 1 + [int]$rejByReason[$r.Reject]
            $rejByRule[$r.Rule] = 1 + [int]$rejByRule[$r.Rule]
            $rejected.Add([pscustomobject]@{ file = $f.Name; id = $m.Groups['id'].Value; rule = $r.Rule; reason = $r.Reject; source_cn = $cn; old_en = $old; new_en = $r.En })
            continue
        }
        if ($r.En -ceq $old) { $stats.same++; continue }
        if ((Get-EnRefCompareKey $r.En) -ceq (Get-EnRefCompareKey $old)) { $stats.same_ws++; continue }
        $stats.changed++
        if (-not $old) { $stats.changed_from_empty++ }
        $byRule[$r.Rule] = 1 + [int]$byRule[$r.Rule]
        $doApply = (-not $old) -or $AllowReplace
        $changes.Add([pscustomobject]@{ file = $f.Name; id = $m.Groups['id'].Value; source_cn = $cn; old_en = $old; new_en = $r.En; rule = $r.Rule; applied = $(if ($doApply) { 'yes' } else { 'no' }) })
        if (-not $doApply) { continue }
        $stats.applied++
        $g = $m.Groups['en']
        $js = ConvertTo-JsonString $r.En
        $edits.Add([pscustomobject]@{ Index = $g.Index; Length = $g.Length; Value = $js.Substring(1, $js.Length - 2) })
    }
    if ($Apply -and $edits.Count -gt 0) {
        $sb = New-Object System.Text.StringBuilder $text
        for ($i = $edits.Count - 1; $i -ge 0; $i--) {
            $e = $edits[$i]
            [void]$sb.Remove($e.Index, $e.Length).Insert($e.Index, $e.Value)
        }
        $new = $sb.ToString()
        if (([regex]::Matches($new, '"id"\s*:')).Count -ne ([regex]::Matches($text, '"id"\s*:')).Count) { throw "Число записей изменилось: $($f.Name)" }
        [IO.File]::WriteAllText($f.FullName, $new, $utf8)
        $filesChanged++
    }
}

# ---------------------------------------------------------------- отчёт
function Write-JsonList([string]$path, $list) {
    $parts = foreach ($x in $list) {
        $fields = foreach ($p in $x.PSObject.Properties) { "$(ConvertTo-JsonString $p.Name): $(ConvertTo-JsonString ([string]$p.Value))" }
        "  { " + ($fields -join ', ') + " }"
    }
    [IO.File]::WriteAllText($path, "[`n" + ($parts -join ",`n") + "`n]`n", $utf8)
}
function Format-Md([string]$s, [int]$max = 220) {
    $s = $s.Replace("`r", '').Replace("`n", '⏎').Replace('|', '\|').Replace('`', "'")
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max) + '…' }
    $s
}
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
Write-JsonList (Join-Path $outDir 'refen_changes.json') $changes
Write-JsonList (Join-Path $outDir 'refen_rejected.json') $rejected

$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine('# RefEnSync: ref_en из squid 2.8.4')
[void]$md.AppendLine('')
[void]$md.AppendLine("tools/RefEnSync.ps1$(if ($Apply) { ' -Apply' }), $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Источник: ``$($ref.Dir)``.")
[void]$md.AppendLine('')
[void]$md.AppendLine('| Показатель | Записей |')
[void]$md.AppendLine('|---|---|')
foreach ($k in $stats.Keys) { [void]$md.AppendLine("| $k | $($stats[$k]) |") }
[void]$md.AppendLine("| файлов изменено (-Apply) | $filesChanged |")
[void]$md.AppendLine('')
[void]$md.AppendLine('## Изменения по правилам')
foreach ($k in ($byRule.Keys | Sort-Object)) { [void]$md.AppendLine("- $k`: $($byRule[$k])") }
[void]$md.AppendLine('')
[void]$md.AppendLine('## Отклонено')
foreach ($k in ($rejByReason.Keys | Sort-Object)) { [void]$md.AppendLine("- причина $k`: $($rejByReason[$k])") }
foreach ($k in ($rejByRule.Keys | Sort-Object)) { [void]$md.AppendLine("- правило $k`: $($rejByRule[$k])") }
[void]$md.AppendLine('')
[void]$md.AppendLine("Применяется (applied=yes): $($stats.applied); остальные $($stats.changed - $stats.applied) — непустой ref_en, не заменяется без -AllowReplace (ключ EN->RU в шардах).")
[void]$md.AppendLine('')
[void]$md.AppendLine("## Примеры ($Examples, случайная выборка с seed 62: половина applied=yes, половина no)")
$rnd = New-Object System.Random 62
$half = [int][Math]::Ceiling($Examples / 2)
$sample = @(@($changes | Where-Object { $_.applied -eq 'yes' } | Sort-Object { $rnd.Next() } | Select-Object -First $half) + @($changes | Where-Object { $_.applied -eq 'no' } | Sort-Object { $rnd.Next() } | Select-Object -First ($Examples - $half)))
foreach ($c in $sample) {
    [void]$md.AppendLine("- **$($c.file)#$($c.id)** [$($c.rule), applied=$($c.applied)] ``$(Format-Md $c.source_cn)``")
    [void]$md.AppendLine("  - было: $(Format-Md $c.old_en)")
    [void]$md.AppendLine("  - стало: $(Format-Md $c.new_en)")
}
[void]$md.AppendLine('')
[void]$md.AppendLine('## Примеры отклонённых (10)')
foreach ($c in @($rejected | Sort-Object { $rnd.Next() } | Select-Object -First 10)) {
    [void]$md.AppendLine("- **$($c.file)#$($c.id)** [$($c.rule), $($c.reason)] ``$(Format-Md $c.source_cn)`` → $(Format-Md $c.new_en)")
}
$reportPath = Join-Path $outDir 'REFEN_REPORT.md'
[IO.File]::WriteAllText($reportPath, $md.ToString().Replace("`r`n", "`n"), $utf8)

$stats.GetEnumerator() | ForEach-Object { Write-Host ("{0,-20} {1}" -f $_.Key, $_.Value) }
Write-Host ("правила: " + (($byRule.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '))
Write-Host ("отклонено: " + (($rejByReason.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '))
if ($Apply) { Write-Host "Изменено файлов: $filesChanged" -ForegroundColor Green } else { Write-Host 'Режим отчёта: батчи не изменены (запись — -Apply).' }
Write-Host "Отчёт: $reportPath"
