<#
.SYNOPSIS  Measure code coverage of the requirement's production code (RQ1) with the BC test runner service.
.DESCRIPTION
  Downloads the code coverage of the last run-tests.ps1 run from the Test Runner Service (SOAP GetCodeCoverage). Coverage is the share of executable lines
  (LineType 'Code') with NoOfHits > 0 in the production objects of the requirement (objects declared in
  production_folder). Test codeunits are excluded.
  Needs the service url and credentials. Url: testRunnerServiceUrl in .altestrunner\config.json.
  Credentials: $env:BC_USERNAME / $env:BC_PASSWORD (same as run-tests.ps1).
.OUTPUT    .tdd/<Requirement>.coverage.json { requirement, objects[], codeLines, coveredLines, percent, perObject[] }
#>
param([Parameter(Mandatory)][string]$Requirement)
. "$PSScriptRoot\common.ps1"

$req = Get-Requirement $Requirement
$out = Join-Path $TddDir "$Requirement.coverage.json"
Remove-Item $out -ErrorAction SilentlyContinue

$cfgPath = Join-Path $RepoRoot '.altestrunner\config.json'
if (-not (Test-Path $cfgPath)) { throw "Missing $cfgPath (testRunnerServiceUrl)." }
$url = (Get-Content $cfgPath -Raw | ConvertFrom-Json).testRunnerServiceUrl
if (-not $url) { throw 'testRunnerServiceUrl is not set in .altestrunner\config.json' }
$cred = New-Object pscredential($env:BC_USERNAME, (ConvertTo-SecureString $env:BC_PASSWORD -AsPlainText -Force))

function Invoke-Soap([string]$Body, [string]$Action) {
    $r = Invoke-WebRequest -Uri $url -Method Post -ContentType 'application/xml' -Body $Body `
        -Headers @{ SOAPAction = $Action } -Credential $cred -UseBasicParsing
    [xml]$r.Content
}
$ns = 'xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:tes="urn:microsoft-dynamics-schemas/codeunit/TestRunner"'

# 1. nothing to run: the Test Runner Service page extension on 'Command Line Test Tool' records coverage during the
#    run-tests.ps1 run (Run-TestsInBcContainer -extensionId ...) and stores it; this script reads the stored result of
#    the LAST such run. Call it right after the run-tests.ps1 run whose coverage you want.

# 2. download coverage (CSV: ObjectType,ObjectID,LineType,LineNo,NoOfHits)
$get = "<soapenv:Envelope $ns><soapenv:Header/><soapenv:Body><tes:GetCodeCoverage/></soapenv:Body></soapenv:Envelope>"
$x = Invoke-Soap $get 'Read'
$csv = $x.Envelope.Body.GetCodeCoverage_Result.InnerText
$rows = @(ConvertFrom-Csv $csv -Header ObjectType, ObjectID, LineType, LineNo, NoOfHits)

# 3. production object ids = objects declared under production_folder
$ids = @()
$prodDir = Join-Path $RepoRoot $req.production_folder
Get-ChildItem $prodDir -Recurse -File -Filter *.al | ForEach-Object {
    foreach ($m in [regex]::Matches((Get-Content $_.FullName -Raw), '(?im)^\s*(?:table|tableextension|page|pageextension|codeunit|report|query|enum|enumextension|interface)\s+(\d+)\b')) { $ids += $m.Groups[1].Value }
}
$ids = @($ids | Select-Object -Unique)

$per = @()
foreach ($id in $ids) {
    $code = @($rows | Where-Object { $_.ObjectID -eq $id -and $_.LineType -eq 'Code' })
    $per += [pscustomobject]@{ objectId = $id; codeLines = $code.Count; coveredLines = @($code | Where-Object { [int]$_.NoOfHits -gt 0 }).Count }
}
$tot = ($per | Measure-Object codeLines -Sum).Sum; $cov = ($per | Measure-Object coveredLines -Sum).Sum
$result = [ordered]@{
    requirement = $Requirement; objects = $ids; codeLines = [int]$tot; coveredLines = [int]$cov
    percent = $(if ($tot) { [math]::Round(100.0 * $cov / $tot, 1) } else { $null }); perObject = $per
}
Write-Json $result $out
Write-RunLog 'coverage' $(if ($tot) { "$($result.percent)%" } else { 'NO_COVERAGE_DATA' })
$result | ConvertTo-Json -Depth 5
