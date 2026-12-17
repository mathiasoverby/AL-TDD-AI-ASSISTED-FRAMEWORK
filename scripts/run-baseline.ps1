<#
.SYNOPSIS  Run the baseline condition (direct prompting, zero-shot, no chain-of-thought) for one requirement.
.DESCRIPTION
  Implements baseline/prompt-template.md. The script only plays the researcher's role of messenger:
    * it fills the {{...}} fields of the fixed template, sends it to the model and writes the returned AL code to files;
    * it compiles / publishes / runs with the same scripts as the framework and returns the output UNCHANGED
      (no hints, no verdict labels) as the next turn;
    * RED and GREEN each get the same correction budget K (MaxCorrectionRounds) as the framework.
  The model is called with `claude -p` in a clean scratch folder outside the repo, without tools, skills,
  slash commands or project settings: it sees only the template text and the pasted tool output. A conversation
  is continued with --resume, so every run is one fresh conversation.
.OUTPUT    runs/baseline/<Requirement>/<RunId>/  (same layout as run-framework.ps1)
             conversation/NN.prompt.txt, NN.response.txt   every prompt and answer of the conversation
             meta.json, tokens.json, run-log.jsonl, results/, code/, raw/ (incl. the usage record of every turn)
#>
param(
    [Parameter(Mandatory)][string]$Requirement,
    [Parameter(Mandatory)][string]$RunId        # e.g. bl-01
)
. "$PSScriptRoot\common.ps1"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

$K = [int]$Config.MaxCorrectionRounds
$req = Get-Requirement $Requirement
$dir = Get-RunDir $Requirement $RunId
if (Test-Path $dir) { throw "Run folder already exists: $dir (RunIds are never reused)." }
New-Item -ItemType Directory -Force -Path (Join-Path $dir 'conversation'), (Join-Path $dir 'raw\conversation') | Out-Null

& powershell -NoProfile -File "$PSScriptRoot\reset-run.ps1" -Requirement $Requirement | Out-Null   # clean slate, stub restored
Remove-Item (Join-Path $TddDir '*') -Recurse -Force -ErrorAction SilentlyContinue
Assert-StubsInPlace $Requirement

# --- fixed prompt template ---------------------------------------------------------------------------
$tplText = Get-Content (Join-Path $RepoRoot 'baseline\prompt-template.md') -Raw -Encoding UTF8
$tplText = $tplText.Substring($tplText.IndexOf("`n---") + 4)
$turns = @{}
foreach ($m in [regex]::Matches($tplText, '(?ms)^## Turn (?<id>\S+)[^\r\n]*\r?\n(?<body>.*?)(?=^## Turn |\z)')) { $turns[$m.Groups['id'].Value] = $m.Groups['body'].Value.Trim() }
foreach ($tk in '1', '2..K', 'G') { if (-not $turns[$tk]) { throw "Template turn '$tk' not found in baseline/prompt-template.md" } }

# technical context = the fixed stub (same files the framework gets) + app.json
$stubRoot = Join-Path $RepoRoot "stubs\$Requirement"
$ctx = New-Object System.Text.StringBuilder
foreach ($s in Get-ChildItem $stubRoot -Recurse -File -Filter '*.stub') {
    $rel = ($s.FullName.Substring($stubRoot.Length).TrimStart([char]92) -replace '\.stub$', '') -replace '\\', '/'
    [void]$ctx.AppendLine("File: $rel"); [void]$ctx.AppendLine('```al'); [void]$ctx.AppendLine((Get-Content $s.FullName -Raw -Encoding UTF8).TrimEnd()); [void]$ctx.AppendLine('```'); [void]$ctx.AppendLine()
}
[void]$ctx.AppendLine('File: app.json'); [void]$ctx.AppendLine('```json'); [void]$ctx.AppendLine((Get-Content (Join-Path (Get-AppFolder) 'app.json') -Raw -Encoding UTF8).Trim()); [void]$ctx.AppendLine('```')
$reqText = (Get-Content (Join-Path $RepoRoot "requirements\$Requirement.md") -Raw -Encoding UTF8).Trim()

# --- model calls ---------------------------------------------------------------------------------------
$scratch = Join-Path $env:TEMP "tdd-baseline\$Requirement-$RunId"
New-Item -ItemType Directory -Force $scratch | Out-Null
$script:session = $null; $script:turnNo = 0; $script:lastModelUsage = $null
$script:tok = [ordered]@{ uncachedInput = [int64]0; cacheWrite = [int64]0; cacheRead = [int64]0; output = [int64]0; usd = 0.0; calls = 0 }

