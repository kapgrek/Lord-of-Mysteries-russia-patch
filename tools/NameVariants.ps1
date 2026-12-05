# NameVariants.ps1 — TASK-062, отчёт (только чтение): как в target_ru переданы имена и термины из
# глоссария Lani27 и TermFixes squid, и какое написание у Citrus Team (русский перевод новеллы).
#
#   powershell -File tools\NameVariants.ps1
#   powershell -File tools\NameVariants.ps1 -CitrusRegistry 'D:\Content making\LOTM_TA\docs\novel-kb\registry.json'
#
# Термины: reference/cpdd-english/lani27-patcher-kit/.../source/data/glossary/{lom_official_terms,
# pathways_and_sequences,runtime_reviewed_terms,mmo_terms}.json (zh/en) и TermFixes из RuntimeRules.lua squid
# (CN подбирается по записям батчей, где ref_en содержит новое написание: n-грамма CJK с лучшим покрытием×точностью).
# Для каждого CN — записи батчей с ним в source_cn; в их target_ru считаются слова с заглавной буквы по основе
# (без окончания: «Бэкланд/Бэкланда» — одна основа). Заметные основы (≥10% записей, частота ≥20× от фоновой)
# склеиваются в группы, если встречаются вместе в ≥80% записей (Рэй + Бибер = одна группа); групп ≥2 — разнобой.
# Citrus: ключ реестра = slug EN-канона (ray-bieber, backlund), names[0] — основное написание.
# Канон TASK-036: source/glossary/names_canon.json. Вывод: reference/cpdd-english/NAME_VARIANTS.md.
param(
    [string]$CitrusRegistry = 'D:\Content making\LOTM_TA\docs\novel-kb\registry.json',
    [string]$OutFile = ''
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'lib\EnglishRef.ps1')
Add-Type -AssemblyName System.Web.Extensions
$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength = [int]::MaxValue
$utf8 = New-Object System.Text.UTF8Encoding $false
if (-not $OutFile) { $OutFile = Join-Path $root 'reference\cpdd-english\NAME_VARIANTS.md' }
$laniDir = Join-Path $root 'reference\cpdd-english\lani27-patcher-kit\Public-Patcher-Kit\source\data\glossary'
$rulesPath = Join-Path $root 'reference\cpdd-english\squid-v2.8.4\unpacked\files\Saved\Mods\lua\mods\dialogue_text\RuntimeRules.lua'
$cjkRun = [regex]'[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]{2,}'

# ---------------------------------------------------------------- батчи
$batchItem = [regex]'\{\s*"id"\s*:\s*"(?<id>[^"]+)"\s*,\s*"source_cn"\s*:\s*"(?<cn>(?:\\.|[^"\\])*)"\s*,\s*"ref_en"\s*:\s*"(?<en>(?:\\.|[^"\\])*)"\s*,\s*"target_ru"\s*:\s*"(?<ru>(?:\\.|[^"\\])*)"\s*\}'
$cnList = New-Object 'System.Collections.Generic.List[string]'
$enList = New-Object 'System.Collections.Generic.List[string]'
$ruList = New-Object 'System.Collections.Generic.List[string]'
foreach ($f in Get-ChildItem (Join-Path $root 'source\translation_batches') -Filter 'batch_*.json' | Sort-Object Name) {
    foreach ($m in $batchItem.Matches([IO.File]::ReadAllText($f.FullName, $utf8))) {
        $cnList.Add((ConvertFrom-JsonStringBody $m.Groups['cn'].Value))
        $enList.Add((ConvertFrom-JsonStringBody $m.Groups['en'].Value))
        $ruList.Add((ConvertFrom-JsonStringBody $m.Groups['ru'].Value))
    }
}
$total = $cnList.Count
Write-Host "Записей батчей: $total"

