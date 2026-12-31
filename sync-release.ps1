$ErrorActionPreference = 'Stop'
$origin = $env:SZ_RELEASE_ORIGIN
if (!$origin -or $origin -notmatch '\Ahttps://[A-Za-z0-9.-]+\z') { throw 'Configure the HTTPS release origin before synchronization.' }
. "$PSScriptRoot/release-common.ps1"

function Get-SzMetadata([string]$Uri, [string]$Label, [switch]$GitHub) {
    $request = @{ Uri = $Uri; Method = 'Get'; TimeoutSec = 20; MaximumRedirection = 0; ErrorAction = 'Stop' }
    if ($GitHub -and $env:GH_TOKEN) {
        $request.Headers = @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' }
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $value = Invoke-RestMethod @request
            return ,$value
        } catch {
            $status = [int]$_.Exception.Response.StatusCode
            if ($attempt -eq 3 -or ($status -gt 0 -and $status -lt 500 -and $status -notin 408,429)) {
                throw "Cannot read $Label (HTTP $status, attempt $attempt)."
            }
            Write-Warning "Cannot read $Label. Retrying after attempt $attempt."
            Start-Sleep -Seconds (3 * $attempt)
        }
    }
}

function Assert-SzAsset($Release, $Tag, $Name, $Size, $Hash, [bool]$Prerelease) {
    $asset = @($Release.assets | Where-Object { $_.name -ceq $Name })
    if ($Release -is [array] -or $Release.tag_name -isnot [string] -or $Release.tag_name -cne $Tag -or
        $Release.draft -isnot [bool] -or $Release.draft -or
        $Release.prerelease -isnot [bool] -or $Release.prerelease -ne $Prerelease -or
        $asset.Count -ne 1 -or $asset[0].name -isnot [string] -or $asset[0].state -cne 'uploaded' -or
        ($asset[0].size -isnot [int] -and $asset[0].size -isnot [long]) -or
        $asset[0].size -ne $Size -or $asset[0].digest -cne "sha256:$Hash" -or
        $asset[0].browser_download_url -cne "https://github.com/$szRepo/releases/download/$Tag/$Name" -or
        ($Prerelease -and $Release.assets.name -contains 'SZ-Tools.exe') -or
        (!$Prerelease -and $Release.assets.name -contains 'SZ-Tools-Setup.exe')) {
        throw "GitHub metadata mismatch for $Tag / $Name."
    }
}

function Test-SzManualNotice($release) {
    return ($release -isnot [array] -and $release.version -is [string] -and
        $release.version -cmatch $szSetupVersion -and [version]$release.version -ge [version]'2.0.0.0' -and
        !$release.PSObject.Properties['package_type'] -and
        $release.notes -is [string] -and $release.notes.Contains('stalzone-tools.online') -and
        $release.download_url -is [string] -and $release.download_url -ceq '' -and
        $release.sha256 -is [string] -and $release.sha256 -ceq '' -and
        $release.sig -is [string] -and $release.sig -ceq '' -and
        ($release.size -is [int] -or $release.size -is [long]) -and $release.size -eq 0)
}

# During the 2.x migration read only metadata. The installer is published separately.
$release = Get-SzMetadata "$origin/api/v1/version/latest" '1.x manifest'
if (Test-SzManualNotice $release) {
    if ($release.min_supported_version -isnot [string] -or $release.min_supported_version -cne '1.4.8') {
        throw 'Expected the text-only 1.x migration notice and unchanged minimum version.'
    }
    $setup = Get-SzMetadata "$origin/api/v1/version/installer/latest" 'installer manifest'
    Assert-SzManifest $setup -Installer
    if ($release.version -cne $setup.version) { throw 'Installer and migration versions differ.' }

    # The notice has no legacy digest. Pin the last approved single-file build separately.
    $api = "https://api.github.com/repos/$szRepo/releases"
    $latest = Get-SzMetadata "$api/latest" 'GitHub Latest' -GitHub
    $legacyHash = '73f1f25887a4b431e02f0faeb0be5249432a6c8e23cd4dde3860a2b099d08fe2'
    Assert-SzAsset $latest 'v1.4.8.1' 'SZ-Tools.exe' 40058880 $legacyHash $false
    $tag = "v$($setup.version)"
    $installer = Get-SzMetadata "$api/tags/$tag" 'GitHub installer release' -GitHub
    Assert-SzAsset $installer $tag 'SZ-Tools-Setup.exe' $setup.size $setup.sha256 $true
    Write-Output "Manual installation notice verified. Checked Latest v1.4.8.1 and signed installer $tag against GitHub metadata. No downloads or changes."
    return
}

Assert-SzManifest $release
$tag = "v$($release.version)"
$url = "$origin/download/SZ-Tools-$($release.version).exe"
# The API and the public website can have different hosts. The 1.x signature
# covers the version and hash only. Accept the canonical site URL for comparison
# with Latest, but never use the manifest to choose a download host.
$siteUrl = "https://stalzone-tools.online/download/SZ-Tools-$($release.version).exe"
if ($release.download_url -isnot [string] -or $release.download_url -cnotin @($url, $siteUrl)) { throw 'Unexpected production EXE URL.' }

$headers = @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' }
$latest = Invoke-RestMethod "https://api.github.com/repos/$szRepo/releases/latest" -Headers $headers -SkipHttpErrorCheck -StatusCodeVariable status
if ($status -notin @(200, 404)) { throw "GitHub latest release request failed: HTTP $status" }
if ($status -eq 200 -and ($latest.tag_name -cnotmatch '^v1\.' -or
    $latest.tag_name.Substring(1) -cnotmatch $szLegacyVersion -or $latest.draft -or $latest.prerelease -or
    $latest.assets.name -contains 'SZ-Tools-Setup.exe')) {
    throw 'GitHub Latest must be a stable 1.x single-file release.'
}
if ($status -eq 200 -and $latest.tag_name -eq $tag) {
    $asset = @($latest.assets | Where-Object { $_.name -ceq 'SZ-Tools.exe' })
    if ($asset.Count -ne 1 -or $asset[0].digest -cne "sha256:$($release.sha256)") { throw "Published file differs from production for $tag. Publish a new version number." }
    Write-Output "$tag is already synchronized."
    return
}
if ($release.download_url -cne $url) { throw 'Unexpected production EXE URL for download.' }
if ($status -eq 200 -and [version]($latest.tag_name.TrimStart('v')) -gt [version]$release.version) {
    Write-Output "Ignoring older VPS version $tag."
    return
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ("sz-release-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $temp | Out-Null
$exe = Join-Path $temp 'SZ-Tools.exe'
$manifest = Join-Path $temp 'version.json'
try {
    Invoke-WebRequest $url -MaximumRedirection 0 -OutFile $exe -TimeoutSec 180
    $release | ConvertTo-Json | Set-Content -LiteralPath $manifest -Encoding utf8
    $notes = if ($release.notes) { [string]$release.notes } else { "Выпуск SZ Tools $($release.version)." }
    & "$PSScriptRoot/publish-release.ps1" -Exe $exe -Manifest $manifest -Changes $notes
} finally {
    [IO.File]::Delete($exe)
    [IO.File]::Delete($manifest)
    [IO.Directory]::Delete($temp)
}