function Send-Model([string]$Prompt) {
    $script:turnNo++
    $n = '{0:D2}' -f $script:turnNo
    Set-Content (Join-Path $dir "conversation\$n.prompt.txt") $Prompt -Encoding UTF8
    $cliArgs = @('-p', '--model', $Config.Model, '--tools', '""', '--disable-slash-commands', '--setting-sources', '""', '--output-format', 'json')
    if ($script:session) { $cliArgs += @('--resume', $script:session) }
    Push-Location $scratch
    try { $raw = $Prompt | & claude @cliArgs | Out-String } finally { Pop-Location }
    $j = $raw.Trim().TrimStart([char]0xFEFF) | ConvertFrom-Json
    Set-Content (Join-Path $dir "raw\conversation\$n.json") $raw -Encoding UTF8
    if ($j.is_error) { throw "Model call failed (turn $n): $($j.result)" }
    $script:session = $j.session_id
    $script:lastModelUsage = $j.modelUsage     # cumulative for the whole conversation so far: the last turn holds the total
    $script:tok.calls++
    Set-Content (Join-Path $dir "conversation\$n.response.txt") $j.result -Encoding UTF8
    Write-RunLog 'model-turn' "turn$n" 0
    [string]$j.result
}

# AL code from the answer -> list of @{type; id; text}
function Get-AlObjects([string]$Answer) {
    $blocks = [regex]::Matches($Answer, '(?s)```[A-Za-z]*\s*\r?\n(.*?)```') | ForEach-Object { $_.Groups[1].Value }
    $code = if ($blocks) { $blocks -join "`n" } else { $Answer }
    $out = @()
    $parts = [regex]::Split($code, '(?m)^(?=(?:table|tableextension|page|pageextension|codeunit|report|query|enum|enumextension|interface)\s+\d+)')
    foreach ($p in $parts) {
        if ($p -match '(?m)^(?<type>table|tableextension|page|pageextension|codeunit|report|query|enum|enumextension|interface)\s+(?<id>\d+)') {
            $out += [pscustomobject]@{ type = $Matches['type']; id = $Matches['id']; text = $p.TrimEnd() + "`r`n" }
        }
    }
    $out
}

function Invoke-Tool([string]$Script, [string[]]$ToolArgs) {
    # stderr of the child (e.g. a BC error text) must not abort this script: the result files decide what happens next
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & powershell -NoProfile -File "$PSScriptRoot\$Script" @ToolArgs 2>&1 | Out-Null } finally { $ErrorActionPreference = $prev }
}
function Read-Json([string]$Path) { if (Test-Path $Path) { Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json } }

# Unchanged tool output as text (compiler diagnostics, or the test runner's result lines). No labels, no hints.
function Get-ToolOutput([string]$Phase) {
    $r = Read-Json (Join-Path $TddDir "$Requirement.$Phase.result.json")
    if (-not $r) { return 'No result was produced.' }
    if (-not $r.compiled) {
        $e = @($r.compileErrors | ForEach-Object { "$($_.file)($($_.line)): error $($_.code): $($_.message)" })
        return ($e -join "`n")
    }
    $lines = @("Tests run: $($r.total), Passed: $($r.passed), Failed: $($r.failed)")
    foreach ($t in $r.passedTests) { $lines += "PASS  $t" }
    foreach ($f in $r.failures) { $lines += "FAIL  $($f.name): $($f.message)" }
    $lines -join "`n"
}

function Save-Final([string]$State) {
    $end = Get-Date
    $t = $script:tok
    # modelUsage of the last turn is cumulative for the conversation; sum over every model that was called
    foreach ($mu in $script:lastModelUsage.PSObject.Properties) {
        $t.uncachedInput += [int64]$mu.Value.inputTokens; $t.cacheWrite += [int64]$mu.Value.cacheCreationInputTokens
        $t.cacheRead += [int64]$mu.Value.cacheReadInputTokens; $t.output += [int64]$mu.Value.outputTokens; $t.usd += [double]$mu.Value.costUSD
    }
    Write-RunLog 'final' $State
    Write-Json ([ordered]@{ orchestrator = $null; subagents = $null
        total = [ordered]@{ uncachedInput = $t.uncachedInput; cacheWrite = $t.cacheWrite; cacheRead = $t.cacheRead; output = $t.output; usd = $t.usd }
        modelCalls = $t.calls }) (Join-Path $dir 'tokens.json')
    Write-Json ([ordered]@{ requirement = $Requirement; runId = $RunId; condition = 'baseline'; sessionId = $script:session; finalState = $State
        start = $start.ToUniversalTime().ToString('o'); end = $end.ToUniversalTime().ToString('o'); seconds = [int]($end - $start).TotalSeconds
        model = $Config.Model; redRounds = $script:redRounds; greenRounds = $script:greenRounds }) (Join-Path $dir 'meta.json')
    Save-RunArchive $dir $req

    Write-Host "Baseline $Requirement/$RunId finished: $State"
    exit 0
}

