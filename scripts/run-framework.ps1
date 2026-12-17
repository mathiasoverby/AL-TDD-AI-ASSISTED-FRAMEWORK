<#
.SYNOPSIS  Run the framework headless for one requirement and archive everything the evaluation needs (RQ1-RQ3).
.OUTPUT    runs/framework-v1|framework-v2/<Requirement>/<RunId>/
             meta.json            start/end/seconds, model, session id
             tokens.json          orchestrator + subagent tokens per class and USD (RQ2, same classes as the baseline)
             run-log.jsonl        every step with timestamp, round and verdict
             <Req>.scenarios.md   the requirement analyst's scenario list
             results/             red verdict, red/green results, coverage
             code/                the AL files the run produced (test + production), as they were at the end
             raw/                 claude -p output, xunit files, compile results (git-ignored)
.NOTE      The requirement is reset first (reset-run.ps1) so every run starts from the same state.
#>
param(
    [Parameter(Mandatory)][string]$Requirement,
    [Parameter(Mandatory)][string]$RunId,    # e.g. fw-01
    [string]$Condition = 'framework'         # label in meta.json; 'framework-v2' for the run with the mitigations
)
. "$PSScriptRoot\common.ps1"

$dir = Get-RunDir $Requirement $RunId
if (Test-Path $dir) { throw "Run folder already exists: $dir (RunIds are never reused)." }
New-Item -ItemType Directory -Force -Path (Join-Path $dir 'raw') | Out-Null

& "$PSScriptRoot\reset-run.ps1" -Requirement $Requirement | Out-Null          # clean slate (previous state archived)
Remove-Item (Join-Path $TddDir '*') -Recurse -Force -ErrorAction SilentlyContinue
Assert-StubsInPlace $Requirement
$req = Get-Requirement $Requirement

$startFile = Join-Path $env:TEMP "claude-usage\run-$Requirement-$RunId.txt"
New-Item -ItemType Directory -Force (Split-Path $startFile) | Out-Null
$start = Get-Date
$start.ToUniversalTime().ToString('o') | Set-Content $startFile -Encoding UTF8

$env:TDD_EXPERIMENT = '1'
Push-Location $RepoRoot
try {
    claude -p "/tdd $Requirement" --model $Config.Model --output-format json --permission-mode bypassPermissions |
        Set-Content (Join-Path $dir 'raw\claude-result.json') -Encoding UTF8
} finally { Pop-Location; Remove-Item Env:\TDD_EXPERIMENT -ErrorAction SilentlyContinue }
$end = Get-Date

$res = Get-Content (Join-Path $dir 'raw\claude-result.json') -Raw | ConvertFrom-Json
$sessionId = $res.session_id

# Tokens: subagents from their transcripts, orchestrator from the claude -p result (so the total covers all model calls).
$subJson = Join-Path $dir 'raw\tokens.subagents.json'
& "$PSScriptRoot\subagent-usage-report.ps1" -StartFile $startFile -SessionId $sessionId `
    -AgentTypes 'requirement-analyst', 'stub-writer', 'test-writer', 'implementer', 'refactorer' -JsonPath $subJson | Out-Null
$sub = if (Test-Path $subJson) { Get-Content $subJson -Raw | ConvertFrom-Json } else { $null }
# modelUsage lists every model the session called (the experiment model plus small helper calls Claude Code makes itself):
# sum them all so the total covers all model calls of the run.
$orch = [ordered]@{ uncachedInput = [int64]0; cacheWrite = [int64]0; cacheRead = [int64]0; output = [int64]0; usd = 0.0 }
foreach ($mu in $res.modelUsage.PSObject.Properties) {
    $orch.uncachedInput += [int64]$mu.Value.inputTokens; $orch.cacheWrite += [int64]$mu.Value.cacheCreationInputTokens
    $orch.cacheRead += [int64]$mu.Value.cacheReadInputTokens; $orch.output += [int64]$mu.Value.outputTokens; $orch.usd += [double]$mu.Value.costUSD
}
$subTot = if ($sub) { [ordered]@{ uncachedInput = [int64]$sub.total.input; cacheWrite = [int64]($sub.total.w5m + $sub.total.w1h)
    cacheRead = [int64]$sub.total.read; output = [int64]$sub.total.output; usd = [double]$sub.total.cost } } else { $null }
$all = [ordered]@{}
foreach ($k in 'uncachedInput', 'cacheWrite', 'cacheRead', 'output', 'usd') { $all[$k] = $orch[$k] + $(if ($subTot) { $subTot[$k] } else { 0 }) }
Write-Json ([ordered]@{ orchestrator = $orch; subagents = $subTot; total = $all; subagentGroups = $(if ($sub) { $sub.groups } else { $null }); priceDate = $(if ($sub) { $sub.priceDate } else { $null }) }) (Join-Path $dir 'tokens.json')

Write-Json ([ordered]@{ requirement = $Requirement; runId = $RunId; condition = $Condition; sessionId = $sessionId
    start = $start.ToUniversalTime().ToString('o'); end = $end.ToUniversalTime().ToString('o'); seconds = [int]($end - $start).TotalSeconds; model = $Config.Model }) (Join-Path $dir 'meta.json')

# Archive the run state and the generated AL (the generated files are what manual modification is measured against).
Save-RunArchive $dir $req