# Корпус для быстрого поиска подстроки: все тексты через \u0001, смещения начала каждой записи.
function New-Corpus($list) {
    $sb = New-Object System.Text.StringBuilder
    $starts = New-Object 'int[]' $list.Count
    for ($i = 0; $i -lt $list.Count; $i++) { $starts[$i] = $sb.Length; [void]$sb.Append($list[$i]).Append([char]1) }
    [pscustomobject]@{ Text = $sb.ToString(); Starts = $starts }
}
# Индексы записей, содержащих $needle (каждая один раз).
function Find-Entries($corpus, [string]$needle) {
    $res = New-Object 'System.Collections.Generic.List[int]'
    if (-not $needle) { return $res }
    $pos = 0; $last = -1
    while (($pos = $corpus.Text.IndexOf($needle, $pos, [StringComparison]::Ordinal)) -ge 0) {
        $k = [Array]::BinarySearch($corpus.Starts, $pos)
        if ($k -lt 0) { $k = (-bnot $k) - 1 }
        if ($k -ne $last) { $res.Add($k); $last = $k }
        $pos++
    }
    $res
}
$cnCorpus = New-Corpus $cnList
$enCorpus = New-Corpus $enList

# ---------------------------------------------------------------- основы русских слов
$capWord = [regex]'(?<![\p{L}])[А-ЯЁ][а-яё]+(?:-[А-ЯЁа-яё][а-яё]+)?'
$anyWord = [regex]'[А-ЯЁа-яё]+(?:-[А-ЯЁа-яё]+)?'
$ending = [regex]'(?:ами|ями|ого|его|ому|ему|ыми|ими|ой|ей|ою|ею|ам|ям|ах|ях|ом|ем|ым|им|ую|юю|ая|яя|ое|ее|ые|ие|ий|ый|ы|и|а|я|у|ю|е|о|ь|й)$'
function Get-Stem([string]$w) {
    $w = $w.ToLowerInvariant().Replace('ё', 'е')
    if ($w.Length -lt 3) { return $w }
    $s = $ending.Replace($w, '')
    if ($s.Length -lt 2) { return $w }
    $s
}
function Get-StemSet([string]$text, $rx) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($m in $rx.Matches($text)) { [void]$set.Add((Get-Stem $m.Value)) }
    $set
}
Write-Host 'Основы слов с заглавной буквы в target_ru…'
$entryStems = New-Object 'object[]' $total
$df = New-Object 'System.Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
for ($i = 0; $i -lt $total; $i++) {
    $ru = $ruList[$i]
    if (-not $ru) { continue }
    $st = @{}
    foreach ($m in $capWord.Matches($ru)) { $s = Get-Stem $m.Value; if (-not $st.ContainsKey($s)) { $st[$s] = $m.Value } }
    $entryStems[$i] = $st
    foreach ($s in $st.Keys) { $c = 0; [void]$df.TryGetValue($s, [ref]$c); $df[$s] = $c + 1 }
}