$start = Get-Date
$script:redRounds = 0; $script:greenRounds = 0
$testDir = Join-Path $RepoRoot $req.test_folder
$prodDir = Join-Path $RepoRoot $req.production_folder
New-Item -ItemType Directory -Force $testDir | Out-Null

# ======================= RED =======================
$prompt = $turns['1'].Replace('{{REQUIREMENT_USER_STORY_AND_ACCEPTANCE_CRITERIA}}', $reqText).Replace('{{STUB_OBJECTS_AND_APP_JSON}}', $ctx.ToString().Trim())
$redOk = $false
for ($round = 0; $round -le $K; $round++) {
    $answer = Send-Model $prompt
    $objs = @(Get-AlObjects $answer)
    if ($objs.Count) {
        # a new answer replaces the previous test files; an answer WITHOUT any AL code (e.g. prose or a tool call the model
        # cannot make) leaves the existing files untouched, exactly as a researcher pasting code would: the same tests are rerun
        Get-ChildItem $testDir -Recurse -File -Filter '*.al' -ErrorAction SilentlyContinue | Where-Object Name -match 'Test' | Remove-Item -Force
        foreach ($o in $objs) { Set-Content (Join-Path $testDir "$Requirement.$($o.id).Test.al") $o.text -Encoding UTF8 }
    } else { Write-RunLog 'baseline-no-al' 'ANSWER_HAD_NO_AL_CODE' $round }
    $script:redRounds = $round
    Invoke-Tool 'run-tests.ps1' @('-Requirement', $Requirement, '-Phase', 'red')
    Invoke-Tool 'classify-red.ps1' @('-Requirement', $Requirement)
    $verdict = (Read-Json (Join-Path $TddDir "$Requirement.red.verdict.json")).verdict
    Write-RunLog 'baseline-red' "$verdict" $round
    if ($verdict -eq 'VALID_RED') { $redOk = $true; break }
    if ($round -lt $K) { $prompt = $turns['2..K'].Replace('{{COMPILER_OR_TESTRUNNER_OUTPUT_VERBATIM}}', (Get-ToolOutput 'red')) }
}
if (-not $redOk) { Save-Final 'RED_NOT_REACHED' }
Invoke-Tool 'freeze-tests.ps1' @('-Action', 'Freeze')

# ======================= GREEN =======================
$prompt = $turns['G']
$greenOk = $false
for ($round = 0; $round -le $K; $round++) {
    $answer = Send-Model $prompt
    foreach ($o in @(Get-AlObjects $answer)) {
        if ($o.text -match '(?im)Subtype\s*=\s*Test') { continue }          # the test is frozen; never overwritten
        $existing = Get-ChildItem $prodDir -Recurse -File -Filter '*.al' -ErrorAction SilentlyContinue |
            Where-Object { (Get-Content $_.FullName -Raw) -match "(?im)^\s*$($o.type)\s+$($o.id)\b" } | Select-Object -First 1
        $path = if ($existing) { $existing.FullName } else { Join-Path $prodDir "$($o.type)$($o.id).al" }
        Set-Content $path $o.text -Encoding UTF8
    }
    $script:greenRounds = $round
    Invoke-Tool 'run-tests.ps1' @('-Requirement', $Requirement, '-Phase', 'green')
    $r = Read-Json (Join-Path $TddDir "$Requirement.green.result.json")
    $ok = $r -and $r.compiled -and $r.discovered -and $r.failed -eq 0
    Write-RunLog 'baseline-green' $(if ($ok) { 'ALL_PASS' } else { 'FAILURES' }) $round
    if ($ok) { $greenOk = $true; break }
    if ($round -lt $K) { $prompt = $turns['2..K'].Replace('{{COMPILER_OR_TESTRUNNER_OUTPUT_VERBATIM}}', (Get-ToolOutput 'green')) }
}
if (-not $greenOk) { Save-Final 'GREEN_NOT_REACHED' }

$verify = (& powershell -NoProfile -File "$PSScriptRoot\freeze-tests.ps1" -Action Verify 2>&1 | Out-String)
if ($verify -match 'TEST_TAMPERED') { Save-Final 'TEST_TAMPERED' }
Invoke-Tool 'coverage.ps1' @('-Requirement', $Requirement)
Save-Final 'ACCEPTED'
