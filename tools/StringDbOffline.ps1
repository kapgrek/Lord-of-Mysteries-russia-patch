# TASK-060: офлайн-выгрузка StringDB игры (LuaJIT-байткод из паков) и сверка с батчами перевода.
#
# Шаг A (-Extract): reference\stringdb_offline\<билд>\pak\*.luac -> stringdb.json (модуль -> ключ -> CN).
#   .luac грузит LuaJIT (temp\luacheck\LuaRun.exe поверх OBS lua51.dll, память lua-runner-from-obs-luajit),
#   чанк возвращает { data = { [ключ] = "текст" } }.
# Шаг B (по умолчанию): stringdb.json + source\translation_batches -> groups\*.json + REPORT.md.
#   Сопоставление с батчами — копия логики tools\StringDbGaps.ps1 (= ShardCompiler.cs + рантайм lookupGeminiText):
#   разбор JSON регуляркой, EN-приоритет batch_028, обрезанные ключи, explicitAliases, Ordinal.
#
# Группы (по уникальной CN-строке):
#   green  — точное совпадение (через логику рантайма), target_ru непустой;
#   yellow — совпадение есть, перевода нет (target_ru пустой);
#   orange — совпадения нет, но в батчах есть строка с непустым target_ru с близостью >= -Similarity (1 - Левенштейн/макс.длина);
#   red    — ни точного, ни похожего;
#   white  — source_cn батчей, которых нет в выгрузке (считаются, ничего не удаляется);
#   blue   — ключи source\stringdb\stringdb_keys.json (рантайм-дамп) модулей StringDB, которых нет в выгрузке.
#
# Батчи читает только этот скрипт; агенту — только сводка (TASK-019, TASK-060).
#
# Примеры:
#   powershell -File tools\StringDbOffline.ps1 -Build 2356988 -Extract
#   powershell -File tools\StringDbOffline.ps1 -Build 2356988
param(
    [Parameter(Mandatory = $true)][string]$Build,
    [switch]$Extract,
    [double]$Similarity = 0.85,
    [string]$HotpatchNote = ''      # строка в отчёт о хотпатче kscache (откуда файлы)
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$utf8 = New-Object System.Text.UTF8Encoding($false)
$ordinal = [StringComparer]::Ordinal
$root = Split-Path -Parent $PSScriptRoot
$baseDir = Join-Path $root "reference\stringdb_offline\$Build"
$pakDir = Join-Path $baseDir 'pak'
$jsonPath = Join-Path $baseDir 'stringdb.json'
$batchesDir = Join-Path $root 'source\translation_batches'
$keysPath = Join-Path $root 'source\stringdb\stringdb_keys.json'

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

# ============================== Шаг A: байткод -> stringdb.json ==============================
if ($Extract) {
    $luaRun = Join-Path $root 'temp\luacheck\LuaRun.exe'
    if (-not (Test-Path $luaRun)) { throw "Нет $luaRun — пересобрать по памяти lua-runner-from-obs-luajit (OBS lua51.dll + csc)." }
    $work = Join-Path $root 'temp\stringdb_offline'
    New-Item -ItemType Directory -Force $work | Out-Null
    $luaScript = Join-Path $work 'dump.lua'
    # LuaRun: arg[0] = скрипт, arg[1] = выход. TSV: модуль \t ключ \t текст; \ \t \n \r экранируются.
    $lua = @'
local out = assert(io.open(arg[1], "wb"))
local function esc(s) return (s:gsub("\\", "\\\\"):gsub("\t", "\\t"):gsub("\n", "\\n"):gsub("\r", "\\r")) end
local function key(k)
  if type(k) == "number" then
    if k == math.floor(k) and math.abs(k) < 2^53 then return string.format("%.0f", k) end
    return string.format("%.17g", k)
  end
  return tostring(k)
end
local function walk(mod, prefix, t, depth)
  for k, v in pairs(t) do
    local kk = prefix == "" and key(k) or (prefix .. "." .. key(k))
    if type(v) == "string" then out:write(mod, "\t", esc(kk), "\t", esc(v), "\n")
    elseif type(v) == "table" and depth < 6 then walk(mod, kk, v, depth + 1)
    else out:write("#OTHER\t", mod, "\t", esc(kk), "\t", type(v), "\n") end
  end
end
for i = 2, #arg, 2 do
  local mod, path = arg[i], arg[i + 1]
  local f, err = loadfile(path)
  if not f then out:write("#FAIL\t", mod, "\t", tostring(err), "\n")
  else
    local ok, r = pcall(f)
    if not ok then out:write("#FAIL\t", mod, "\t", tostring(r), "\n")
    elseif type(r) ~= "table" then out:write("#FAIL\t", mod, "\treturned ", type(r), "\n")
    else
      local d = (type(r.data) == "table") and r.data or r
      walk(mod, "", d, 0)
    end
  end
end
out:close()
'@
    [IO.File]::WriteAllText($luaScript, $lua, $utf8)
    $tsv = Join-Path $work "stringdb_$Build.tsv"
    $luaArgs = @($luaScript, $tsv)
    $files = Get-ChildItem -LiteralPath $pakDir -Filter '*.luac' | Sort-Object Name
    foreach ($f in $files) {
        $mod = $(if ($f.BaseName -like 'StringDB_CN_Data*') { 'Data.Excel.LanguageData.' + $f.BaseName }
                 elseif ($f.BaseName -eq 'Language_zhs') { 'Data.Config.StringConst.Language_zhs' }
                 elseif ($f.BaseName -eq 'Shared_language_zhs') { 'Shared.language_zhs' }
                 else { $f.BaseName })
        $luaArgs += @($mod, $f.FullName)
    }
    & $luaRun @luaArgs
    if ($LASTEXITCODE -ne 0) { throw "LuaRun завершился с кодом $LASTEXITCODE" }

    $modules = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ($ordinal)
    $fails = @(); $others = 0
    foreach ($line in [IO.File]::ReadAllLines($tsv, $utf8)) {
        if ($line.StartsWith('#FAIL')) { $fails += $line; continue }
        if ($line.StartsWith('#OTHER')) { $others++; continue }
        $p = $line.Split("`t")
        $un = { param($x) [regex]::Replace($x, '\\(.)', { param($m) switch ($m.Groups[1].Value) { 't' { "`t" } 'n' { "`n" } 'r' { "`r" } default { $m.Groups[1].Value } } }) }
        if (-not $modules.ContainsKey($p[0])) { $modules[$p[0]] = New-Object 'System.Collections.Generic.SortedDictionary[string,string]' ($ordinal) }
        $modules[$p[0]][(& $un $p[1])] = (& $un $p[2])
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("{`n  `"game_build`": " + (Format-Json $Build) + ",`n  `"source`": `"pak`",`n  `"modules`": {")
    $mi = 0
    foreach ($m in $modules.Keys) {
        [void]$sb.Append($(if ($mi++) { ',' } else { '' }) + "`n    " + (Format-Json $m) + ': {')
        $ki = 0
        foreach ($kv in $modules[$m].GetEnumerator()) {
            [void]$sb.Append($(if ($ki++) { ',' } else { '' }) + "`n      " + (Format-Json $kv.Key) + ': ' + (Format-Json $kv.Value))
        }
        [void]$sb.Append("`n    }")
    }
    [void]$sb.Append("`n  }`n}`n")
    [IO.File]::WriteAllText($jsonPath, $sb.ToString(), $utf8)
    Write-Host ("Extract: файлов {0}, модулей {1}, строк {2}, не строк {3}, сбоев {4}" -f $files.Count, $modules.Count,
        ($modules.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum, $others, $fails.Count)
    foreach ($m in $modules.Keys) { Write-Host ("  {0}: {1}" -f $m, $modules[$m].Count) }
    foreach ($x in $fails) { Write-Host "  $x" }
    Write-Host "-> $jsonPath"
    exit 0
}

# ============================== Шаг B: сверка ==============================
if (-not (Test-Path $jsonPath)) { throw "Нет $jsonPath — сначала -Extract" }

# --- stringdb.json (формат, который пишет -Extract: одна пара на строку) ---
function Expand-Json([string]$s) {
    return [regex]::Replace($s, '\\(u[0-9a-fA-F]{4}|.)', {
        param($m) $c = $m.Groups[1].Value
        switch -CaseSensitive ($c) { 'n' { "`n" } 'r' { "`r" } 't' { "`t" } '"' { '"' } '\' { '\' } '/' { '/' }
            default { if ($c.Length -eq 5) { [string][char][Convert]::ToInt32($c.Substring(1), 16) } else { $c } } }
    })
}
$game = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)   # модуль -> List[(key,text)]
$cur = $null
$pairRe = [regex]'^      "((?:\\.|[^"\\])*)": "((?:\\.|[^"\\])*)",?$'
$modRe = [regex]'^    "((?:\\.|[^"\\])*)": \{$'
foreach ($line in [IO.File]::ReadLines($jsonPath, $utf8)) {
    $m = $pairRe.Match($line)
    if ($m.Success) { $cur.Add(@((Expand-Json $m.Groups[1].Value), (Expand-Json $m.Groups[2].Value))); continue }
    $m = $modRe.Match($line)
    if ($m.Success) { $cur = New-Object 'System.Collections.Generic.List[object]'; $game[$m.Groups[1].Value] = $cur }
}

# --- Батчи с семантикой ShardCompiler.cs (копия tools\StringDbGaps.ps1) ---
function Expand-JsonEscape([string]$s) {
    if ([string]::IsNullOrEmpty($s)) { return '' }
    return $s.Replace('\"', '"').Replace('\\', '\').Replace('\r', "`r").Replace('\n', "`n").Replace('\t', "`t").
        Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0027', "'").Replace('\u0026', '&')
}
function Get-TrimmedKey([string]$s) { return $s.Trim([char[]]@(' ', "`t", "`n", [char]11, [char]12, "`r")) }

$shard = New-Object 'System.Collections.Generic.Dictionary[string,string]' ($ordinal)
$batchKeyInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)
$batchCn = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)      # source_cn -> info (для white/orange)
$trimmedPending = New-Object 'System.Collections.Generic.List[object]'
$itemRegex = [regex]'"id"\s*:\s*"([^"]+)"\s*,\s*"source_cn"\s*:\s*"((?:\\"|[^"])*)"\s*,\s*"ref_en"\s*:\s*"((?:\\"|[^"])*)"\s*,\s*"target_ru"\s*:\s*"((?:\\"|[^"])*)"'
$batchFiles = 0; $batchItems = 0
$noRu = [string][char]1 + 'NO_RU' + [char]1
foreach ($file in Get-ChildItem -LiteralPath $batchesDir -Filter 'batch_*.json' | Sort-Object Name) {
    $batchFiles++
    $isBatch28 = $file.Name -like 'batch_028*'
    $text = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8)
    foreach ($m in $itemRegex.Matches($text)) {
        $batchItems++
        $id = $m.Groups[1].Value
        $cn = Expand-JsonEscape $m.Groups[2].Value
        $en = Expand-JsonEscape $m.Groups[3].Value
        $ru = Expand-JsonEscape $m.Groups[4].Value
        $info = @{ batch = $file.BaseName; id = $id; ru = $ru; cn = $cn }
        if ($cn) {
            # ShardCompiler кладёт сюда en при пустом ru; для сверки важно лишь «есть ли ru» -> метка $noRu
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

# --- Похожие строки: C# (биграммный индекс + Левенштейн с полосой) ---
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
    // returns index of best candidate with similarity >= thr, or -1; sim out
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
            // Dice по биграммам — грубый фильтр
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

# --- Уникальные строки игры ---
$uniq = New-Object 'System.Collections.Generic.Dictionary[string,object]' ($ordinal)   # cn -> @{ rows; mods(HashSet); first }
$rowsTotal = 0
foreach ($mod in $game.Keys) {
    foreach ($pair in $game[$mod]) {
        $cn = $pair[1]
        if ([string]::IsNullOrEmpty($cn)) { continue }
        $rowsTotal++
        if (-not $uniq.ContainsKey($cn)) { $uniq[$cn] = @{ rows = 0; mods = (New-Object 'System.Collections.Generic.List[string]'); where = "$mod#$($pair[0])" } }
        $u = $uniq[$cn]; $u.rows++
        if (-not $u.mods.Contains($mod)) { $u.mods.Add($mod) }
    }
}
Write-Host ("Игра: модулей {0}, строк таблиц {1}, уникальных {2}" -f $game.Count, $rowsTotal, $uniq.Count)

# --- Классификация ---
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
$sw = [Diagnostics.Stopwatch]::StartNew()
foreach ($cn in $unmatched) {
    $sim = 0.0
    $bi = [AbsruSim]::Best($cn, $Similarity, [ref]$sim)
    if ($bi -ge 0) { $group[$cn] = 'orange'; $orangeInfo[$cn] = @{ old = $candList[$bi]; sim = $sim } }
    else { $group[$cn] = 'red' }
}
Write-Host ("Похожие найдены за {0:n1} с" -f $sw.Elapsed.TotalSeconds)

# --- white / blue ---
$gameTrim = New-Object 'System.Collections.Generic.HashSet[string]' ($ordinal)
foreach ($cn in $uniq.Keys) { [void]$gameTrim.Add((Get-TrimmedKey $cn.Replace("`r`n", "`n"))) }
$white = New-Object 'System.Collections.Generic.List[object]'
foreach ($kv in $batchCn.GetEnumerator()) {
    if (-not $uniq.ContainsKey($kv.Key) -and -not $gameTrim.Contains((Get-TrimmedKey $kv.Key))) { $white.Add($kv.Value) }
}
$blue = New-Object 'System.Collections.Generic.List[object]'
$blueByMod = @{}
$keysRows = @{}
if (Test-Path $keysPath) {
    $kmod = $null; $inKeys = $false
    $gameModSets = @{}
    foreach ($mod in $game.Keys) { $hs = New-Object 'System.Collections.Generic.HashSet[string]' ($ordinal); foreach ($p in $game[$mod]) { [void]$hs.Add($p[1]) }; $gameModSets[$mod] = $hs }
    foreach ($line in [IO.File]::ReadLines($keysPath, $utf8)) {
        $m = [regex]::Match($line, '^    "([^"]+)": \{$')
        if ($m.Success) { $kmod = $m.Groups[1].Value; $inKeys = $false; continue }
        $m = [regex]::Match($line, '^      "rows": (\d+)')
        if ($m.Success) { $keysRows[$kmod] = [int]$m.Groups[1].Value; continue }
        if ($line -match '^      "keys": \[') { $inKeys = $true; continue }
        if (-not $inKeys -or $kmod -notlike '*StringDB_CN_Data*') { continue }
        $m = [regex]::Match($line, '^        "((?:\\.|[^"\\])*)",?$')
        if (-not $m.Success) { continue }
        $cn = Expand-Json $m.Groups[1].Value
        $inMod = $gameModSets.ContainsKey($kmod) -and $gameModSets[$kmod].Contains($cn)
        if (-not $inMod) {
            $elsewhere = $uniq.ContainsKey($cn)
            $blue.Add(@{ module = $kmod; cn = $cn; in_other_module = $elsewhere })
            if (-not $blueByMod.ContainsKey($kmod)) { $blueByMod[$kmod] = 0 }
            $blueByMod[$kmod]++
        }
    }
}

# --- Подсчёт ---
$groups = 'green', 'yellow', 'orange', 'red'
$cntU = @{}; $cntR = @{}; $chars = @{}; $cjk = @{}; $noCjk = @{}
foreach ($g in $groups) { $cntU[$g] = 0; $cntR[$g] = 0; $chars[$g] = 0; $cjk[$g] = 0; $noCjk[$g] = 0 }
foreach ($kv in $uniq.GetEnumerator()) {
    $g = $group[$kv.Key]
    $cntU[$g]++; $cntR[$g] += $kv.Value.rows; $chars[$g] += $kv.Key.Length
    $c = $cjkRegex.Matches($kv.Key).Count; $cjk[$g] += $c
    if ($c -eq 0) { $noCjk[$g]++ }
}
# Отдельно: только 38 модулей StringDB_CN_Data* (без Language_zhs)
$sdbU = @{}; $sdbR = @{}; $sdbCjk = @{}; $sdbNoCjk = @{}; $sdbChars = @{}
foreach ($g in $groups) { $sdbU[$g] = 0; $sdbR[$g] = 0; $sdbCjk[$g] = 0; $sdbNoCjk[$g] = 0; $sdbChars[$g] = 0 }
$sdbSeen = New-Object 'System.Collections.Generic.HashSet[string]' ($ordinal)
foreach ($mod in $game.Keys) {
    if ($mod -notlike '*StringDB_CN_Data*') { continue }
    foreach ($p in $game[$mod]) {
        if ([string]::IsNullOrEmpty($p[1])) { continue }
        $g = $group[$p[1]]; $sdbR[$g]++
        if ($sdbSeen.Add($p[1])) {
            $sdbU[$g]++; $sdbChars[$g] += $p[1].Length
            $c = $cjkRegex.Matches($p[1]).Count; $sdbCjk[$g] += $c; if ($c -eq 0) { $sdbNoCjk[$g]++ }
        }
    }
}
$sdbTotalU = $sdbSeen.Count; $sdbTotalR = 0; foreach ($g in $groups) { $sdbTotalR += $sdbR[$g] }
$perMod = [ordered]@{}
foreach ($mod in ($game.Keys | Sort-Object)) {
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ($ordinal)
    $row = @{ rows = 0; uniq = 0; green = 0; yellow = 0; orange = 0; red = 0; cjk_todo = 0 }
    foreach ($p in $game[$mod]) {
        if ([string]::IsNullOrEmpty($p[1])) { continue }
        $row.rows++
        if ($seen.Add($p[1])) { $row.uniq++; $g = $group[$p[1]]; $row[$g]++; if ($g -ne 'green') { $row.cjk_todo += $cjkRegex.Matches($p[1]).Count } }
    }
    $perMod[$mod] = $row
}

# --- groups/*.json ---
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
    $line = '{"cn": ' + (Format-Json $cn) + ', "rows": ' + $kv.Value.rows + ', "modules": [' + (($kv.Value.mods | ForEach-Object { Format-Json $_ }) -join ', ') + '], "where": ' + (Format-Json $kv.Value.where)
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
$sbw = New-Object System.Text.StringBuilder
[void]$sbw.Append('[')
$i = 0
foreach ($x in $white) { [void]$sbw.Append($(if ($i++) { ",`n " } else { "`n " }) + '{"cn": ' + (Format-Json $x.cn) + ', "target_ru": ' + (Format-Json $x.ru) + ', "batch": ' + (Format-Json $x.batch) + ', "id": ' + (Format-Json $x.id) + '}') }
[void]$sbw.Append("`n]`n"); [IO.File]::WriteAllText((Join-Path $gDir 'white.json'), $sbw.ToString(), $utf8)
$sbb = New-Object System.Text.StringBuilder
[void]$sbb.Append('[')
$i = 0
foreach ($x in $blue) { [void]$sbb.Append($(if ($i++) { ",`n " } else { "`n " }) + '{"module": ' + (Format-Json $x.module) + ', "cn": ' + (Format-Json $x.cn) + ', "in_other_module": ' + $(if ($x.in_other_module) { 'true' } else { 'false' }) + '}') }
[void]$sbb.Append("`n]`n"); [IO.File]::WriteAllText((Join-Path $gDir 'blue.json'), $sbb.ToString(), $utf8)

# --- summary.json (для REPORT.md и TASK) ---
$total = $uniq.Count
function Pct($a, $b) { if ($b -eq 0) { return '0.0' }; return ([Math]::Round(100.0 * $a / $b, 1)).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) }
$whiteTrans = ($white | Where-Object { $_.ru }).Count
$blueOther = ($blue | Where-Object { $_.in_other_module }).Count
$summaryLines = New-Object System.Collections.Generic.List[string]
$summaryLines.Add("Билд $Build; батчей $batchFiles, записей $batchItems, уникальных source_cn $($batchCn.Count), explicitAliases $aliasCount")
$summaryLines.Add("ВСЕ модули ($($game.Count)): строк таблиц $rowsTotal, уникальных $total")
foreach ($g in $groups) {
    $summaryLines.Add(("{0,-6} уник {1,7} ({2,5}%)  строк {3,7} ({4,5}%)  символов {5,9}  CJK {6,9}  без CJK {7}" -f $g, $cntU[$g], (Pct $cntU[$g] $total), $cntR[$g], (Pct $cntR[$g] $rowsTotal), $chars[$g], $cjk[$g], $noCjk[$g]))
}
$summaryLines.Add("Только StringDB_CN_Data* : строк таблиц $sdbTotalR, уникальных $sdbTotalU")
foreach ($g in $groups) {
    $summaryLines.Add(("{0,-6} уник {1,7} ({2,5}%)  строк {3,7} ({4,5}%)  символов {5,9}  CJK {6,9}  без CJK {7}" -f $g, $sdbU[$g], (Pct $sdbU[$g] $sdbTotalU), $sdbR[$g], (Pct $sdbR[$g] $sdbTotalR), $sdbChars[$g], $sdbCjk[$g], $sdbNoCjk[$g]))
}
$summaryLines.Add("white $($white.Count) (из них с переводом $whiteTrans); blue $($blue.Count) (из них есть в другом модуле $blueOther)")
foreach ($kv in ($blueByMod.GetEnumerator() | Sort-Object Name)) { $summaryLines.Add("  blue $($kv.Name): $($kv.Value)") }
$summaryLines.Add("По модулям: модуль | строк | уник | green | yellow | orange | red | CJK к переводу")
foreach ($mod in $perMod.Keys) { $r = $perMod[$mod]; $summaryLines.Add("  $mod | $($r.rows) | $($r.uniq) | $($r.green) | $($r.yellow) | $($r.orange) | $($r.red) | $($r.cjk_todo)") }
$summaryLines | ForEach-Object { Write-Host $_ }

# JSON сводки без ConvertTo-Json (PS 5.1 портит вложенные хеши)
$sj = New-Object System.Text.StringBuilder
[void]$sj.Append("{`n  `"build`": " + (Format-Json $Build) + ",`n  `"similarity`": " + $Similarity.ToString([Globalization.CultureInfo]::InvariantCulture) +
    ",`n  `"rows`": $rowsTotal,`n  `"unique`": $total,`n  `"white`": $($white.Count),`n  `"white_translated`": $whiteTrans,`n  `"blue`": $($blue.Count),`n  `"blue_in_other_module`": $blueOther")
foreach ($g in $groups) { [void]$sj.Append(",`n  `"$g`": { `"unique`": $($cntU[$g]), `"rows`": $($cntR[$g]), `"chars`": $($chars[$g]), `"cjk`": $($cjk[$g]), `"no_cjk`": $($noCjk[$g]) }") }
[void]$sj.Append(",`n  `"stringdb_only`": { `"rows`": $sdbTotalR, `"unique`": $sdbTotalU")
foreach ($g in $groups) { [void]$sj.Append(", `"$g`": { `"unique`": $($sdbU[$g]), `"rows`": $($sdbR[$g]), `"chars`": $($sdbChars[$g]), `"cjk`": $($sdbCjk[$g]), `"no_cjk`": $($sdbNoCjk[$g]) }") }
[void]$sj.Append(" }")
[void]$sj.Append(",`n  `"modules`": {")
$i = 0
foreach ($mod in $perMod.Keys) { $r = $perMod[$mod]; [void]$sj.Append($(if ($i++) { ',' } else { '' }) + "`n    " + (Format-Json $mod) + ": { `"rows`": $($r.rows), `"unique`": $($r.uniq), `"green`": $($r.green), `"yellow`": $($r.yellow), `"orange`": $($r.orange), `"red`": $($r.red), `"cjk_todo`": $($r.cjk_todo), `"blue`": $(if ($blueByMod.ContainsKey($mod)) { $blueByMod[$mod] } else { 0 }), `"runtime_rows_2307645`": $(if ($keysRows.ContainsKey($mod)) { $keysRows[$mod] } else { 0 }) }") }
[void]$sj.Append("`n  }`n}`n")
[IO.File]::WriteAllText((Join-Path $baseDir 'summary.json'), $sj.ToString(), $utf8)
Write-Host "-> $gDir\*.json, $baseDir\summary.json"
