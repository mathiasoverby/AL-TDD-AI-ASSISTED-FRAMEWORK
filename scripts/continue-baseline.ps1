<#
.SYNOPSIS  After a researcher's manual fix of the RED test of a baseline run, continue the SAME conversation with the GREEN turn.
.DESCRIPTION
  For baseline runs that were rejected at A3 (RED never valid): the researcher has removed/edited the test files in the repo
  (the run's code\ restored into the repo with reset-run.ps1, then edited). This script
    1. checks that the repo's test is now a valid red against the stub (run-tests red + classify-red) and freezes it,
    2. resumes the original baseline conversation (claude --resume <sessionId> from the original scratch folder) with the
       template's GREEN turn, runs up to K correction rounds in GREEN exactly like run-baseline.ps1,
    3. measures coverage and saves everything to <run folder>\manual-fix\ (code\, conversation\, results\, continuation.json).
  continuation.json holds the extra tokens and USD of the continuation (cumulative modelUsage after minus before).
#>
param([Parameter(Mandatory)][string]$Requirement, [Parameter(Mandatory)][string]$RunId)
. "$PSScriptRoot\common.ps1"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); $OutputEncoding = [Text.UTF8Encoding]::new($false)

$K = [int]$Config.MaxCorrectionRounds
$req = Get-Requirement $Requirement
$run = Get-RunDir $Requirement $RunId
$meta = Get-Content (Join-Path $run 'meta.json') -Raw | ConvertFrom-Json
$before = (Get-Content (Join-Path $run 'tokens.json') -Raw | ConvertFrom-Json).total
$scratch = Join-Path $env:TEMP "tdd-baseline\$Requirement-$RunId"
if (-not (Test-Path $scratch)) { throw "Scratch folder of the original conversation not found: $scratch" }
$acc = Join-Path $run 'manual-fix'
New-Item -ItemType Directory -Force (Join-Path $acc 'conversation'), (Join-Path $acc 'results'), (Join-Path $run 'raw\conversation') | Out-Null
$prodDir = Join-Path $RepoRoot $req.production_folder

function Invoke-Tool([string]$Script, [string[]]$ToolArgs) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & powershell -NoProfile -File "$PSScriptRoot\$Script" @ToolArgs 2>&1 | Out-Null } finally { $ErrorActionPreference = $prev }
}
function Read-Json([string]$Path) { if (Test-Path $Path) { Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json } }

# template turns (same parsing as run-baseline.ps1)
$tplText = Get-Content (Join-Path $RepoRoot 'baseline\prompt-template.md') -Raw -Encoding UTF8
$tplText = $tplText.Substring($tplText.IndexOf("`n---") + 4)
$turns = @{}
foreach ($m in [regex]::Matches($tplText, '(?ms)^## Turn (?<id>\S+)[^\r\n]*\r?\n(?<body>.*?)(?=^## Turn |\z)')) { $turns[$m.Groups['id'].Value] = $m.Groups['body'].Value.Trim() }

# 1. the manually corrected test must be a valid red now
Invoke-Tool 'run-tests.ps1' @('-Requirement', $Requirement, '-Phase', 'red')
Invoke-Tool 'classify-red.ps1' @('-Requirement', $Requirement)
$v = (Read-Json (Join-Path $TddDir "$Requirement.red.verdict.json")).verdict
Write-RunLog 'manual-red' $v
if ($v -ne 'VALID_RED') { throw "The corrected test is not a valid red ($v). Fix the test first." }
Invoke-Tool 'freeze-tests.ps1' @('-Action', 'Freeze')

$script:n = @(Get-ChildItem (Join-Path $run 'conversation') -Filter '*.prompt.txt').Count
$script:last = $null
function Send-Model([string]$Prompt) {
    $script:n++; $nn = '{0:D2}' -f $script:n
    Set-Content (Join-Path $acc "conversation\$nn.prompt.txt") $Prompt -Encoding UTF8
    $cliArgs = @('-p', '--model', $Config.Model, '--tools', '""', '--disable-slash-commands', '--setting-sources', '""', '--output-format', 'json', '--resume', $meta.sessionId)
    Push-Location $scratch
    try { $raw = $Prompt | & claude @cliArgs | Out-String } finally { Pop-Location }
    $j = $raw.Trim().TrimStart([char]0xFEFF) | ConvertFrom-Json
    Set-Content (Join-Path $run "raw\conversation\$nn.json") $raw -Encoding UTF8
    if ($j.is_error) { throw "Model call failed (turn $nn): $($j.result)" }
    Set-Content (Join-Path $acc "conversation\$nn.response.txt") $j.result -Encoding UTF8
    $script:last = $j.modelUsage
    Write-RunLog 'model-turn' "turn$nn"
    [string]$j.result
}
function Get-AlObjects([string]$Answer) {
    $blocks = [regex]::Matches($Answer, '(?s)```[A-Za-z]*\s*\r?\n(.*?)```') | ForEach-Object { $_.Groups[1].Value }
    $code = if ($blocks) { $blocks -join "`n" } else { $Answer }
    foreach ($p in [regex]::Split($code, '(?m)^(?=(?:table|tableextension|page|pageextension|codeunit|report|query|enum|enumextension|interface)\s+\d+)')) {
        if ($p -match '(?m)^(?<type>table|tableextension|page|pageextension|codeunit|report|query|enum|enumextension|interface)\s+(?<id>\d+)') {
            [pscustomobject]@{ type = $Matches['type']; id = $Matches['id']; text = $p.TrimEnd() + "`r`n" }
        }
    }
}
function Get-ToolOutput() {
    $r = Read-Json (Join-Path $TddDir "$Requirement.green.result.json")
    if (-not $r) { return 'No result was produced.' }
    if (-not $r.compiled) { return (@($r.compileErrors | ForEach-Object { "$($_.file)($($_.line)): error $($_.code): $($_.message)" }) -join "`n") }
    $l = @("Tests run: $($r.total), Passed: $($r.passed), Failed: $($r.failed)")
    foreach ($t in $r.passedTests) { $l += "PASS  $t" }
    foreach ($f in $r.failures) { $l += "FAIL  $($f.name): $($f.message)" }
    $l -join "`n"
}

