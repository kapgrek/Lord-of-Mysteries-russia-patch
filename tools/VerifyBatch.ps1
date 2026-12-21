# VerifyBatch.ps1 - Validates translation batch integrity and engine safety
param(
    [int]$Batch = 0, # 0 = all batches
    [string]$BatchesDir = '..\source\translation_batches'
)

$ErrorActionPreference = 'Stop'
$resolvedDir = Resolve-Path (Join-Path $PSScriptRoot $BatchesDir)

Write-Host "=== Translation Batch Validator (Lord of the Mysteries v2.6-RU) ===" -ForegroundColor Cyan

$files = if ($Batch -gt 0) {
    @(Get-ChildItem -Path $resolvedDir -Filter ("batch_{0:D3}*.json" -f $Batch) | ForEach-Object { $_.FullName })
} else {
    Get-ChildItem -Path $resolvedDir -Filter "batch_*.json" | Sort-Object Name | ForEach-Object { $_.FullName }
}

$tagRegex = [System.Text.RegularExpressions.Regex]::new('<(?!\/)([A-Za-z0-9_]+)[^>]*>', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$closeTagRegex = [System.Text.RegularExpressions.Regex]::new('<\/>', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$specRegex = [System.Text.RegularExpressions.Regex]::new('%[-+0-9\.]*[sdfeEgGcxX]', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$puzzleRegex = [System.Text.RegularExpressions.Regex]::new('#CanMove[^#]+#', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$spaceRegex = [System.Text.RegularExpressions.Regex]::new('#Space\d+#', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$imgTagRegex = [System.Text.RegularExpressions.Regex]::new('<[iI]mg\s+[^>]*\/?>', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$cyrillicRegex = [System.Text.RegularExpressions.Regex]::new('[\p{IsCyrillic}]', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$macroRegex = [System.Text.RegularExpressions.Regex]::new('(?:spellfielddisc|buffdisc|skilldisc|auradisc|passivedisc|trapdisc|bulletdisc|spellagent|spellfieldname|buffname|skillname|auraname|passivename|trapname)\s*\(', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$macroCapRegex = [System.Text.RegularExpressions.Regex]::new('(?:Spellfielddisc|Buffdisc|Skilldisc|Auradisc|Passivedisc|Trapdisc|Bulletdisc|Spellagent|Spellfieldname|Buffname|Skillname|Auraname|Passivename|Trapname)\s*\(', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$starRegex = [System.Text.RegularExpressions.Regex]::new('\{CheckStar\(', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$formulaRegex = [System.Text.RegularExpressions.Regex]::new('\{\*[a-z]+,[^}]*\}', [System.Text.RegularExpressions.RegexOptions]::Compiled)
# {{player.name}}: identifier, must stay verbatim; {{he|she}} (gender variants) is translated, only the count is checked
$templateRegex = [System.Text.RegularExpressions.Regex]::new('\{\{[A-Za-z_][A-Za-z0-9_.]*\}\}', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$variantRegex = [System.Text.RegularExpressions.Regex]::new('\{\{[^}|]*\|[^}]*\}\}', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$sequentialParamRegex = [System.Text.RegularExpressions.Regex]::new('\*(?:id|\.[12]f|[dsf])\*{0,2}(?![A-Za-z0-9_.*-])', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$positionalRegex = [System.Text.RegularExpressions.Regex]::new('\{\d+\}', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$numberRegex = [System.Text.RegularExpressions.Regex]::new('\d+(?:\.\d+)?', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$dateRegex = [System.Text.RegularExpressions.Regex]::new('(?<![\d.])(\d{1,2})\.(\d{1,2})\.(\d{2,4})(?![\d.])', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$digitRegex =[System.Text.RegularExpressions.Regex]::new('\d', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$groupSpaceRegex = [System.Text.RegularExpressions.Regex]::new('(\d)[ ' + [char]0x00A0 + [char]0x202F + '](\d{3})(?!\d)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$groupCommaRegex = [System.Text.RegularExpressions.Regex]::new('(\d),(\d{3})(?!\d)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$decimalCommaRegex = [System.Text.RegularExpressions.Regex]::new('(\d),(\d)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$invariant = [System.Globalization.CultureInfo]::InvariantCulture
# Sorted distinct matches, joined: set comparison of markup tokens
function Get-TokenSet([System.Text.RegularExpressions.Regex]$regex, [string]$text) {
    if ($text.IndexOf('{') -lt 0) { return '' }
    $set = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($m in $regex.Matches($text)) { [void]$set.Add($m.Value) }
    return [string]::Join(' ', $set)
}
# Sorted numbers as values ("05" = "5", "1,5" = "1.5" in ru, "10,000" = "10000" in ref), joined: multiset comparison
function Get-NumberBag([string]$text, [bool]$isRu) {
    $text = $dateRegex.Replace($text, '$1 $2 $3')
    $text = $groupSpaceRegex.Replace($text, '$1$2')
    $text = if ($isRu) { $decimalCommaRegex.Replace($text, '$1.$2') } else { $groupCommaRegex.Replace($text, '$1$2') }
    $list = New-Object 'System.Collections.Generic.List[double]'
    foreach ($m in $numberRegex.Matches($text)) { $list.Add([double]::Parse($m.Value, $invariant)) }
    $list.Sort()
    $parts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($v in $list) { $parts.Add($v.ToString('R', $invariant)) }
    return [string]::Join(' ', $parts)
}
# English left in target_ru (TASK-023): >= 6 Latin words of 3+ letters and more than 2x the Cyrillic words, markup stripped
$enWordRegex = [System.Text.RegularExpressions.Regex]::new('\b[A-Za-z]{3,}\b', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$ruWordRegex = [System.Text.RegularExpressions.Regex]::new('\p{IsCyrillic}+', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$enStripRegex = [System.Text.RegularExpressions.Regex]::new('\{\{.*?\}\}|<[^>]*>|\\[nrt]', [System.Text.RegularExpressions.RegexOptions]::Compiled)
# Chinese source: 3 Latin words are enough; debug sources ([Class] prefix, camelCase fields, LuaList(...)) are skipped
$cjkRegex = [System.Text.RegularExpressions.Regex]::new('\p{IsCJKUnifiedIdeographs}', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$enDebugRegex = [System.Text.RegularExpressions.Regex]::new('^\s*(?:\[UIFrame|\[[A-Za-z_]+\]|LuaList\(|local\s)|\b[a-z]+[A-Z][A-Za-z]*\b', [System.Text.RegularExpressions.RegexOptions]::Compiled)
# English plural glued to a Russian word by canon replacement: "<Cyrillic word>s" (TASK-023)
$enPluralRegex = [System.Text.RegularExpressions.Regex]::new('[\u0410-\u044F\u0401\u0451]s\b', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$starBrokenRegex =[System.Text.RegularExpressions.Regex]::new('\{?\s*C(?:heckSta\s+r|heckS\s+tar|h\s+eckStar|heckStar\s*\(Type=\\"seal\)|heckStar\s*\(Type=\\"sealed\\"[^}]*?\s+[=,])', [System.Text.RegularExpressions.RegexOptions]::Compiled)

# Regex to extract batch items
$itemRegex = [System.Text.RegularExpressions.Regex]::new(
    '\{\s*"id"\s*:\s*"(?<id>[^"]+)"\s*,\s*"source_cn"\s*:\s*"(?<cn>(?:\\.|[^"\\])*)"\s*,\s*"ref_en"\s*:\s*"(?<en>(?:\\.|[^"\\])*)"\s*,\s*"target_ru"\s*:\s*"(?<ru>(?:\\.|[^"\\])*)"\s*\}',
    [System.Text.RegularExpressions.RegexOptions]::Compiled
)

$totalChecked = 0
$totalTranslated = 0
$totalErrors = 0
$totalWarnings = 0

foreach ($file in $files) {
    $fileName = [System.IO.Path]::GetFileName($file)
    $text = [System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8)
    $itemMatches = $itemRegex.Matches($text)

    $fileTranslated = 0
    $fileErrors = 0
    $fileWarnings = 0

    foreach ($m in $itemMatches) {
        $id = $m.Groups['id'].Value
        $cn = $m.Groups['cn'].Value
        $en = $m.Groups['en'].Value
        $ru = $m.Groups['ru'].Value

        $totalChecked++
        if ([string]::IsNullOrEmpty($ru)) { continue }

        $fileTranslated++
        $totalTranslated++

        # 1. Check UMG RichText tags
        $refText = if (-not [string]::IsNullOrEmpty($cn)) { $cn } else { $en }
        $refTags = $tagRegex.Matches($refText) | ForEach-Object { $_.Groups[1].Value }
        $ruTags = $tagRegex.Matches($ru) | ForEach-Object { $_.Groups[1].Value }

        foreach ($rt in $refTags) {
            if ($ruTags -notcontains $rt) {
                Write-Host "  [ERR $fileName ID:$id] Missing or broken tag <$rt> in Russian translation!" -ForegroundColor Red
                $fileErrors++
            }
        }

        # Check closing tags </>
        $refCloseCount = $closeTagRegex.Matches($refText).Count
        $ruCloseCount = $closeTagRegex.Matches($ru).Count
        if ($refCloseCount -ne $ruCloseCount) {
            Write-Host "  [WARN $fileName ID:$id] Closing tag count mismatch: ref=$refCloseCount, ru=$ruCloseCount" -ForegroundColor Yellow
            $fileWarnings++
        }

        # 2. Check format specifiers %s, %d, etc.
        $refSpecs = @($specRegex.Matches($refText) | Where-Object { $_.Value -ne '%%' } | ForEach-Object { $_.Value })
        $ruSpecs = @($specRegex.Matches($ru) | Where-Object { $_.Value -ne '%%' } | ForEach-Object { $_.Value })

        if ($refSpecs.Count -ne $ruSpecs.Count) {
            Write-Host "  [ERR $fileName ID:$id] Format specifier count mismatch (ref: $($refSpecs.Count), ru: $($ruSpecs.Count))!" -ForegroundColor Red
            Write-Host "       Ref: $refText" -ForegroundColor Gray
            Write-Host "       RU:  $ru" -ForegroundColor Gray
            $fileErrors++
        } else {
            for ($sIdx = 0; $sIdx -lt $refSpecs.Count; $sIdx++) {
                $refType = $refSpecs[$sIdx][-1]
                $ruType = $ruSpecs[$sIdx][-1]
                $isRefNum = $refType -match '[dfeEgGcxXiou]'
                $isRuNum = $ruType -match '[dfeEgGcxXiou]'
                if (($refType -eq 's' -and $isRuNum) -or ($isRefNum -and $ruType -eq 's')) {
                    Write-Host "  [ERR $fileName ID:$id] Format specifier type mismatch at arg #$($sIdx + 1)! Expected '$($refSpecs[$sIdx])', found '$($ruSpecs[$sIdx])'. Swapped argument order causes Lua format crashes!" -ForegroundColor Red
                    Write-Host "       Ref: $refText" -ForegroundColor Gray
                    Write-Host "       RU:  $ru" -ForegroundColor Gray
                    $fileErrors++
                    break
                }
            }
        }

        # 3. Check puzzle tokens #CanMove...# and #Space<N>#
        $refPuzzles = $puzzleRegex.Matches($refText) | ForEach-Object { $_.Value }
        $ruPuzzles = $puzzleRegex.Matches($ru) | ForEach-Object { $_.Value }
        if ($refPuzzles.Count -ne $ruPuzzles.Count) {
            Write-Host "  [ERR $fileName ID:$id] Broken puzzle marker #CanMove# (ref: $($refPuzzles.Count), ru: $($ruPuzzles.Count))!" -ForegroundColor Red
            $fileErrors++
        }

        $refSpaces = $spaceRegex.Matches($refText) | ForEach-Object { $_.Value }
        $ruSpaces = $spaceRegex.Matches($ru) | ForEach-Object { $_.Value }
        if ($refSpaces.Count -ne $ruSpaces.Count) {
            Write-Host "  [ERR $fileName ID:$id] Missing or broken puzzle slot #Space# (ref: $($refSpaces.Count), ru: $($ruSpaces.Count))!" -ForegroundColor Red
            $fileErrors++
        } else {
            for ($sIdx = 0; $sIdx -lt $refSpaces.Count; $sIdx++) {
                if ($refSpaces[$sIdx] -ne $ruSpaces[$sIdx]) {
                    Write-Host "  [ERR $fileName ID:$id] Mismatched puzzle slot! Expected '$($refSpaces[$sIdx])', found '$($ruSpaces[$sIdx])'." -ForegroundColor Red
                    $fileErrors++
                }
            }
        }

        # 4. Check inline image tags <img .../> and <Img .../>
        $refImgs = $imgTagRegex.Matches($refText) | ForEach-Object { $_.Value }
        $ruImgs = $imgTagRegex.Matches($ru) | ForEach-Object { $_.Value }
        if ($refImgs.Count -ne $ruImgs.Count) {
            Write-Host "  [ERR $fileName ID:$id] Inline image tag count mismatch (ref: $($refImgs.Count), ru: $($ruImgs.Count))! Do not replace images with text!" -ForegroundColor Red
            $fileErrors++
        } else {
            for ($idx = 0; $idx -lt $refImgs.Count; $idx++) {
                if ($refImgs[$idx] -ne $ruImgs[$idx]) {
                    Write-Host "  [ERR $fileName ID:$id] Inline image tag modified! Expected '$($refImgs[$idx])', found '$($ruImgs[$idx])'. Do not translate image IDs or attributes!" -ForegroundColor Red
                    $fileErrors++
                }
            }
        }

        # 5. Check empty English reference (BakedText collision protection)
        if ([string]::IsNullOrWhiteSpace($en) -and -not [string]::IsNullOrWhiteSpace($ru)) {
            Write-Host "  [WARN $fileName ID:$id] Text translated where ref_en is empty! May cause text overlay on BakedText images." -ForegroundColor Yellow
            $fileWarnings++
        }

        # 6. Check technical asset paths and engine logs
        $pathRegex = [System.Text.RegularExpressions.Regex]::new('(?:Texture2D''[^'']+''|/Game/[^\s''"]+)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
        $refPaths = $pathRegex.Matches($refText) | ForEach-Object { $_.Value }
        foreach ($p in $refPaths) {
            if (-not $ru.Contains($p)) {
                Write-Host "  [ERR $fileName ID:$id] Technical asset path '$p' was modified or missing in Russian translation!" -ForegroundColor Red
                $fileErrors++
            }
        }
        if ($refText -match '^\[UIFrame\s*:' -and $cyrillicRegex.IsMatch($ru)) {
            Write-Host "  [ERR $fileName ID:$id] Internal engine diagnostic log should not be translated!" -ForegroundColor Red
            $fileErrors++
        }

        # 7. Check engine formula macros and CheckStar tokens
        $refMacros = $macroRegex.Matches($refText).Count
        $ruMacros = $macroRegex.Matches($ru).Count
        if ($refMacros -ne $ruMacros) {
            Write-Host "  [ERR $fileName ID:$id] Engine formula macro count mismatch (ref: $refMacros, ru: $ruMacros)!" -ForegroundColor Red
            $fileErrors++
        }
        if ($macroCapRegex.IsMatch($ru)) {
            Write-Host "  [ERR $fileName ID:$id] Capitalized engine formula macro found in Russian translation! Must be lowercase." -ForegroundColor Red
            $fileErrors++
        }

        $refStars = $starRegex.Matches($refText).Count
        $ruStars = $starRegex.Matches($ru).Count
        if ($refStars -ne $ruStars) {
            Write-Host "  [ERR $fileName ID:$id] CheckStar token count mismatch (ref: $refStars, ru: $ruStars)!" -ForegroundColor Red
            $fileErrors++
        }
        if ($starBrokenRegex.IsMatch($ru)) {
            Write-Host "  [ERR $fileName ID:$id] Broken CheckStar syntax found in Russian translation!" -ForegroundColor Red
            $fileErrors++
        }

        # TASK-065: AssembleDescString consumes * parameters left to right,
        # including *id inside buffdisc(). Braced tips formulas have their own
        # resolver and are excluded. Keep this a warning for legacy batches.
        $refParams = @($sequentialParamRegex.Matches($formulaRegex.Replace($refText, '')) | ForEach-Object { $_.Value })
        $ruParams = @($sequentialParamRegex.Matches($formulaRegex.Replace($ru, '')) | ForEach-Object { $_.Value })
        if (($refParams -join '|') -cne ($ruParams -join '|')) {
            Write-Host "  [WARN $fileName ID:$id] sequential_params: ref=$($refParams -join ','); ru=$($ruParams -join ','). Parameter order changes generated values and referenced IDs!" -ForegroundColor Yellow
            $fileWarnings++
        }

        # 8. Formula macros {*d,...}, templates {{player.name}}, positional {0} must survive verbatim (TASK-012 A6)
        if ($refText.IndexOf('{') -ge 0 -or $ru.IndexOf('{') -ge 0) {
            foreach ($tokenRegex in @($formulaRegex, $templateRegex, $positionalRegex)) {
                $refSet = Get-TokenSet $tokenRegex $refText
                $ruSet = Get-TokenSet $tokenRegex $ru
                # CPDD's English overlay may rename a template ({{<cn name>}} -> {{Name}}): ref_en's set is accepted too
                if ($refSet -cne $ruSet -and (Get-TokenSet $tokenRegex $en) -cne $ruSet) {
                    Write-Host "  [ERR $fileName ID:$id] Markup tokens differ: ref '$refSet', ru '$ruSet'" -ForegroundColor Red
                    $fileErrors++
                }
            }
            if ($variantRegex.Matches($refText).Count -ne $variantRegex.Matches($ru).Count) {
                Write-Host "  [WARN $fileName ID:$id] {{variant|variant}} count differs" -ForegroundColor Yellow
                $fileWarnings++
            }
        }

        # 9. Numbers: the same multiset as in ref_en (or source_cn); catches tails corrupted to "b" (TASK-012 A1)
        $numRef = if (-not [string]::IsNullOrEmpty($en)) { $en } else { $cn }
        if ($digitRegex.IsMatch($numRef) -or $digitRegex.IsMatch($ru)) {
            $refBag = Get-NumberBag $numRef $false
            $ruBag = Get-NumberBag $ru $true
            # "Coordinates 3,5" keeps the comma as a separator: accept the ru text read without decimal commas too
            if ($refBag -ne $ruBag -and $refBag -ne (Get-NumberBag $ru $false)) {
                Write-Host "  [WARN $fileName ID:$id] Numbers differ: ref [$refBag], ru [$ruBag]" -ForegroundColor Yellow
                $fileWarnings++
            }
        }
        if ($ru.EndsWith('b') -and -not $numRef.TrimEnd().EndsWith('b')) {
            Write-Host "  [WARN $fileName ID:$id] target_ru ends with 'b' (corrupted tail?): $ru" -ForegroundColor Yellow
            $fileWarnings++
        }

        # 10. English "translation": machine translation once returned ref_en and the line counts as done (TASK-023)
        if ($ru -notmatch '^\s*(?:\[UIFrame|local\s)' -and -not $enDebugRegex.IsMatch($enStripRegex.Replace($cn, ' ')) -and $specRegex.Matches($ru).Count -lt 3) {
            $plain = $enStripRegex.Replace($ru, ' ')
            $latWords = $enWordRegex.Matches($plain).Count
            $minWords = if ($cjkRegex.IsMatch($cn)) { 3 } else { 6 }
            if ($latWords -ge $minWords -and $latWords -gt 2 * $ruWordRegex.Matches($plain).Count) {
                Write-Host "  [WARN $fileName ID:$id] en_target: target_ru is English ($latWords Latin words): $ru" -ForegroundColor Yellow
                $fileWarnings++
            }
        }
        if ($enPluralRegex.IsMatch($ru)) {
            Write-Host "  [WARN $fileName ID:$id] en_plural: English plural on a Russian word: $ru" -ForegroundColor Yellow
            $fileWarnings++
        }

        # 11. ref_en unusable as an EN key: ShardCompiler skips it (enSkippedMarker), e.g. "#CanMove我#" with ref_en "I" (TASK-028 R1)
        if (-not [string]::IsNullOrEmpty($en) -and -not [string]::IsNullOrEmpty($ru)) {
            if ($cn.Contains('#CanMove') -and -not $en.Contains('#CanMove')) {
                Write-Host "  [WARN $fileName ID:$id] en_marker: source_cn has #CanMove but ref_en does not: '$en'" -ForegroundColor Yellow
                $fileWarnings++
            } elseif ($en.Trim() -cmatch '^[A-Za-z]$') {
                Write-Host "  [WARN $fileName ID:$id] en_single_letter: ref_en is a single Latin letter '$($en.Trim())' (no EN key)" -ForegroundColor Yellow
                $fileWarnings++
            }
        }
    }

    $statusColor = if ($fileErrors -gt 0) { "Red" } elseif ($fileWarnings -gt 0) { "Yellow" } else { "Green" }
    Write-Host ("{0,-16} : {1,5} total, {2,5} translated, {3,3} errors, {4,3} warnings" -f $fileName, $itemMatches.Count, $fileTranslated, $fileErrors, $fileWarnings) -ForegroundColor $statusColor
    $totalErrors += $fileErrors
    $totalWarnings += $fileWarnings
}

Write-Host "`nTotal checked: $totalChecked lines (translated: $totalTranslated)"
if ($totalErrors -eq 0) {
    Write-Host "[SUCCESS] All translated lines are valid and safe for UE5 engine!" -ForegroundColor Green
} else {
    Write-Host "[FAILURE] Found $totalErrors critical error(s). Please fix before compiling!" -ForegroundColor Red
}
