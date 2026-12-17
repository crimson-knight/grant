# Checks the "runs" input of .github/workflows/windows-lock-wait-repeat.yml:
# a whole number from 1 to 200. Writes the number and exits 0, or writes
# "runs must be a whole number from 1 to 200, got '<text>'" to the error
# stream and exits 1.
#
#   pwsh scripts/windows/check_repeat_count.ps1 50
param([Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Text)

$Runs = 0
if (-not [int]::TryParse($Text, [ref]$Runs) -or $Runs -lt 1 -or $Runs -gt 200) {
  [Console]::Error.WriteLine("runs must be a whole number from 1 to 200, got '$Text'")
  exit 1
}
Write-Output $Runs
exit 0
