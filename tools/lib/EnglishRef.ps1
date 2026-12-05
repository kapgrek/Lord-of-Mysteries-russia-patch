# EnglishRef.ps1 — общий модуль TASK-062: английский ориентир (ref_en) из словарей продолжения
# английского патча mystery-squid (reference/cpdd-english/squid-v2.8.4/…/dialogue_text/*.lua).
# Только чтение словарей и подбор EN для source_cn; в батчи модуль ничего не пишет.
# Подключение:  . (Join-Path $PSScriptRoot 'lib\EnglishRef.ps1')
#
#   $ref = Read-SquidDictionaries                       # путь по умолчанию — reference/cpdd-english/squid-v2.8.4
#   $r = Find-SquidEnglish $ref $sourceCn               # $null или @{ En; Rule; Reject }
#     Rule:   a_exact | b_norm_extra | b_norm_letter | c_number | d_multiline
#     Reject: пусто, если EN проходит Test-EnglishMarkup; иначе причина (EN всё равно возвращается для отчёта)
#
# Лицензии у источника нет: EN используется только как ориентир переводчику (поле ref_en), в patch_payload не идёт.

$script:EnRefUtf8 = New-Object System.Text.UTF8Encoding $false
$script:EnRefCjk = [regex]'[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]'
$script:EnRefPairLine = [regex]'^\s*\["((?:\\.|[^"\\])*)"\]\s*=\s*"((?:\\.|[^"\\])*)",?\s*$'
$script:EnRefLetterLine = [regex]'^\s*\{\s*"((?:\\.|[^"\\])*)"\s*,\s*"((?:\\.|[^"\\])*)"\s*,\s*"((?:\\.|[^"\\])*)"\s*\},?\s*$'
$script:EnRefTag = [regex]'<[A-Za-z_][^<>]*>|</[A-Za-z_]*>'
$script:EnRefPrintf = [regex]'%(?:\d+\$)?[-+#0]*\d*(?:\.\d+)?[sdiufxXc]'
$script:EnRefBrace = [regex]'\{\{[A-Za-z_][\w.]*\}\}|\{\d+\}'
$script:EnRefLineSplit = [regex]'(\r?\n|\\n)'
$script:EnRefWs = [char[]]@([char]32, [char]9, [char]0x3000)

# Строковый литерал Lua (содержимое между кавычками) -> текст. \ddd — байт (UTF-8 собирается из байтов).
function Expand-LuaLiteral([string]$s) {
    if ($s.IndexOf([char]'\') -lt 0) { return $s }
    $bytes = New-Object 'System.Collections.Generic.List[byte]' ($s.Length * 3)
    $one = New-Object char[] 2
    for ($i = 0; $i -lt $s.Length; $i++) {
        $ch = $s[$i]
        if ($ch -ne '\' -or $i + 1 -ge $s.Length) {
            if ([char]::IsHighSurrogate($ch) -and $i + 1 -lt $s.Length) { $bytes.AddRange($script:EnRefUtf8.GetBytes($s.Substring($i, 2))); $i++ }
            else { $bytes.AddRange($script:EnRefUtf8.GetBytes([string]$ch)) }
            continue
        }
        $i++; $n = $s[$i]
        switch -CaseSensitive ($n) {
            'n' { $bytes.Add(10) }
            't' { $bytes.Add(9) }
            'r' { $bytes.Add(13) }
            'a' { $bytes.Add(7) }
            'b' { $bytes.Add(8) }
            'f' { $bytes.Add(12) }
            'v' { $bytes.Add(11) }
            'x' { $bytes.Add([Convert]::ToByte($s.Substring($i + 1, 2), 16)); $i += 2 }
            default {
                if ($n -ge '0' -and $n -le '9') {
                    $j = $i; while ($j -lt $s.Length -and $j - $i -lt 3 -and $s[$j] -ge '0' -and $s[$j] -le '9') { $j++ }
                    $bytes.Add([byte][int]$s.Substring($i, $j - $i)); $i = $j - 1
                } else { $bytes.AddRange($script:EnRefUtf8.GetBytes([string]$n)) }
            }
        }
    }
    $script:EnRefUtf8.GetString($bytes.ToArray())
}

function ConvertTo-JsonString([string]$s) {
    $sb = New-Object System.Text.StringBuilder ($s.Length + 2)
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            "`n" { [void]$sb.Append('\n') }
            "`r" { [void]$sb.Append('\r') }
            "`t" { [void]$sb.Append('\t') }
            default { if ([int]$ch -lt 0x20) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) } }
        }
    }
    [void]$sb.Append('"')
    $sb.ToString()
}

