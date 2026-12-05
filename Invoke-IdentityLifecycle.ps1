<#
.SYNOPSIS
Joiner / mover / leaver processing from an HR export.
.EXAMPLE
./Invoke-IdentityLifecycle.ps1 -Demo
Plans against the sample directory. Needs no domain and changes nothing.
.EXAMPLE
./Invoke-IdentityLifecycle.ps1 -HrFeed .\hr.csv -SearchBase 'OU=Staff,DC=lab,DC=local' -Apply -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$HrFeed = "$PSScriptRoot/samples/hr-feed.csv",
    [string]$RoleMapPath = "$PSScriptRoot/config/role-map.json",
    [string]$SearchBase,
    [int]$MaxLeaverPercent = 20,
    [string]$LogPath = "$PSScriptRoot/logs/lifecycle-$(Get-Date -Format yyyyMMdd-HHmmss).csv",
    [switch]$Demo,
    [switch]$Apply
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/src/IdentityLifecycle.psm1" -Force

if ($Demo -and $Apply) { throw '-Demo never changes anything, so it cannot be combined with -Apply.' }
if (-not $Demo -and -not $SearchBase) { throw 'Give -SearchBase, or use -Demo.' }

$roleMap = Get-Content $RoleMapPath -Raw | ConvertFrom-Json
$feed = @(Import-HrFeed -Path $HrFeed -RoleMap $roleMap)
$directory = if ($Demo) { @(Get-Content "$PSScriptRoot/samples/directory.json" -Raw | ConvertFrom-Json) }
             else { @(Get-DirectorySnapshot -SearchBase $SearchBase) }

$plan = @(Get-LifecyclePlan -HrFeed $feed -Directory $directory -RoleMap $roleMap)
Assert-LifecycleSafety -Plan $plan -EnabledCount @($directory | Where-Object Enabled).Count -MaxLeaverPercent $MaxLeaverPercent

foreach ($a in $plan) {
    "[$($a.Action.ToUpper())] $($a.SamAccountName) - $($a.Reason)"
    if ($a.AddGroups) { "    + $($a.AddGroups -join ', ')" }
    if ($a.RemoveGroups) { "    - $($a.RemoveGroups -join ', ')" }
}
"$($plan.Count) action(s) planned."

if ($Apply) {
    $results = @(Invoke-LifecyclePlan -Plan $plan -RoleMap $roleMap)
    # Temporary passwords go to the screen once and never into the log.
    $results | Where-Object { $_.TemporaryPassword -and $_.Result -eq 'Success' } |
        Format-Table SamAccountName, TemporaryPassword
    if (-not $WhatIfPreference) {
        New-Item -ItemType Directory -Force (Split-Path $LogPath) | Out-Null
        $results | Select-Object * -ExcludeProperty TemporaryPassword | Export-Csv $LogPath -NoTypeInformation
        Write-Host "Audit log: $LogPath"
    }
    if (@($results | Where-Object Result -eq 'Failed').Count) { exit 1 }
}
