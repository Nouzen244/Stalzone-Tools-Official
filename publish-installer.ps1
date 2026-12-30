<#
.SYNOPSIS
Checks a signed 2.x or newer installer offline. Requires PowerShell and Node.js.
.DESCRIPTION
By default this verifies the real production signature, file size, MZ header and SHA-256
locally and prints the expected tag-specific GitHub URL. No credentials are requested.
Only -Publish creates a GitHub prerelease. It never promotes Latest or deletes releases.
.EXAMPLE
./publish-installer.ps1 -Setup ./SZ-Tools-Setup.exe -Manifest ./installer.json
#>
param(
    [Parameter(Mandatory)] [string] $Setup,
    [Parameter(Mandatory)] [string] $Manifest,
    [string] $Changes = '',
    [switch] $Publish
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/release-common.ps1"
Invoke-SzRelease -Exe $Setup -Manifest $Manifest -Changes $Changes -Installer -Publish:$Publish