# Тело JSON-строки (между кавычками) -> текст.
function ConvertFrom-JsonStringBody([string]$s) {
    if ($s.IndexOf([char]'\') -lt 0) { return $s }
    $sb = New-Object System.Text.StringBuilder $s.Length
    for ($i = 0; $i -lt $s.Length; $i++) {
        $ch = $s[$i]
        if ($ch -ne '\' -or $i + 1 -ge $s.Length) { [void]$sb.Append($ch); continue }
        $i++
        switch -CaseSensitive ($s[$i]) {
            'n' { [void]$sb.Append("`n") }
            'r' { [void]$sb.Append("`r") }
            't' { [void]$sb.Append("`t") }
            'b' { [void]$sb.Append([char]8) }
            'f' { [void]$sb.Append([char]12) }
            'u' { [void]$sb.Append([char][Convert]::ToInt32($s.Substring($i + 1, 4), 16)); $i += 4 }
            default { [void]$sb.Append($s[$i]) }
        }
    }
    $sb.ToString()
}

# Ключ без тегов, переводов строк (настоящих и литеральных \n) и пробелов, включая U+3000.
function Get-EnRefNormKey([string]$s) {
    $s = $script:EnRefTag.Replace($s, '')
    $s = $s.Replace('\n', '').Replace('\r', '').Replace('\t', '')
    [regex]::Replace($s, '[\s\u3000]+', '')
}

# Шаблон NumberText: каждая группа цифр -> '#' ({{Name}} squid оставляет как есть). Возвращает ключ и подставляемые значения по порядку.
$script:EnRefNumTok = [regex]'\d+'
function Get-EnRefNumberKey([string]$s) {
    $vals = New-Object 'System.Collections.Generic.List[string]'
    $key = $script:EnRefNumTok.Replace($s, { param($m) $vals.Add($m.Value); '#' })
    [pscustomobject]@{ Key = $key; Values = $vals }
}

function New-EnRefDict { New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal) }

function Read-SquidDictionaries([string]$Dir = '') {
    if (-not $Dir) {
        $repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        if (-not (Test-Path (Join-Path $repo 'source'))) { $repo = Split-Path $PSScriptRoot -Parent }
        $Dir = Join-Path $repo 'reference\cpdd-english\squid-v2.8.4\unpacked\files\Saved\Mods\lua\mods\dialogue_text'
    }
    foreach ($n in 'LineText', 'ExtraText', 'NumberText', 'LetterText') {
        if (-not (Test-Path (Join-Path $Dir "$n.lua"))) { throw "Нет словаря squid: $(Join-Path $Dir "$n.lua")" }
    }
    $ref = [pscustomobject]@{
        Dir = $Dir
        Line = (New-EnRefDict); LineTrim = (New-EnRefDict)
        Extra = (New-EnRefDict); ExtraNorm = (New-EnRefDict)
        Number = (New-EnRefDict)
        Letter = (New-EnRefDict); LetterNorm = (New-EnRefDict)
        Counts = [ordered]@{}
    }
    foreach ($pair in @(@('LineText', $ref.Line), @('ExtraText', $ref.Extra), @('NumberText', $ref.Number))) {
        $d = $pair[1]; $cnt = 0
        foreach ($line in [IO.File]::ReadAllLines((Join-Path $Dir "$($pair[0]).lua"), $script:EnRefUtf8)) {
            $m = $script:EnRefPairLine.Match($line)
            if (-not $m.Success) { continue }
            $d[(Expand-LuaLiteral $m.Groups[1].Value)] = Expand-LuaLiteral $m.Groups[2].Value
            $cnt++
        }
        $ref.Counts[$pair[0]] = $cnt
    }
    $cnt = 0
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $Dir 'LetterText.lua'), $script:EnRefUtf8)) {
        $m = $script:EnRefLetterLine.Match($line)
        if (-not $m.Success) { continue }
        $cn = Expand-LuaLiteral $m.Groups[2].Value
        $ref.Letter[$cn] = Expand-LuaLiteral $m.Groups[3].Value
        $cnt++
    }
    $ref.Counts['LetterText'] = $cnt
    foreach ($k in $ref.Line.Keys) { $t = $k.Trim($script:EnRefWs); if ($t -and -not $ref.LineTrim.ContainsKey($t)) { $ref.LineTrim[$t] = $ref.Line[$k].Trim() } }
    foreach ($k in $ref.Extra.Keys) { $nk = Get-EnRefNormKey $k; if ($nk -and -not $ref.ExtraNorm.ContainsKey($nk)) { $ref.ExtraNorm[$nk] = $ref.Extra[$k] } }
    foreach ($k in $ref.Letter.Keys) { $nk = Get-EnRefNormKey $k; if ($nk -and -not $ref.LetterNorm.ContainsKey($nk)) { $ref.LetterNorm[$nk] = $ref.Letter[$k] } }
    $ref
}

