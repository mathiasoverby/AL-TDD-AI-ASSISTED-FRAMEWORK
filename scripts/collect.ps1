<#
.SYNOPSIS  Aggregate every run in runs/<condition>/<Requirement>/<RunId>/ into runs/results.csv and runs/summary.md (chapter 6).
.DESCRIPTION
  One row per run. All figures come from the run archives, never from the model:
    compiledFirst   first run-tests.red verdict is not COMPILE_ERROR            (3.5 compilation success, first attempt)
    compiledBudget  some run-tests.red verdict is not COMPILE_ERROR             (3.5 compilation success, within budget)
    validRed        classify-red returned VALID_RED                             (3.5 expected failure, A3)
    greenPass       a run-tests.green returned ALL_PASS                         (3.5 expected success, A4)
    accepted        final state ACCEPTED without manual modification
    coveragePct     runs/.../results/*.coverage.json                              (3.5 code coverage)
    tokens*, usd    runs/.../tokens.json (framework: orchestrator + subagents)  (3.5 token consumption)
    secToAccept     run start -> first run-tests.green ALL_PASS (else last log line) (3.5 completion time)
    manualLines     lines added/removed between code/ and manual-fix/code/ (optional folder with the researcher's fix) (3.5 manual modification)
#>
param([string]$RunsDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'runs'))
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture   # CSV with decimal points, never the machine culture (da-DK)
$inv = [Globalization.CultureInfo]::InvariantCulture
function J($p) { if (Test-Path $p) { Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json } }
function Lines($dir) {
    @(if (Test-Path $dir) { Get-ChildItem $dir -Recurse -File | Where-Object { $_.Name -match '\.al(\.archived)?$' } | Sort-Object FullName | ForEach-Object { $rel = ($_.FullName.Substring($dir.Length) -replace '\.archived$', ''); Get-Content $_.FullName | ForEach-Object { "$rel|$_" } } })
}

$rows = foreach ($meta in Get-ChildItem $RunsDir -Recurse -Filter meta.json -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch '[\\/](excluded|_logs)[\\/]' -and $_.FullName -notmatch 'FAILED' }) {
    $d = $meta.DirectoryName
    $m = J $meta.FullName
    if (-not $m.condition) { continue }
    # run-log.jsonl: the orchestrator model also appends lines itself, sometimes several objects on one line. Parse every flat
    # {...} object, and only trust script-written steps (run-tests.*, classify-red, check-stub, verify-frozen, coverage, ...).
    $logRaw = if (Test-Path (Join-Path $d 'run-log.jsonl')) { Get-Content (Join-Path $d 'run-log.jsonl') -Raw -Encoding UTF8 } else { '' }
    $log = @([regex]::Matches($logRaw, '\{[^{}]*\}') | ForEach-Object { try { $_.Value | ConvertFrom-Json } catch { } } | Where-Object { $_.ts })
    $start = [DateTimeOffset]::Parse($m.start, $inv)
    $redRuns = @($log | Where-Object step -eq 'run-tests.red')
    $greenRuns = @($log | Where-Object step -eq 'run-tests.green')
    $greenOk = $greenRuns | Where-Object verdict -eq 'ALL_PASS' | Select-Object -First 1
    $validRed = [bool]($log | Where-Object { $_.step -eq 'classify-red' -and $_.verdict -eq 'VALID_RED' })
    $tamper = [bool]($log | Where-Object verdict -eq 'TEST_TAMPERED')
    $end = if ($greenOk) { [DateTimeOffset]::Parse($greenOk.ts, $inv) } elseif ($log.Count) { [DateTimeOffset]::Parse(($log | Select-Object -Last 1).ts, $inv) } else { [DateTimeOffset]::Parse($m.end, $inv) }
    $state = if ($m.finalState) { $m.finalState } else {
        if ($tamper) { 'TEST_TAMPERED' } elseif (-not $validRed) { 'RED_NOT_REACHED' } elseif (-not $greenOk) { 'GREEN_NOT_REACHED' } else { 'ACCEPTED' } }
    $cf = Get-ChildItem (Join-Path $d 'results') -Filter '*.coverage.json' -ErrorAction SilentlyContinue | Select-Object -First 1
    $cov = if ($cf) { J $cf.FullName }
    $tok = J (Join-Path $d 'tokens.json')
    $acc = Join-Path $d 'manual-fix'; $gen = Join-Path $d 'code'
    # Manual modification (RQ2): lines that differ between the generated and the researcher-corrected TEST files.
    # Production code written by the model in a continuation (continuation.json) is not a manual modification.
    $manual = $null; $cont = J (Join-Path $acc 'continuation.json'); $accCov = $null
    if (Test-Path $acc) {
        $diff = Compare-Object (Lines (Join-Path $gen 'test')) (Lines (Join-Path $acc 'code\test'))
        $manual = @($diff).Count
        $cf = Get-ChildItem (Join-Path $acc 'results') -Filter 'continuation.*.coverage.json' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cf) { $accCov = (J $cf.FullName).percent }
    }
    $acceptedAfterManual = [bool](Test-Path $acc) -and ($state -ne 'ACCEPTED') -and ((-not $cont) -or $cont.greenPass)
    $testCount = @(Get-ChildItem (Join-Path $gen 'test') -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { Select-String -Path $_.FullName -Pattern '^\s*\[Test\]' }).Count
    [pscustomobject][ordered]@{
        condition = $m.condition; requirement = $m.requirement; runId = $m.runId; finalState = $state
        compiledFirst = [bool]($redRuns.Count -and $redRuns[0].verdict -ne 'COMPILE_ERROR')
        compiledBudget = [bool](@($redRuns | Where-Object verdict -ne 'COMPILE_ERROR').Count)
        redAttempts = $redRuns.Count; validRed = $validRed
        greenAttempts = $greenRuns.Count; greenPass = [bool]$greenOk
        acceptedNoManual = ($state -eq 'ACCEPTED' -and -not $manual)
        acceptedAfterManual = $acceptedAfterManual
        tests = $testCount
        coveragePct = $(if ($cov) { $cov.percent } else { $null })
        tokUncached = $tok.total.uncachedInput; tokCacheWrite = $tok.total.cacheWrite; tokCacheRead = $tok.total.cacheRead; tokOutput = $tok.total.output
        tokTotal = $(if ($tok) { $tok.total.uncachedInput + $tok.total.cacheWrite + $tok.total.cacheRead + $tok.total.output } else { $null })
        usd = $(if ($tok) { [math]::Round($tok.total.usd, 4) } else { $null })
        secToAccept = [int]($end - $start).TotalSeconds; secTotal = $m.seconds
        manualLines = $manual
        manualExtraTokens = $(if ($cont) { $cont.extraTokens.uncachedInput + $cont.extraTokens.cacheWrite + $cont.extraTokens.cacheRead + $cont.extraTokens.output } else { $null })
        manualExtraUsd = $(if ($cont) { $cont.extraTokens.usd } else { $null })
        coverageAfterManual = $accCov
    }
}
$rows = @($rows | Sort-Object requirement, condition, runId)
$csv = Join-Path $RunsDir 'results.csv'
$rows | Export-Csv $csv -NoTypeInformation -Encoding UTF8 -Delimiter ';'

function Avg($v) { $x = @($v | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { [double]$_ }); if ($x.Count) { [math]::Round(($x | Measure-Object -Average).Average, 1) } else { '-' } }
function Sd($v) { $x = @($v | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { [double]$_ }); if ($x.Count -gt 1) { $a = ($x | Measure-Object -Average).Average; [math]::Round([math]::Sqrt((($x | ForEach-Object { ($_ - $a) * ($_ - $a) } | Measure-Object -Sum).Sum) / ($x.Count - 1)), 1) } else { '-' } }
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# Results ($($rows.Count) runs)`n")
[void]$md.AppendLine('| Req | Condition | n | Compiled 1st | Valid red | Green pass | Accepted | Cov % (mean/sd) | Tokens mean/sd | USD mean | Sec to accept mean/sd |')
[void]$md.AppendLine('|---|---|--:|--:|--:|--:|--:|---|---|--:|---|')
foreach ($g in $rows | Group-Object requirement, condition) {
    $r = $g.Group; $n = $r.Count
    $c = { param($p) @($r | Where-Object $p).Count }
    [void]$md.AppendLine("| $($r[0].requirement) | $($r[0].condition) | $n | $(& $c { $_.compiledFirst })/$n | $(& $c { $_.validRed })/$n | $(& $c { $_.greenPass })/$n | $(& $c { $_.acceptedNoManual })/$n | $(Avg $r.coveragePct) / $(Sd $r.coveragePct) | $(Avg $r.tokTotal) / $(Sd $r.tokTotal) | $(Avg $r.usd) | $(Avg $r.secToAccept) / $(Sd $r.secToAccept) |")
}
Set-Content (Join-Path $RunsDir 'summary.md') $md.ToString() -Encoding UTF8
"$($rows.Count) runs -> $csv"
$md.ToString()