# ---------------------------------------------------------------- термины
$terms = New-Object 'System.Collections.Generic.List[object]'
$seenCn = @{}
# канон TASK-036 первым: его имена сверяются с Citrus
foreach ($e in ($json.DeserializeObject([IO.File]::ReadAllText((Join-Path $root 'source\glossary\names_canon.json'), $utf8)))['terms']) {
    $zh = [string]$e['cn']; if (-not $zh -or $seenCn.ContainsKey($zh)) { continue }
    $seenCn[$zh] = $true
    $terms.Add([pscustomobject]@{ Cn = $zh; En = [string]$e['en']; Source = 'names_canon'; Category = 'canon' })
}
foreach ($name in 'lom_official_terms', 'pathways_and_sequences', 'runtime_reviewed_terms', 'mmo_terms') {
    $p = Join-Path $laniDir "$name.json"
    if (-not (Test-Path $p)) { Write-Warning "Нет $p"; continue }
    foreach ($e in ($json.DeserializeObject([IO.File]::ReadAllText($p, $utf8)))['entries']) {
        $zh = [string]$e['zh']; if (-not $zh -or $seenCn.ContainsKey($zh)) { continue }
        $seenCn[$zh] = $true
        $terms.Add([pscustomobject]@{ Cn = $zh; En = [string]$e['en']; Source = "lani27:$name"; Category = [string]$e['category'] })
    }
}
# TermFixes: { "lua-паттерн", "новое написание" }
$fixes = New-Object 'System.Collections.Generic.List[string]'
if (Test-Path $rulesPath) {
    $inFix = $false
    foreach ($line in [IO.File]::ReadAllLines($rulesPath, $utf8)) {
        if ($line -match '^\s*TermFixes\s*=\s*\{') { $inFix = $true; continue }
        if (-not $inFix) { continue }
        if ($line -match '^\s*\},?\s*$') { break }
        $m = [regex]::Match($line, '^\s*\{\s*"((?:\\.|[^"\\])*)"\s*,\s*"((?:\\.|[^"\\])*)"\s*\}')
        if ($m.Success) { $v = Expand-LuaLiteral $m.Groups[2].Value; if ($fixes -notcontains $v) { $fixes.Add($v) } }
    }
} else { Write-Warning "Нет $rulesPath" }
# CN для EN-написания: n-грамма CJK из source_cn записей, где ref_en содержит $en, с лучшим
# покрытием (доля этих записей) × точностью (доля записей с n-граммой, где ref_en содержит $en).
function Find-CnForEn([string]$en, [int]$minHits = 2) {
    $hits = Find-Entries $enCorpus $en
    if ($hits.Count -lt $minHits) { return [pscustomobject]@{ Cn = $null; Score = 0; Note = "в ref_en: $($hits.Count)" } }
    $sample = @($hits | Select-Object -First 400)
    $cand = @{}
    foreach ($i in $sample) {
        $local = @{}
        foreach ($run in $cjkRun.Matches($cnList[$i])) {
            $r = $run.Value
            for ($len = 2; $len -le [Math]::Min(6, $r.Length); $len++) { for ($s = 0; $s + $len -le $r.Length; $s++) { $local[$r.Substring($s, $len)] = 1 } }
        }
        foreach ($k in $local.Keys) { $cand[$k] = 1 + [int]$cand[$k] }
    }
    $best = $null; $bestScore = 0
    foreach ($kv in @($cand.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 25)) {
        $support = $kv.Value / $sample.Count
        $all = Find-Entries $cnCorpus $kv.Key
        if ($all.Count -eq 0) { continue }
        $ok = 0; foreach ($i in $all) { if ($enList[$i].IndexOf($en, [StringComparison]::Ordinal) -ge 0) { $ok++ } }
        $score = $support * ($ok / $all.Count)
        if ($score -gt $bestScore + 1e-9 -or ([Math]::Abs($score - $bestScore) -lt 1e-9 -and $best -and $kv.Key.Length -gt $best.Length)) { $best = $kv.Key; $bestScore = $score }
    }
    if (-not $best -or $bestScore -lt 0.3) { return [pscustomobject]@{ Cn = $null; Score = $bestScore; Note = "CN не определён, лучший $best $([Math]::Round($bestScore, 2))" } }
    [pscustomobject]@{ Cn = $best; Score = [Math]::Round($bestScore, 2); Note = '' }
}
$fixNoCn = New-Object 'System.Collections.Generic.List[string]'
foreach ($en in $fixes) {
    $c = Find-CnForEn $en
    if (-not $c.Cn) { $fixNoCn.Add("$en ($($c.Note))"); continue }
    if ($seenCn.ContainsKey($c.Cn)) { continue }
    $seenCn[$c.Cn] = $true
    $terms.Add([pscustomobject]@{ Cn = $c.Cn; En = $en; Source = "termfixes (score $($c.Score))"; Category = 'termfix' })
}
Write-Host "Терминов: $($terms.Count) (TermFixes без CN: $($fixNoCn.Count))"

