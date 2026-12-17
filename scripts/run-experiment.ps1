<#
.SYNOPSIS  Run the whole experiment: requirements x {framework, baseline} x runs, interleaved (3.2).
.DESCRIPTION
  Order: for each run number 1..N, for each requirement, the two conditions are run back to back and the order
  alternates (run + requirement index odd/even), so environment or model-service drift does not favour one approach.
  Run ids: fw-01..fw-05 and bl-01..bl-05. Finished runs (folder exists) are skipped, so the script can be restarted.
  A run that hangs is killed after -TimeoutMinutes and recorded as an infrastructure failure in runs/_logs/experiment.log
  (its half-written folder is renamed <RunId>.FAILED and is NOT counted; the run is redone on the next start).
.PARAMETER Requirements  default R1..R5
.PARAMETER Runs          runs per requirement and condition (the thesis fixes 5)
#>
param(
    [string[]]$Requirements = @('R1', 'R2', 'R3', 'R4', 'R5'),
    [int]$Runs = 5,
    [int]$TimeoutMinutes = 60,
    [ValidateSet('', 'framework-v2')][string]$Only = ''   # 'framework-v2': run only the framework with the mitigations (ids fw2-01.., baseline and v1 untouched)
)
$ErrorActionPreference = 'Continue'
$script:consecutiveFailures = 0
$repo = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $repo 'runs\_logs'
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir 'experiment.log'
function Log([string]$m) { $l = "{0}  {1}" -f (Get-Date).ToUniversalTime().ToString('o'), $m; Add-Content $log $l -Encoding UTF8; Write-Host $l }

function Invoke-OneRun([string]$Condition, [string]$Req, [int]$N) {
    $prefix = switch ($Condition) { 'framework' { 'fw' } 'framework-v2' { 'fw2' } default { 'bl' } }
    $id = '{0}-{1:D2}' -f $prefix, $N
    $cond = switch ($Condition) { 'framework' { 'framework-v1' } default { $Condition } }
    $folder = Join-Path $repo "runs\$cond\$Req\$id"
    if (Test-Path $folder) { Log "SKIP   $Req $id (exists)"; return }
    $script = if ($Condition -like 'framework*') { 'run-framework.ps1' } else { 'run-baseline.ps1' }
    Log "START  $Req $id"
    $out = Join-Path $logDir "$Req-$id.console.log"
    $argList = @('-NoProfile', '-File', ('"' + (Join-Path $PSScriptRoot $script) + '"'), '-Requirement', $Req, '-RunId', $id)
    if ($Condition -eq 'framework-v2') { $argList += @('-Condition', 'framework-v2') }
    $p = Start-Process powershell -ArgumentList $argList `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError "$out.err"
    if (-not $p.WaitForExit($TimeoutMinutes * 60 * 1000)) {
        Log "TIMEOUT $Req $id after $TimeoutMinutes min - killing"
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path (Join-Path $folder 'meta.json'))) {
        if (Test-Path $folder) { Rename-Item $folder "$id.FAILED-$(Get-Date -Format yyyyMMddHHmmss)" }
        $script:consecutiveFailures++
        Log "FAILED $Req $id (no meta.json: infrastructure failure, see runs\_logs\$Req-$id.console.log.err; it is redone on the next start)"
        if ($script:consecutiveFailures -ge 3) { Log 'ABORT  3 failures in a row - stopping the experiment'; exit 1 }
        return
    }
    $script:consecutiveFailures = 0
    $m = if (Test-Path (Join-Path $folder 'meta.json')) { Get-Content (Join-Path $folder 'meta.json') -Raw | ConvertFrom-Json } else { $null }
    $state = if ($m.finalState) { $m.finalState } else { 'see run-log' }
    Log ("DONE   {0} {1} {2}s state={3}" -f $Req, $id, $m.seconds, $state)
}

if ($Only -eq 'framework-v2') {
    Log "EXPERIMENT start (framework-v2 only): $($Requirements -join ',') x $Runs runs"
    for ($n = 1; $n -le $Runs; $n++) { foreach ($r in $Requirements) { Invoke-OneRun 'framework-v2' $r $n } }
} else {
    Log "EXPERIMENT start: $($Requirements -join ',') x 2 conditions x $Runs runs"
    for ($n = 1; $n -le $Runs; $n++) {
        for ($i = 0; $i -lt $Requirements.Count; $i++) {
            $order = if ((($n + $i) % 2) -eq 1) { 'framework', 'baseline' } else { 'baseline', 'framework' }
            foreach ($c in $order) { Invoke-OneRun $c $Requirements[$i] $n }
        }
    }
}
Log 'EXPERIMENT finished'
& powershell -NoProfile -File (Join-Path $PSScriptRoot 'collect.ps1') | Out-Null
Log 'results.csv and summary.md written'
