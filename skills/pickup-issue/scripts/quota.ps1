#Requires -Version 7
param([string] $StateDir)

. (Join-Path $PSScriptRoot 'decide.ps1')
if (-not $StateDir) { $StateDir = Get-PickupStateDir }
$now = Get-Date
$hold = Get-UsageHold $StateDir $now
if ($hold) { $hold; exit 1 }
if (-not (Read-RateLimits $StateDir)) { 'usage not checked: no readable usage.json' }