# ---------------------------------------------------------------- Citrus, канон, наш глоссарий
$citrus = @{}; $merged = @{}
$citrusCats = @('characters', 'locations', 'organizations', 'deities', 'pathways', 'artifacts')
if (Test-Path -LiteralPath $CitrusRegistry) {
    $reg = $json.DeserializeObject([IO.File]::ReadAllText($CitrusRegistry, $utf8))
    foreach ($cat in $citrusCats) {
        if (-not $reg.ContainsKey($cat)) { continue }
        foreach ($k in $reg[$cat].Keys) {
            $e = $reg[$cat][$k]
            $names = @($e['names'] | ForEach-Object { [string]$_ }); $aliases = @($e['aliases'] | ForEach-Object { [string]$_ })
            if (-not $citrus.ContainsKey($k)) { $citrus[$k] = [pscustomobject]@{ Key = $k; Cat = $cat; Main = $(if ($names.Count) { $names[0] } else { '' }); All = @($names + $aliases | Where-Object { $_ }) } }
        }
    }
    if ($reg.ContainsKey('mergedKeys')) { foreach ($k in $reg['mergedKeys'].Keys) { $merged[$k] = [string]$reg['mergedKeys'][$k] } }
} else { Write-Warning "Нет реестра Citrus: $CitrusRegistry" }
$citrusKeys = @($citrus.Keys | Sort-Object)
function Get-Slug([string]$en) { (($en.ToLowerInvariant() -replace "'s\b", 's') -replace '[^a-z0-9]+', '-').Trim('-') }
function Find-Citrus([string]$en) {
    $slug = Get-Slug $en
    if (-not $slug) { return $null }
    foreach ($s in @($slug, ($slug -replace '^the-', ''))) {
        if ($citrus.ContainsKey($s)) { return $citrus[$s] }
        if ($merged.ContainsKey($s) -and $citrus.ContainsKey($merged[$s])) { return $citrus[$merged[$s]] }
    }
    # частичный slug: сначала персонажи, места, организации… (Roselle -> roselle-gustav, а не roselle-cards)
    # среди нескольких — запись с наибольшим числом имён (alger-wilson, а не alger-partner)
    foreach ($test in @({ param($k) $k.StartsWith("$slug-") }, { param($k) $k.EndsWith("-$slug") })) {
        foreach ($cat in $citrusCats) {
            $hit = @($citrusKeys | Where-Object { $citrus[$_].Cat -eq $cat -and (& $test $_) } | Sort-Object { - $citrus[$_].All.Count } | Select-Object -First 1)
            if ($hit.Count) { return $citrus[$hit[0]] }
        }
    }
    $null
}
# Имена Citrus, которых нет в глоссарии Lani27 и TermFixes: EN = slug с заглавными (backlund -> Backlund).
$knownEn = @{}; foreach ($t in $terms) { $knownEn[(Get-Slug $t.En)] = $true }
$citAdded = 0
foreach ($k in $citrusKeys) {
    if ($knownEn.ContainsKey($k)) { continue }
    $en = (($k -split '-') | ForEach-Object { if ($_.Length) { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) } }) -join ' '
    $c = Find-CnForEn $en 3
    if (-not $c.Cn -or $seenCn.ContainsKey($c.Cn)) { continue }
    $seenCn[$c.Cn] = $true; $citAdded++
    $terms.Add([pscustomobject]@{ Cn = $c.Cn; En = $en; Source = "citrus:$($citrus[$k].Cat) (score $($c.Score))"; Category = 'citrus' })
}
Write-Host "Имён из реестра Citrus добавлено: $citAdded"

$canon = @{}
$canonDoc = $json.DeserializeObject([IO.File]::ReadAllText((Join-Path $root 'source\glossary\names_canon.json'), $utf8))
foreach ($t in $canonDoc['terms']) { $canon[[string]$t['cn']] = [string]$t['ru'] }
$glossText = (Get-ChildItem (Join-Path $root 'source\glossary') -Filter '*.json' | ForEach-Object { [IO.File]::ReadAllText($_.FullName, $utf8) }) -join "`n"
function Get-WordStems([string]$s) { @((Get-StemSet $s $anyWord) | Sort-Object) -join ' ' }