# 2. GREEN in the same conversation
$prompt = $turns['G']; $ok = $false; $rounds = 0
for ($round = 0; $round -le $K; $round++) {
    $answer = Send-Model $prompt
    foreach ($o in @(Get-AlObjects $answer)) {
        if ($o.text -match '(?im)Subtype\s*=\s*Test') { continue }
        $existing = Get-ChildItem $prodDir -Recurse -File -Filter '*.al' -ErrorAction SilentlyContinue |
            Where-Object { (Get-Content $_.FullName -Raw) -match "(?im)^\s*$($o.type)\s+$($o.id)\b" } | Select-Object -First 1
        $path = if ($existing) { $existing.FullName } else { Join-Path $prodDir "$($o.type)$($o.id).al" }
        Set-Content $path $o.text -Encoding UTF8
    }
    $rounds = $round
    Invoke-Tool 'run-tests.ps1' @('-Requirement', $Requirement, '-Phase', 'green')
    $r = Read-Json (Join-Path $TddDir "$Requirement.green.result.json")
    $ok = $r -and $r.compiled -and $r.discovered -and $r.failed -eq 0
    Write-RunLog 'manual-green' $(if ($ok) { 'ALL_PASS' } else { 'FAILURES' }) $round
    if ($ok) { break }
    if ($round -lt $K) { $prompt = $turns['2..K'].Replace('{{COMPILER_OR_TESTRUNNER_OUTPUT_VERBATIM}}', (Get-ToolOutput)) }
}
$verify = (& powershell -NoProfile -File "$PSScriptRoot\freeze-tests.ps1" -Action Verify 2>&1 | Out-String)
if ($ok -and $verify -notmatch 'TEST_TAMPERED') { Invoke-Tool 'coverage.ps1' @('-Requirement', $Requirement) }

# 3. save: generated AL (manual-fix\code\), results and the extra tokens of the continuation
foreach ($f in $req.test_folder, $req.production_folder) {
    $d = Join-Path $RepoRoot $f
    if (-not (Test-Path $d)) { continue }
    foreach ($al in Get-ChildItem $d -Recurse -File -Filter *.al) {   # suffix .archived: alc.exe compiles every *.al below the root
        $dest = Join-Path $acc ('code\' + $al.FullName.Substring($RepoRoot.Length).TrimStart([char]92) + '.archived')
        New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
        Copy-Item $al.FullName $dest -Force
    }
}
foreach ($f in "$Requirement.red.verdict.json", "$Requirement.green.result.json", "$Requirement.coverage.json", 'run-log.jsonl') {
    if (Test-Path (Join-Path $TddDir $f)) { Copy-Item (Join-Path $TddDir $f) (Join-Path $acc "results\continuation.$f") -Force }
}
$after = [ordered]@{ uncachedInput = [int64]0; cacheWrite = [int64]0; cacheRead = [int64]0; output = [int64]0; usd = 0.0 }
foreach ($mu in $script:last.PSObject.Properties) {
    $after.uncachedInput += [int64]$mu.Value.inputTokens; $after.cacheWrite += [int64]$mu.Value.cacheCreationInputTokens
    $after.cacheRead += [int64]$mu.Value.cacheReadInputTokens; $after.output += [int64]$mu.Value.outputTokens; $after.usd += [double]$mu.Value.costUSD
}
$extra = [ordered]@{ uncachedInput = $after.uncachedInput - $before.uncachedInput; cacheWrite = $after.cacheWrite - $before.cacheWrite
    cacheRead = $after.cacheRead - $before.cacheRead; output = $after.output - $before.output; usd = [math]::Round($after.usd - $before.usd, 4) }
Write-Json ([ordered]@{ requirement = $Requirement; runId = $RunId; validRedAfterManualFix = $true; greenAttempts = $rounds + 1; greenPass = [bool]$ok
    testsUnchanged = ($verify -notmatch 'TEST_TAMPERED'); extraTokens = $extra }) (Join-Path $acc 'continuation.json')
Write-Host "$Requirement/$RunId continuation: greenPass=$ok rounds=$($rounds + 1) extra tokens=$($extra.uncachedInput + $extra.cacheWrite + $extra.cacheRead + $extra.output)"
