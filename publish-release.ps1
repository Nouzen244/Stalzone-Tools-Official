# Existing manual and scheduled publication entry point, restricted to signed 1.x executables.
param(
    [Parameter(Mandatory)] [string] $Exe,
    [Parameter(Mandatory)] [string] $Manifest,
    [Parameter(Mandatory)] [string] $Changes
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/release-common.ps1"
Invoke-SzRelease -Exe $Exe -Manifest $Manifest -Changes $Changes -Publish
