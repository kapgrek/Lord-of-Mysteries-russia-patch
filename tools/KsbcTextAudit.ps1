# TASK-061: сверка текста KSBC, выгруженного из игры дампером AbsruKsbcDump.lua, с батчами перевода.
#
# 1. Копирует Saved\Mods\logs\ksbc\ ИЗ папки игры в reference\ksbc_dump\<билд>\raw\ (игру только читает).
# 2. Читает ksbc_text-*.jsonl и ksbc_dialogue_loaded-*.jsonl: {"t":таблица,"r":строка,"f":поле,"s":текст}.
# 3. Сверяет уникальные тексты с батчами той же семантикой, что tools\StringDbOffline.ps1
#    (копия логики ShardCompiler.cs + рантайм lookupGeminiText: точно / \r\n / обрезка / без обёртки тегов /
#    хвостовая пунктуация / скобки; близость >= -Similarity как orange).
# 4. Пишет summary.json, REPORT.md (по таблицам и полям), groups\{green,yellow,orange,red}.json.
#
# Группы (по уникальному тексту): green — есть перевод; yellow — ключ есть, target_ru пуст;
# orange — точного нет, есть похожая строка с переводом; red — ничего.
#
# -Emit <batch_NNN_*.json>: дописать строки групп -EmitGroups (по умолчанию red) в батч
#   {id, source_cn, ref_en, target_ru:""}; -Tables ограничивает таблицы, -Limit — число строк.
#   ref_en берётся из словарей squid 2.8.4 (tools/lib/EnglishRef.ps1, TASK-062), иначе "".
# Батчи читает только этот скрипт; агенту — только сводка (TASK-019).
#
# Примеры:
#   powershell -File tools\KsbcTextAudit.ps1 -Build 2356988
#   powershell -File tools\KsbcTextAudit.ps1 -Build 2356988 -NoCopy
#   powershell -File tools\KsbcTextAudit.ps1 -Build 2356988 -NoCopy -Emit batch_054_ksbc_p1.json -Tables CutSceneDialogData -Limit 800
param(
    [Parameter(Mandatory = $true)][string]$Build,
    [string]$GameDir = 'D:\Games\GMZZLauncher\Game\C7',
    [switch]$NoCopy,
    [string]$InputDir = '',                 # вместо reference\ksbc_dump\<билд>\raw (например, мок-выгрузка)
    [double]$Similarity = 0.85,
    [string]$Emit = '',
    [string[]]$EmitGroups = @('red'),
    [string[]]$Tables = @(),
    [int]$Limit = 0
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$utf8 = New-Object System.Text.UTF8Encoding($false)
$ordinal = [StringComparer]::Ordinal
$root = Split-Path -Parent $PSScriptRoot
$baseDir = Join-Path $root "reference\ksbc_dump\$Build"
$rawDir = $(if ($InputDir) { $InputDir } else { Join-Path $baseDir 'raw' })
$batchesDir = Join-Path $root 'source\translation_batches'
# Маркеры TASK-061: реплики, которых не было ни в StringDB, ни в батчах
$markers = @('连本带利', '普通的酒吧', '找人问问吧', '这种爱好', '魔术师')
# powershell -File передаёт "a,b" одной строкой
$EmitGroups = @($EmitGroups | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Tables = @($Tables | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

function Format-Json([string]$s) {
    if ($null -eq $s) { return 'null' }
    $sb = New-Object System.Text.StringBuilder ($s.Length + 2)
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            "`n" { [void]$sb.Append('\n') }
            "`r" { [void]$sb.Append('\r') }
            "`t" { [void]$sb.Append('\t') }
            default { if ([int]$ch -lt 32) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) } }
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}
function Expand-Json([string]$s) {
    return [regex]::Replace($s, '\\(u[0-9a-fA-F]{4}|.)', {
        param($m) $c = $m.Groups[1].Value
        switch -CaseSensitive ($c) { 'n' { "`n" } 'r' { "`r" } 't' { "`t" } '"' { '"' } '\' { '\' } '/' { '/' }
            default { if ($c.Length -eq 5) { [string][char][Convert]::ToInt32($c.Substring(1), 16) } else { $c } } }
    })
}

# ============================== 1. Копия из игры ==============================
if (-not $NoCopy -and -not $InputDir) {
    $src = Join-Path $GameDir 'Saved\Mods\logs\ksbc'
    if (-not (Test-Path -LiteralPath $src)) { throw "Нет $src — дампер ещё ничего не записал (KsbcTextDump = true в absoluteru_dev.lua, вход в мир)." }
    $gameFull = [IO.Path]::GetFullPath($GameDir).TrimEnd('\') + '\'
    if ([IO.Path]::GetFullPath($rawDir).StartsWith($gameFull, [StringComparison]::OrdinalIgnoreCase)) { throw "Запись в папку игры запрещена: $rawDir" }
    New-Item -ItemType Directory -Force $rawDir | Out-Null
    $copied = 0
    foreach ($f in Get-ChildItem -LiteralPath $src -File) {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $rawDir $f.Name) -Force   # чтение из игры, запись в reference
        $copied++
    }
    Write-Host "Скопировано из игры: $copied файлов -> $rawDir"
}
if (-not (Test-Path -LiteralPath $rawDir)) { throw "Нет $rawDir" }

# ============================== 2. Чтение выгрузки ==============================
$recRe = [regex]'^\{"t":"((?:\\.|[^"\\])*)","r":"((?:\\.|[^"\\])*)","f":"((?:\\.|[^"\\])*)","s":"((?:\\.|[^"\\])*)"\}$'
$uniq = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)   # текст -> @{ rows; tables; where; fields }
$files = @(Get-ChildItem -LiteralPath $rawDir -File | Where-Object { $_.Name -like 'ksbc_text-*.jsonl' -or $_.Name -like 'ksbc_dialogue_loaded-*.jsonl' } | Sort-Object Name)
# Части старше текущего прогона: дампер пишет с 001 заново (новая версия, KsbcTextDumpRestart), а
# лишние старые части остаются в папке. Последняя часть прогона — part= в ksbc_progress.txt.
$lastPart = 0
$progPath = Join-Path $rawDir 'ksbc_progress.txt'
if (Test-Path -LiteralPath $progPath) {
    $pm = [regex]::Match([IO.File]::ReadAllText($progPath, $utf8), '(?m)^part=(\d+)')
    if ($pm.Success) { $lastPart = [int]$pm.Groups[1].Value }
}
$staleParts = @($files | Where-Object { $lastPart -gt 0 -and $_.Name -match '^ksbc_text-(\d+)\.jsonl$' -and [int]$Matches[1] -gt $lastPart })
if ($staleParts.Count -gt 0) {
    Write-Host ("Пропущены части старого прогона (после part={0}): {1}" -f $lastPart, (($staleParts | ForEach-Object Name) -join ', '))
    $files = @($files | Where-Object { $staleParts -notcontains $_ })
}
if ($files.Count -eq 0) { throw "В $rawDir нет ksbc_text-*.jsonl" }
$records = 0; $badLines = 0
foreach ($f in $files) {
    foreach ($line in [IO.File]::ReadLines($f.FullName, $utf8)) {
        if (-not $line) { continue }
        $m = $recRe.Match($line)
        if (-not $m.Success) { $badLines++; continue }
        $records++
        $t = Expand-Json $m.Groups[1].Value; $r = Expand-Json $m.Groups[2].Value
        $fld = Expand-Json $m.Groups[3].Value; $s = Expand-Json $m.Groups[4].Value
        if (-not $uniq.ContainsKey($s)) {
            $uniq[$s] = @{ rows = 0; tables = (New-Object 'System.Collections.Generic.List[string]'); where = "$t#$r.$fld";
                fields = (New-Object 'System.Collections.Generic.List[string]') }
        }
        $u = $uniq[$s]; $u.rows++
        if (-not $u.tables.Contains($t)) { $u.tables.Add($t) }
        # шаблон поля: номера элементов массивов -> #
        $fp = $t + '.' + [regex]::Replace($fld, '(?<=^|\.)\d+(?=\.|$)', '#')
        if ($u.fields.Count -lt 8 -and -not $u.fields.Contains($fp)) { $u.fields.Add($fp) }
    }
}
Write-Host ("Выгрузка: файлов {0}, записей {1}, уникальных текстов {2}, нераспознанных строк {3}" -f $files.Count, $records, $uniq.Count, $badLines)

