# Boundary test of scripts/windows/check_repeat_count.ps1: 1 and 200 are
# accepted and echoed; 0, 201, a fraction, a word and an empty input are
# refused with exit 1 and the exact message. Exits 1 on the first case
# that answers otherwise.
#
#   pwsh scripts/windows/check_repeat_count_test.ps1
$ErrorActionPreference = "Stop"
$Script = Join-Path $PSScriptRoot "check_repeat_count.ps1"
$Failures = 0

function Check-Case([string] $Text, [int] $ExpectedExit, [string] $ExpectedOutput) {
  $ErrorFile = New-TemporaryFile
  $Output = & pwsh -NoProfile -File $Script $Text 2> $ErrorFile.FullName
  $Exit = $LASTEXITCODE
  $ErrorText = (Get-Content -Raw $ErrorFile.FullName)
  Remove-Item $ErrorFile.FullName
  if ($null -eq $ErrorText) { $ErrorText = "" }
  $Actual = if ($ExpectedExit -eq 0) { "$Output".Trim() } else { $ErrorText.Trim() }
  if ($Exit -ne $ExpectedExit -or $Actual -ne $ExpectedOutput) {
    Write-Output "FAIL '$Text': exit $Exit, '$Actual'; expected exit $ExpectedExit, '$ExpectedOutput'"
    $script:Failures++
  } else {
    Write-Output "ok '$Text': exit $Exit, '$Actual'"
  }
}

Check-Case "1" 0 "1"
Check-Case "200" 0 "200"
Check-Case "0" 1 "runs must be a whole number from 1 to 200, got '0'"
Check-Case "201" 1 "runs must be a whole number from 1 to 200, got '201'"
Check-Case "1.5" 1 "runs must be a whole number from 1 to 200, got '1.5'"
Check-Case "fifty" 1 "runs must be a whole number from 1 to 200, got 'fifty'"
Check-Case "" 1 "runs must be a whole number from 1 to 200, got ''"

if ($Failures -gt 0) { exit 1 }
Write-Output "check_repeat_count.ps1: every boundary case answered as expected"