# Теги, плейсхолдеры printf и {N}/{{Name}}. $TagNames (из исходника) отсекает «теги» вида <Disaster Avatar>,
# которыми EN передаёт китайские <天灾化身>.
function Get-EnRefTokens([string]$s, $TagNames = $null) {
    $list = New-Object 'System.Collections.Generic.List[string]'
    foreach ($m in $script:EnRefTag.Matches($s)) {
        $v = $m.Value -replace '\s+', ''
        if ($null -ne $TagNames -and $v -ne '</>' -and -not $TagNames.Contains(($m.Value -replace '^</?([A-Za-z_]\w*).*$', '$1'))) { continue }
        $list.Add($v)
    }
    foreach ($m in $script:EnRefPrintf.Matches($s)) { $list.Add($m.Value) }
    foreach ($m in $script:EnRefBrace.Matches($s)) { $list.Add($m.Value) }
    $list.Sort([StringComparer]::Ordinal)
    $list -join [char]1
}

# Пустая строка — EN годится как ref_en для этого source_cn; иначе причина отказа.
function Test-EnglishMarkup([string]$Cn, [string]$En) {
    if ([string]::IsNullOrWhiteSpace($En)) { return 'empty' }
    if ($script:EnRefCjk.IsMatch($En)) { return 'cjk_in_en' }
    $names = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($m in $script:EnRefTag.Matches($Cn)) { [void]$names.Add(($m.Value -replace '^</?([A-Za-z_]\w*).*$', '$1')) }
    if ((Get-EnRefTokens $Cn) -ne (Get-EnRefTokens $En $names)) { return 'tags_or_placeholders' }
    $realCn = ([regex]::Matches($Cn, "`n")).Count; $realEn = ([regex]::Matches($En, "`n")).Count
    $litCn = ([regex]::Matches($Cn, '\\n')).Count; $litEn = ([regex]::Matches($En, '\\n')).Count
    if ($realCn -ne $realEn -or $litCn -ne $litEn) { return 'newlines' }
    ''
}

# Ключ сравнения старого и нового EN: пробелы вокруг переводов строк не считаются разницей.
function Get-EnRefCompareKey([string]$s) {
    $s = [regex]::Replace($s, '[\s　]*(\\n|\r?\n)[\s　]*', '$1')
    [regex]::Replace($s, '[\s　]+', ' ').Trim()
}