# ---------------------------------------------------------------- подсчёт вариантов
$rows = New-Object 'System.Collections.Generic.List[object]'
foreach ($t in $terms) {
    $idx = Find-Entries $cnCorpus $t.Cn
    $withRu = @($idx | Where-Object { $entryStems[$_] })
    $n = $withRu.Count
    $stemDocs = @{}; $surface = @{}
    foreach ($i in $withRu) {
        foreach ($kv in $entryStems[$i].GetEnumerator()) {
            if (-not $stemDocs.ContainsKey($kv.Key)) { $stemDocs[$kv.Key] = New-Object 'System.Collections.Generic.List[int]'; $surface[$kv.Key] = @{} }
            $stemDocs[$kv.Key].Add($i); $surface[$kv.Key][$kv.Value] = 1 + [int]$surface[$kv.Key][$kv.Value]
        }
    }
    $notable = @()
    if ($n -ge 3) {
        $notable = @($stemDocs.Keys | Where-Object {
            $c = $stemDocs[$_].Count; $share = $c / $n; $bg = $df[$_] / $total
            $c -ge 3 -and $share -ge 0.10 -and ($share / $bg) -ge 20
        } | Sort-Object { - $stemDocs[$_].Count } | Select-Object -First 8)
    }
    # Группы основ, встречающихся вместе (одно имя из нескольких слов). Полная связь: основа входит в группу,
    # только если встречается вместе с КАЖДЫМ её членом (≥80% записей меньшей), и может входить в несколько групп:
    # общая фамилия не склеивает варианты имени (Райэль Бибер / Рэй Бибер — две группы).
    $sets = @{}
    foreach ($s in $notable) { $sets[$s] = New-Object 'System.Collections.Generic.HashSet[int]' (, [int[]]$stemDocs[$s].ToArray()) }
    $together = {
        param($p, $q)
        $both = 0; foreach ($x in $sets[$q]) { if ($sets[$p].Contains($x)) { $both++ } }
        $both -ge 0.8 * [Math]::Min($sets[$p].Count, $sets[$q].Count)
    }
    $groups = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in $notable) {
        $joined = $false
        foreach ($g in $groups) { $ok = $true; foreach ($m in $g) { if (-not (& $together $m $s)) { $ok = $false; break } }; if ($ok) { $g.Add($s); $joined = $true } }
        if (-not $joined) { $g = New-Object 'System.Collections.Generic.List[string]'; $g.Add($s); $groups.Add($g) }
    }
    foreach ($g in $groups) {      # второй проход: более частые основы, обработанные раньше (общая фамилия)
        foreach ($s in $notable) { if ($g.Contains($s)) { continue }; $ok = $true; foreach ($m in @($g)) { if (-not (& $together $m $s)) { $ok = $false; break } }; if ($ok) { $g.Add($s) } }
    }
    $seenSets = @{}
    $groupList = foreach ($g in $groups) {
        $ordered = @($notable | Where-Object { $g.Contains($_) })
        $sig = $ordered -join '|'
        if ($seenSets.ContainsKey($sig)) { continue }
        $seenSets[$sig] = $true
        $docs = New-Object 'System.Collections.Generic.HashSet[int]'; $docs.UnionWith($sets[$ordered[0]])
        foreach ($s in $ordered) { $docs.IntersectWith($sets[$s]) }
        $label = ($ordered | ForEach-Object { ($surface[$_].GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key }) -join ' '
        [pscustomobject]@{ Label = $label; Stems = $ordered; Count = $docs.Count }
    }
    $groupList = @($groupList | Sort-Object Count -Descending | Select-Object -First 5)
    $cit = Find-Citrus $t.En
    $citStems = if ($cit) { Get-StemSet ($cit.All -join ' ') $anyWord } else { $null }
    $citMainStems = if ($cit -and $cit.Main) { Get-WordStems $cit.Main } else { '' }
    $varText = ($groupList | ForEach-Object {
        $mark = ''
        if ($citStems) { $allIn = $true; foreach ($s in $_.Stems) { if (-not $citStems.Contains($s)) { $allIn = $false } }; if ($allIn) { $mark = ' ✓' } }
        "$($_.Label) ($($_.Count))$mark"
    }) -join '; '
    $canonRu = if ($canon.ContainsKey($t.Cn)) { $canon[$t.Cn] } else { '' }
    $canonConflict = $canonRu -and $cit -and $cit.Main -and ((Get-WordStems $canonRu) -ne $citMainStems) -and -not ($cit.All | Where-Object { (Get-WordStems $_) -eq (Get-WordStems $canonRu) })
    $rows.Add([pscustomobject]@{
        Cn = $t.Cn; En = $t.En; Source = $t.Source; Category = $t.Category; Entries = $idx.Count; WithRu = $n
        InGlossary = $glossText.Contains('"' + $t.Cn + '"'); Canon = $canonRu
        Citrus = $(if ($cit) { "$($cit.Main) [$($cit.Key)]" } else { '' }); HasCitrus = [bool]$cit
        Groups = $groupList.Count; Variants = $varText; CanonConflict = [bool]$canonConflict
    })
}

