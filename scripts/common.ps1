# Shared helpers, dot-sourced by the other scripts.
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:Config   = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'config.psd1')
$script:TddDir   = Join-Path $RepoRoot '.tdd'
New-Item -ItemType Directory -Force -Path $TddDir | Out-Null

# Fallback for container credentials when the environment variables are not set: scripts\local.credentials.psd1
# (git-ignored), e.g. @{ BC_USERNAME = 'user'; BC_PASSWORD = 'secret' }
$credFile = Join-Path $PSScriptRoot 'local.credentials.psd1'
if ((-not $env:BC_USERNAME -or -not $env:BC_PASSWORD) -and (Test-Path $credFile)) {
    $c = Import-PowerShellDataFile $credFile
    if (-not $env:BC_USERNAME) { $env:BC_USERNAME = $c.BC_USERNAME }
    if (-not $env:BC_PASSWORD) { $env:BC_PASSWORD = $c.BC_PASSWORD }
}

function Get-AppFolder { (Resolve-Path (Join-Path $RepoRoot $Config.AppFolder)).Path }

function Get-Requirement([string]$Id) {
    # Minimal front-matter parser: "key: value" lines between the first two '---' lines.
    $path = Join-Path $RepoRoot "requirements\$Id.md"
    if (-not (Test-Path $path)) { throw "Requirement file not found: $path" }
    $lines = Get-Content $path
    $meta = @{}
    $inside = $false
    foreach ($l in $lines) {
        if ($l.Trim() -eq '---') { if ($inside) { break } else { $inside = $true; continue } }
        if ($inside -and $l -match '^\s*([A-Za-z_]+)\s*:\s*(.*?)\s*$') { $meta[$Matches[1]] = $Matches[2].Trim('"', "'") }
    }
    $meta
}

function Write-Json($Object, [string]$Path) {
    $Object | ConvertTo-Json -Depth 8 | Set-Content -Path $Path -Encoding UTF8
}

function Write-RunLog([string]$Step, [string]$Verdict, [int]$Round = 0) {
    $entry = [ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); step = $Step; round = $Round; verdict = $Verdict }
    Add-Content -Path (Join-Path $TddDir 'run-log.jsonl') -Value ($entry | ConvertTo-Json -Compress) -Encoding UTF8
}

# After reset-run.ps1: make sure every fixture stub of the requirement is really in the app folder (retry once; throw if not).
# A run must never start without its stub: that would be recorded as a failure of the approach, not of the setup.
function Assert-StubsInPlace([string]$Id) {
    $stubRoot = Join-Path $RepoRoot "stubs\$Id"
    foreach ($s in @(Get-ChildItem $stubRoot -Recurse -File -Filter '*.stub' -ErrorAction SilentlyContinue)) {
        $dest = Join-Path $RepoRoot (($s.FullName.Substring($stubRoot.Length).TrimStart([char]92)) -replace '\.stub$', '')
        if (-not (Test-Path $dest)) {
            New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
            Copy-Item $s.FullName $dest -Force
            Start-Sleep -Milliseconds 500
        }
        if (-not (Test-Path $dest)) { throw "Stub could not be installed: $dest" }
    }
}

# Archive folder of one experiment run: runs\<condition>\<Requirement>\<RunId>, the condition follows from the run id prefix.
function Get-RunDir([string]$Requirement, [string]$RunId) {
    $cond = switch -regex ($RunId) { '^bl-' { 'baseline' } '^fw2-' { 'framework-v2' } '^fw-' { 'framework-v1' } default { throw "Unknown run id prefix: $RunId" } }
    Join-Path $RepoRoot "runs\$cond\$Requirement\$RunId"
}

# Copy the run state (.tdd) and the requirement's AL files into the run folder:
#   run-log.jsonl, <Req>.scenarios.md   -> run folder
#   verdicts, results, coverage         -> results\
#   test and production AL              -> code\  (suffix .archived: alc.exe compiles every *.al below the project root)
#   everything else (xunit, compile result, frozen lists, snapshots) -> raw\ (git-ignored)
function Save-RunArchive([string]$Dir, $Req) {
    $res = Join-Path $Dir 'results'; $raw = Join-Path $Dir 'raw'
    New-Item -ItemType Directory -Force $res, $raw | Out-Null
    foreach ($f in Get-ChildItem $TddDir -Force) {
        $target = switch -regex ($f.Name) {
            '^run-log\.jsonl$|\.scenarios\.md$' { $Dir }
            '\.(red|green)\.(result|verdict)\.json$|\.coverage\.json$' { $res }
            default { $raw }
        }
        Copy-Item $f.FullName $target -Recurse -Force
    }
    $code = Join-Path $Dir 'code'
    foreach ($f in $Req.test_folder, $Req.production_folder) {
        if ($f -and (Test-Path (Join-Path $RepoRoot $f))) {
            New-Item -ItemType Directory -Force (Split-Path (Join-Path $code $f)) | Out-Null
            Copy-Item (Join-Path $RepoRoot $f) (Join-Path $code $f) -Recurse -Force
        }
    }
    Get-ChildItem $code -Recurse -File -Filter *.al -ErrorAction SilentlyContinue | Rename-Item -NewName { $_.Name + '.archived' }
}