# Для совпадений по нормализованному ключу (b): привести форму переводов строк EN к исходнику
# (литеральный \n или настоящий) и повторить ведущие/хвостовые переводы строк исходника.
$script:EnRefLeadNl = [regex]'^(?:[ \t　]*(?:\\n|\r?\n))+'
$script:EnRefTrailNl = [regex]'(?:(?:\\n|\r?\n)[ \t　]*)+$'
function Repair-EnRefNewlines([string]$Cn, [string]$En) {
    $litCn = $Cn.Contains('\n'); $realCn = $Cn.Contains("`n")
    if ($litCn -and -not $realCn) { $En = [regex]::Replace($En, '\r?\n', '\n') }
    elseif ($realCn -and -not $litCn) { $En = $En.Replace('\n', "`n") }
    $lead = $script:EnRefLeadNl.Match($Cn).Value; $trail = $script:EnRefTrailNl.Match($Cn).Value
    $En = $script:EnRefTrailNl.Replace($script:EnRefLeadNl.Replace($En, ''), '')
    $lead + $En + $trail
}

function New-EnRefResult([string]$Cn, [string]$En, [string]$Rule) {
    [pscustomobject]@{ En = $En; Rule = $Rule; Reject = (Test-EnglishMarkup $Cn $En) }
}

function Find-SquidLine($ref, [string]$line) {
    if (-not $script:EnRefCjk.IsMatch($line)) { return $line }      # пустая строка, теги, числа — как в исходнике
    $v = $null
    if ($ref.Line.TryGetValue($line, [ref]$v)) { return $v }
    if ($ref.Extra.TryGetValue($line, [ref]$v)) { return $v }
    $ws = $script:EnRefWs
    $t = $line.Trim($ws)
    if ($ref.LineTrim.TryGetValue($t, [ref]$v)) {
        $lead = $line.Substring(0, $line.Length - $line.TrimStart($ws).Length)
        return $lead + $v
    }
    $null
}

# Подбор EN по правилам a–d (TASK-062). $null — словари squid этот source_cn не покрывают.
function Find-SquidEnglish($ref, [string]$Cn) {
    if (-not $script:EnRefCjk.IsMatch($Cn)) { return $null }
    $v = $null
    # (a) точное совпадение
    if ($ref.Line.TryGetValue($Cn, [ref]$v)) { return New-EnRefResult $Cn $v 'a_exact' }
    if ($ref.Extra.TryGetValue($Cn, [ref]$v)) { return New-EnRefResult $Cn $v 'a_exact' }
    # (b) нормализованный ключ ExtraText / LetterText
    $nk = Get-EnRefNormKey $Cn
    if ($nk) {
        if ($ref.ExtraNorm.TryGetValue($nk, [ref]$v)) { return New-EnRefResult $Cn (Repair-EnRefNewlines $Cn $v) 'b_norm_extra' }
        if ($ref.LetterNorm.TryGetValue($nk, [ref]$v)) { return New-EnRefResult $Cn (Repair-EnRefNewlines $Cn $v) 'b_norm_letter' }
    }
    # (c) NumberText: числа -> '#', в EN {1}…{n} -> числа по порядку
    $num = Get-EnRefNumberKey $Cn
    if ($num.Values.Count -gt 0 -and $ref.Number.TryGetValue($num.Key, [ref]$v)) {
        $vals = $num.Values
        $en = [regex]::Replace($v, '\{(\d+)\}', { param($m) $k = [int]$m.Groups[1].Value; if ($k -ge 1 -and $k -le $vals.Count) { $vals[$k - 1] } else { $m.Value } })
        return New-EnRefResult $Cn $en 'c_number'
    }
    # (d) многострочная запись: каждая строка с CJK должна найтись в LineText, иначе запись не трогаем
    $parts = $script:EnRefLineSplit.Split($Cn)       # разделители сохраняются (группа в паттерне)
    if ($parts.Count -ge 3) {
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $parts.Count; $i++) {
            if ($i % 2 -eq 1) { [void]$sb.Append($parts[$i]); continue }
            $en = Find-SquidLine $ref $parts[$i]
            if ($null -eq $en) { return $null }
            [void]$sb.Append($en)
        }
        return New-EnRefResult $Cn $sb.ToString() 'd_multiline'
    }
    $null
}