# ---------------------------------------------------------------- отчёт
function Esc([string]$s) { $s.Replace('|', '\|') }
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine('# Варианты имён и терминов в target_ru (TASK-062)')
[void]$md.AppendLine('')
[void]$md.AppendLine("tools/NameVariants.ps1, $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Записей батчей $total, терминов $($terms.Count). Citrus: ``$CitrusRegistry``.")
[void]$md.AppendLine('Варианты — группы основ слов с заглавной буквы в target_ru записей с этим CN (число записей); ✓ — все слова группы есть среди names/aliases Citrus. Подсчёт грубый: в группы попадают и частые соседние слова.')
[void]$md.AppendLine('')
$conf = @($rows | Where-Object { $_.CanonConflict })
[void]$md.AppendLine("## 1. Citrus против канона TASK-036 ($($conf.Count))")
foreach ($r in $conf) { [void]$md.AppendLine("- $($r.Cn) / $($r.En): канон TASK-036 **$($r.Canon)**, Citrus **$($r.Citrus)**; у нас: $($r.Variants)") }
[void]$md.AppendLine('')
$nameCats = @('character', 'location', 'organization', 'deity', 'pathway_sequence', 'lore', 'termfix', 'citrus', 'name', 'place', 'faction')
$noCit = @($rows | Where-Object { -not $_.HasCitrus -and -not $_.Canon -and $_.Groups -ge 2 -and ($nameCats -contains $_.Category -or $_.Source -like 'termfixes*') } | Sort-Object Entries -Descending)
[void]$md.AppendLine("## 2. Нет у Citrus и нет канона, но у нас ≥ 2 варианта ($($noCit.Count))")
foreach ($r in $noCit) { [void]$md.AppendLine("- $($r.Cn) / $($r.En) [$($r.Source)], записей $($r.Entries): $($r.Variants)") }
[void]$md.AppendLine('')
[void]$md.AppendLine('## 3. Все термины (сначала ≥ 2 вариантов)')
[void]$md.AppendLine('')
[void]$md.AppendLine('| CN | EN | Источник | В глоссарии | Канон TASK-036 | Citrus | Записей | Групп | Варианты у нас |')
[void]$md.AppendLine('|---|---|---|---|---|---|---|---|---|')
foreach ($r in ($rows | Sort-Object @{ Expression = { if ($_.Groups -ge 2) { 0 } else { 1 } } }, @{ Expression = { $_.Entries }; Descending = $true })) {
    [void]$md.AppendLine("| $(Esc $r.Cn) | $(Esc $r.En) | $($r.Source) | $(if ($r.InGlossary) { 'да' } else { '' }) | $(Esc $r.Canon) | $(Esc $r.Citrus) | $($r.Entries) | $($r.Groups) | $(Esc $r.Variants) |")
}
[void]$md.AppendLine('')
[void]$md.AppendLine("## 4. TermFixes без CN ($($fixNoCn.Count))")
foreach ($x in $fixNoCn) { [void]$md.AppendLine("- $x") }
New-Item -ItemType Directory -Path (Split-Path $OutFile) -Force | Out-Null
[IO.File]::WriteAllText($OutFile, $md.ToString().Replace("`r`n", "`n"), $utf8)
Write-Host ("Терминов {0}: с ≥2 вариантами {1}, с Citrus {2}, в нашем глоссарии {3}; конфликтов с каноном {4}; без Citrus с разнобоем {5}" -f $rows.Count, @($rows | Where-Object { $_.Groups -ge 2 }).Count, @($rows | Where-Object { $_.HasCitrus }).Count, @($rows | Where-Object { $_.InGlossary }).Count, $conf.Count, $noCit.Count)
Write-Host "Отчёт: $OutFile"