# ============================== 3. Батчи (копия логики StringDbOffline.ps1) ==============================
function Expand-JsonEscape([string]$s) {
    if ([string]::IsNullOrEmpty($s)) { return '' }
    return $s.Replace('\"', '"').Replace('\\', '\').Replace('\r', "`r").Replace('\n', "`n").Replace('\t', "`t").
        Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0027', "'").Replace('\u0026', '&')
}
function Get-TrimmedKey([string]$s) { return $s.Trim([char[]]@(' ', "`t", "`n", [char]11, [char]12, "`r")) }

$shard = New-Object 'System.Collections.Generic.Dictionary[string,string]' ($ordinal)
$batchKeyInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)
$batchCn = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)
$trimmedPending = New-Object 'System.Collections.Generic.List[object]'
$itemRegex = [regex]'"id"\s*:\s*"([^"]+)"\s*,\s*"source_cn"\s*:\s*"((?:\\"|[^"])*)"\s*,\s*"ref_en"\s*:\s*"((?:\\"|[^"])*)"\s*,\s*"target_ru"\s*:\s*"((?:\\"|[^"])*)"'
$batchFiles = 0; $batchItems = 0; $maxId = 0
$noRu = [string][char]1 + 'NO_RU' + [char]1
foreach ($file in Get-ChildItem -LiteralPath $batchesDir -Filter 'batch_*.json' | Sort-Object Name) {
    $batchFiles++
    $isBatch28 = $file.Name -like 'batch_028*'
    $text = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8)
    foreach ($m in $itemRegex.Matches($text)) {
        $batchItems++
        $id = $m.Groups[1].Value
        $n = 0; if ([int]::TryParse($id, [ref]$n) -and $n -gt $maxId) { $maxId = $n }
        $cn = Expand-JsonEscape $m.Groups[2].Value
        $en = Expand-JsonEscape $m.Groups[3].Value
        $ru = Expand-JsonEscape $m.Groups[4].Value
        $info = @{ batch = $file.BaseName; id = $id; ru = $ru; cn = $cn }
        if ($cn) {
            $shard[$cn] = $(if ($ru) { $ru } else { $noRu })
            if (-not $batchKeyInfo.ContainsKey($cn) -or $ru) { $batchKeyInfo[$cn] = $info }
            if (-not $batchCn.ContainsKey($cn) -or $ru) { $batchCn[$cn] = $info }
            $t = Get-TrimmedKey $cn
            if ($t -and $t -ne $cn) { $trimmedPending.Add(@($t, $cn)) }
        }
        if ($en -and $ru) {
            if ($isBatch28 -or -not $shard.ContainsKey($en)) { $shard[$en] = $ru }
            if (-not $batchKeyInfo.ContainsKey($en)) { $batchKeyInfo[$en] = $info }
            $t = Get-TrimmedKey $en
            if ($t -and $t -ne $en) { $trimmedPending.Add(@($t, $en)) }
        } elseif ($en -and -not $batchKeyInfo.ContainsKey($en)) { $batchKeyInfo[$en] = $info }
    }
}
foreach ($pair in $trimmedPending) {
    if (-not $shard.ContainsKey($pair[0]) -and $shard.ContainsKey($pair[1])) { $shard[$pair[0]] = Get-TrimmedKey $shard[$pair[1]] }
}
$compilerText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ShardCompiler.cs'), $utf8)
$aliasBlock = [regex]::Match($compilerText, '(?s)var explicitAliases = new Dictionary<string, string> \{(.*?)\n\s*\};')
$aliasCount = 0
foreach ($m in [regex]::Matches($aliasBlock.Groups[1].Value, '\{\s*"((?:\\.|[^"\\])*)"\s*,\s*"((?:\\.|[^"\\])*)"\s*\}')) {
    $k = $m.Groups[1].Value.Replace('\"', '"').Replace('\n', "`n").Replace('\r', "`r").Replace('\\', '\')
    $v = $m.Groups[2].Value.Replace('\"', '"').Replace('\n', "`n").Replace('\r', "`r").Replace('\\', '\')
    $shard[$k] = $v; $aliasCount++
}
function Find-ShardTranslation([string]$value, [int]$depth = 0) {
    if ([string]::IsNullOrEmpty($value) -or $depth -gt 8) { return $null }
    if ($shard.ContainsKey($value)) { return $shard[$value] }
    if ($value.Contains("`r")) {
        $normalized = $value.Replace("`r`n", "`n").Replace("`r", "`n")
        if ($shard.ContainsKey($normalized)) { return $shard[$normalized] }
        $t = Get-TrimmedKey $normalized
        if ($t -and $shard.ContainsKey($t)) { return $shard[$t] }
    }
    $t = Get-TrimmedKey $value
    if ($t -and $t -ne $value -and $shard.ContainsKey($t)) { return $shard[$t] }
    $m = [regex]::Match($value, '^(<[^>]+>)(.*?)(</>)$', 'Singleline')
    if ($m.Success -and $m.Groups[2].Value) {
        $r = Find-ShardTranslation $m.Groups[2].Value ($depth + 1)
        if ($null -ne $r) { return $m.Groups[1].Value + $r + '</>' }
    }
    $m = [regex]::Match($value, '^(.*?)([:：\-\?\.]+)[ \t\n\r\v\f]*$', 'Singleline')
    if ($m.Success -and $m.Groups[1].Value) {
        $r = Find-ShardTranslation $m.Groups[1].Value ($depth + 1)
        if ($null -ne $r) { return $r + $m.Groups[2].Value }
    }
    $m = [regex]::Match($value, '^([\[\{\(【])(.*?)([\]\}\)】])$', 'Singleline')
    if ($m.Success -and $m.Groups[2].Value) {
        $r = Find-ShardTranslation $m.Groups[2].Value ($depth + 1)
        if ($null -ne $r) { return $m.Groups[1].Value + $r + $m.Groups[3].Value }
    }
    return $null
}
$cjkRegex = New-Object regex '[\u3400-\u9fff\uf900-\ufaff]', 'Compiled'

if (-not ('AbsruSim' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
public static class AbsruSim {
    static List<string> cands = new List<string>();
    static Dictionary<int, List<int>> idx = new Dictionary<int, List<int>>();
    static int Bg(string s, int i) { return (s[i] << 16) | s[i + 1]; }
    public static void Add(string s) {
        int id = cands.Count; cands.Add(s);
        var seen = new HashSet<int>();
        for (int i = 0; i + 1 < s.Length; i++) { int b = Bg(s, i); if (!seen.Add(b)) continue;
            List<int> l; if (!idx.TryGetValue(b, out l)) { l = new List<int>(); idx[b] = l; } l.Add(id); }
    }
    public static int Lev(string a, string b, int max) {
        int n = a.Length, m = b.Length; if (Math.Abs(n - m) > max) return max + 1;
        var prev = new int[m + 1]; var cur = new int[m + 1];
        for (int j = 0; j <= m; j++) prev[j] = j;
        for (int i = 1; i <= n; i++) {
            int lo = Math.Max(1, i - max), hi = Math.Min(m, i + max);
            cur[0] = i; if (lo > 1) cur[lo - 1] = max + 1;
            int best = max + 1;
            for (int j = lo; j <= hi; j++) {
                int c = a[i - 1] == b[j - 1] ? prev[j - 1] : prev[j - 1] + 1;
                int d = (j < i + max ? prev[j] : max + 1) + 1; if (d < c) c = d;
                int e = cur[j - 1] + 1; if (e < c) c = e;
                cur[j] = c; if (c < best) best = c;
            }
            if (hi < m) cur[hi + 1] = max + 1;
            if (best > max) return max + 1;
            var t = prev; prev = cur; cur = t;
        }
        return prev[m];
    }
    public static int Best(string s, double thr, out double sim) {
        sim = 0; if (s.Length < 2) return -1;
        var cnt = new Dictionary<int, int>();
        var seen = new HashSet<int>();
        for (int i = 0; i + 1 < s.Length; i++) { int b = Bg(s, i); if (!seen.Add(b)) continue;
            List<int> l; if (!idx.TryGetValue(b, out l)) continue;
            if (l.Count > 20000) continue;
            foreach (int id in l) { int c; cnt.TryGetValue(id, out c); cnt[id] = c + 1; } }
        int nb = seen.Count;
        var top = new List<KeyValuePair<int, int>>();
        foreach (var kv in cnt) {
            string c = cands[kv.Key];
            if (c.Length < s.Length * thr || s.Length < c.Length * thr) continue;
            if (2.0 * kv.Value / (nb + Math.Max(1, c.Length - 1)) < thr - 0.25) continue;
            top.Add(kv);
        }
        top.Sort((x, y) => y.Value.CompareTo(x.Value));
        int bestId = -1;
        for (int k = 0; k < top.Count && k < 12; k++) {
            string c = cands[top[k].Key];
            int maxLen = Math.Max(c.Length, s.Length);
            int maxD = (int)Math.Floor(maxLen * (1 - thr));
            int d = Lev(s, c, maxD);
            if (d <= maxD) { double sm = 1.0 - (double)d / maxLen; if (sm > sim) { sim = sm; bestId = top[k].Key; } }
        }
        return bestId;
    }
}
'@
}

# ============================== 4. Классификация ==============================
$group = New-Object 'System.Collections.Generic.Dictionary[string,string]' ($ordinal)
$unmatched = New-Object 'System.Collections.Generic.List[string]'
foreach ($cn in $uniq.Keys) {
    $r = Find-ShardTranslation $cn
    if ($null -ne $r) {
        if ($r.Length -gt 0 -and $r.IndexOf($noRu, [StringComparison]::Ordinal) -lt 0) { $group[$cn] = 'green' } else { $group[$cn] = 'yellow' }
    } else { $unmatched.Add($cn) }
}
Write-Host ("Точных совпадений: {0}; без совпадения: {1}. Ищу похожие (порог {2})..." -f ($uniq.Count - $unmatched.Count), $unmatched.Count, $Similarity)
$candList = New-Object 'System.Collections.Generic.List[string]'
foreach ($kv in $batchCn.GetEnumerator()) {
    if ($kv.Value.ru) { [AbsruSim]::Add($kv.Key); $candList.Add($kv.Key) }
}
$orangeInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)
foreach ($cn in $unmatched) {
    $sim = 0.0
    $bi = [AbsruSim]::Best($cn, $Similarity, [ref]$sim)
    if ($bi -ge 0) { $group[$cn] = 'orange'; $orangeInfo[$cn] = @{ old = $candList[$bi]; sim = $sim } }
    else { $group[$cn] = 'red' }
}

# ============================== 5. Подсчёт ==============================
$groups = 'green', 'yellow', 'orange', 'red'
$cntU = @{}; $cntR = @{}; $chars = @{}; $cjk = @{}
foreach ($g in $groups) { $cntU[$g] = 0; $cntR[$g] = 0; $chars[$g] = 0; $cjk[$g] = 0 }
$perTable = @{}
$perField = @{}
foreach ($kv in $uniq.GetEnumerator()) {
    $g = $group[$kv.Key]
    $cntU[$g]++; $cntR[$g] += $kv.Value.rows; $chars[$g] += $kv.Key.Length; $cjk[$g] += $cjkRegex.Matches($kv.Key).Count
    foreach ($t in $kv.Value.tables) {
        if (-not $perTable.ContainsKey($t)) { $perTable[$t] = @{ uniq = 0; green = 0; yellow = 0; orange = 0; red = 0; cjk_todo = 0 } }
        $row = $perTable[$t]; $row.uniq++; $row[$g]++
        if ($g -ne 'green') { $row.cjk_todo += $cjkRegex.Matches($kv.Key).Count }
    }
    if ($g -ne 'green') {
        foreach ($fp in $kv.Value.fields) {
            if (-not $perField.ContainsKey($fp)) { $perField[$fp] = @{ todo = 0; red = 0 } }
            $perField[$fp].todo++; if ($g -eq 'red') { $perField[$fp].red++ }
        }
    }
}

# ============================== 6. Файлы ==============================
New-Item -ItemType Directory -Force $baseDir | Out-Null
$gDir = Join-Path $baseDir 'groups'
New-Item -ItemType Directory -Force $gDir | Out-Null
$writers = @{}
foreach ($g in $groups) {
    $w = New-Object IO.StreamWriter((Join-Path $gDir "$g.json"), $false, $utf8)
    $w.Write("[")
    $writers[$g] = @{ w = $w; n = 0 }
}
foreach ($kv in $uniq.GetEnumerator()) {
    $cn = $kv.Key; $g = $group[$cn]; $o = $writers[$g]
    $line = '{"cn": ' + (Format-Json $cn) + ', "rows": ' + $kv.Value.rows + ', "tables": [' + (($kv.Value.tables | ForEach-Object { Format-Json $_ }) -join ', ') + '], "where": ' + (Format-Json $kv.Value.where)
    if ($g -eq 'green' -or $g -eq 'yellow') {
        $bi = $null
        if ($batchKeyInfo.ContainsKey($cn)) { $bi = $batchKeyInfo[$cn] } elseif ($batchKeyInfo.ContainsKey((Get-TrimmedKey $cn))) { $bi = $batchKeyInfo[(Get-TrimmedKey $cn)] }
        if ($bi) { $line += ', "batch": ' + (Format-Json $bi.batch) + ', "id": ' + (Format-Json $bi.id) }
    }
    if ($g -eq 'orange') {
        $oi = $orangeInfo[$cn]; $bi = $batchCn[$oi.old]
        $line += ', "similarity": ' + ([Math]::Round($oi.sim, 4)).ToString([Globalization.CultureInfo]::InvariantCulture) +
            ', "old_cn": ' + (Format-Json $oi.old) + ', "old_target_ru": ' + (Format-Json $bi.ru) + ', "batch": ' + (Format-Json $bi.batch) + ', "id": ' + (Format-Json $bi.id)
    }
    $line += '}'
    $o.w.Write($(if ($o.n++) { ",`n " } else { "`n " }) + $line)
}
foreach ($g in $groups) { $writers[$g].w.Write("`n]`n"); $writers[$g].w.Close() }

function Pct($a, $b) { if ($b -eq 0) { return '0.0' }; return ([Math]::Round(100.0 * $a / $b, 1)).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) }
$total = $uniq.Count
$doneText = $(if (Test-Path (Join-Path $rawDir 'ksbc_done.txt')) { [IO.File]::ReadAllText((Join-Path $rawDir 'ksbc_done.txt'), $utf8).Trim() } else { '' })
$progText = $(if (Test-Path (Join-Path $rawDir 'ksbc_progress.txt')) { [IO.File]::ReadAllText((Join-Path $rawDir 'ksbc_progress.txt'), $utf8).Trim() } else { '' })
$probeText = $(if (Test-Path (Join-Path $rawDir 'ksbc_probe.txt')) { [IO.File]::ReadAllText((Join-Path $rawDir 'ksbc_probe.txt'), $utf8).Trim() } else { '' })
$errText = $(if (Test-Path (Join-Path $rawDir 'ksbc_error.txt')) { [IO.File]::ReadAllText((Join-Path $rawDir 'ksbc_error.txt'), $utf8).Trim() } else { '' })

$md = New-Object System.Collections.Generic.List[string]
$md.Add("# Аудит текста KSBC, билд $Build (TASK-061)")
$md.Add('')
$md.Add("Источник: ``$rawDir``, файлов $($files.Count), записей $records, уникальных текстов $total, нераспознанных строк $badLines.")
$md.Add("Батчи: $batchFiles файлов, $batchItems записей, explicitAliases $aliasCount. Порог близости $Similarity.")
$md.Add('')
$md.Add('## Статус дампера')
$md.Add($(if ($doneText) { 'Обход завершён (`ksbc_done.txt`).' } else { '**`ksbc_done.txt` нет — обход не завершён, данные неполные.**' }))
$md.Add('')
$md.Add('```'); foreach ($l in (($doneText, $progText) | Where-Object { $_ })) { $md.Add($l) }; $md.Add('```')
if ($errText) { $md.Add(''); $md.Add('Ошибки (`ksbc_error.txt`):'); $md.Add('```'); $md.Add($errText); $md.Add('```') }
if ($probeText) { $md.Add(''); $md.Add('<details><summary>ksbc_probe.txt</summary>'); $md.Add(''); $md.Add('```'); $md.Add($probeText); $md.Add('```'); $md.Add('</details>') }
$md.Add('')
$md.Add('## Итог по группам (уникальные тексты)')
$md.Add('| группа | уник | % | записей | символов | CJK |')
$md.Add('|---|---:|---:|---:|---:|---:|')
foreach ($g in $groups) { $md.Add("| $g | $($cntU[$g]) | $(Pct $cntU[$g] $total) | $($cntR[$g]) | $($chars[$g]) | $($cjk[$g]) |") }
$md.Add('')
$md.Add('## Маркеры TASK-061')
foreach ($mk in $markers) {
    $hits = @($uniq.Keys | Where-Object { $_.Contains($mk) })
    if ($hits.Count -eq 0) { $md.Add("- ``$mk`` — **не найдено**") }
    else { foreach ($h in ($hits | Select-Object -First 3)) { $md.Add("- ``$mk`` — $($group[$h]), ``$($uniq[$h].where)``") } }
}
$md.Add('')
$md.Add('## По таблицам (сортировка по red)')
$md.Add('| таблица | уник | green | yellow | orange | red | CJK к переводу |')
$md.Add('|---|---:|---:|---:|---:|---:|---:|')
foreach ($kv in ($perTable.GetEnumerator() | Sort-Object { $_.Value.red }, { $_.Value.uniq } -Descending)) {
    $r = $kv.Value
    $md.Add("| $($kv.Key) | $($r.uniq) | $($r.green) | $($r.yellow) | $($r.orange) | $($r.red) | $($r.cjk_todo) |")
}
$md.Add('')
$md.Add('## Поля с непереведённым текстом (топ 60, номера элементов = #)')
$md.Add('| поле | не green | из них red |')
$md.Add('|---|---:|---:|')
foreach ($kv in ($perField.GetEnumerator() | Sort-Object { $_.Value.todo } -Descending | Select-Object -First 60)) {
    $md.Add("| $($kv.Key) | $($kv.Value.todo) | $($kv.Value.red) |")
}
$md.Add('')
$md.Add('Списки строк: `groups\red.json`, `groups\orange.json`, `groups\yellow.json`, `groups\green.json`.')
[IO.File]::WriteAllText((Join-Path $baseDir 'REPORT.md'), ($md -join "`n") + "`n", $utf8)

$sj = New-Object System.Text.StringBuilder
[void]$sj.Append("{`n  `"build`": " + (Format-Json $Build) + ",`n  `"similarity`": " + $Similarity.ToString([Globalization.CultureInfo]::InvariantCulture) +
    ",`n  `"files`": $($files.Count),`n  `"records`": $records,`n  `"unique`": $total,`n  `"bad_lines`": $badLines,`n  `"dump_done`": $(if ($doneText) { 'true' } else { 'false' })")
foreach ($g in $groups) { [void]$sj.Append(",`n  `"$g`": { `"unique`": $($cntU[$g]), `"rows`": $($cntR[$g]), `"chars`": $($chars[$g]), `"cjk`": $($cjk[$g]) }") }
[void]$sj.Append(",`n  `"tables`": {")
$i = 0
foreach ($kv in ($perTable.GetEnumerator() | Sort-Object Name)) {
    $r = $kv.Value
    [void]$sj.Append($(if ($i++) { ',' } else { '' }) + "`n    " + (Format-Json $kv.Key) + ": { `"unique`": $($r.uniq), `"green`": $($r.green), `"yellow`": $($r.yellow), `"orange`": $($r.orange), `"red`": $($r.red), `"cjk_todo`": $($r.cjk_todo) }")
}
[void]$sj.Append("`n  }`n}`n")
[IO.File]::WriteAllText((Join-Path $baseDir 'summary.json'), $sj.ToString(), $utf8)

foreach ($g in $groups) { Write-Host ("{0,-6} уник {1,7} ({2,5}%)  записей {3,7}  CJK {4,9}" -f $g, $cntU[$g], (Pct $cntU[$g] $total), $cntR[$g], $cjk[$g]) }
foreach ($mk in $markers) {
    $hit = $uniq.Keys | Where-Object { $_.Contains($mk) } | Select-Object -First 1
    Write-Host ("маркер {0}: {1}" -f $mk, $(if ($hit) { "$($group[$hit]) $($uniq[$hit].where)" } else { 'НЕ НАЙДЕН' }))
}
Write-Host "Дампер завершён: $(if ($doneText) { 'да' } else { 'НЕТ (нет ksbc_done.txt)' })"
Write-Host "-> $baseDir\REPORT.md, summary.json, groups\*.json"

# ============================== 7. -Emit ==============================
if ($Emit) {
    if ($Emit -notmatch '^batch_\d{3}[A-Za-z0-9_]*\.json$') { throw "Имя батча должно быть batch_NNN_*.json: $Emit" }
    foreach ($g in $EmitGroups) { if ($g -notin @('red', 'orange', 'yellow')) { throw "-EmitGroups: только red, orange, yellow (не $g)" } }
    $path = Join-Path $batchesDir $Emit
    $nextId = $maxId + 1
    $recs = New-Object 'System.Collections.Generic.List[object]'
    $skipped = @{ known = 0; table = 0; nocjk = 0 }
    foreach ($kv in ($uniq.GetEnumerator() | Sort-Object { $_.Value.where })) {
        $cn = $kv.Key
        if ($group[$cn] -notin $EmitGroups) { continue }
        if ($Tables.Count -gt 0 -and -not ($kv.Value.tables | Where-Object { $_ -in $Tables })) { $skipped.table++; continue }
        if (-not $cjkRegex.IsMatch($cn)) { $skipped.nocjk++; continue }
        if ($shard.ContainsKey($cn)) { $skipped.known++; continue }   # yellow: ключ уже есть в батчах
        $recs.Add([pscustomobject]@{ id = ('{0:D6}' -f $nextId); source_cn = $cn; ref_en = '' })
        $nextId++
        if ($Limit -gt 0 -and $recs.Count -ge $Limit) { break }
    }
    Write-Host ("Emit: новых {0}; пропущено: ключ уже в батчах {1}, другая таблица {2}, без CJK {3}" -f $recs.Count, $skipped.known, $skipped.table, $skipped.nocjk)
    # TASK-062: ref_en из словарей squid 2.8.4 (tools/lib/EnglishRef.ps1), если они распакованы в reference/.
    $enFilled = 0
    if ($recs.Count -gt 0) {
        . (Join-Path $PSScriptRoot 'lib\EnglishRef.ps1')
        try { $enRef = Read-SquidDictionaries } catch { $enRef = $null; Write-Warning "ref_en не заполняется: $($_.Exception.Message)" }
        if ($enRef) {
            foreach ($rec in $recs) {
                $r = Find-SquidEnglish $enRef $rec.source_cn
                if ($r -and -not $r.Reject) { $rec.ref_en = $r.En; $enFilled++ }
            }
            Write-Host "ref_en из squid: $enFilled из $($recs.Count)"
        }
    }
    if ($recs.Count -gt 0) {
        $parts = New-Object 'System.Collections.Generic.List[string]'
        foreach ($rec in $recs) {
            $parts.Add("  {`n    `"id`": $(Format-Json $rec.id),`n    `"source_cn`": $(Format-Json $rec.source_cn),`n    `"ref_en`": $(Format-Json $rec.ref_en),`n    `"target_ru`": `"`"`n  }")
        }
        $body = $parts -join ",`n"
        if (Test-Path -LiteralPath $path) {
            $old = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Replace("`r`n", "`n").TrimEnd()
            if (-not $old.EndsWith(']')) { throw "Не JSON-массив: $path" }
            $head = $old.Substring(0, $old.Length - 1).TrimEnd()
            $text = $(if ($head -eq '[') { "[`n" + $body + "`n]`n" } else { $head + ",`n" + $body + "`n]`n" })
        } else {
            $text = "[`n" + $body + "`n]`n"
        }
        [IO.File]::WriteAllText($path, $text, $utf8)
        Write-Host "Записано $($recs.Count) строк в $Emit (id $($recs[0].id)…$($recs[-1].id))"
    } else { Write-Host 'Новых строк для записи нет.' }
}
