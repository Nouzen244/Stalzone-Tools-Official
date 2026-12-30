$ErrorActionPreference = 'Stop'
$origin = $env:SZ_RELEASE_ORIGIN
if (!$origin -or $origin -notmatch '^https://[A-Za-z0-9.-]+$') { throw 'Configure the HTTPS release origin before synchronization.' }
. "$PSScriptRoot/release-common.ps1"
$release = Invoke-RestMethod "$origin/api/v1/version/latest" -TimeoutSec 25
# Starting with the first published installer, 1.x clients get a text-only
# notice. It must not trigger any download, GitHub request or write.
if ($release -isnot [array] -and $release.version -is [string] -and
    $release.version -cmatch $szSetupVersion -and [version]$release.version -ge [version]'2.0.0.0' -and
    !$release.PSObject.Properties['package_type'] -and
    $release.notes -is [string] -and $release.notes.Contains('stalzone-tools.online') -and
    $release.download_url -is [string] -and $release.download_url -ceq '' -and
    $release.sha256 -is [string] -and $release.sha256 -ceq '' -and
    $release.sig -is [string] -and $release.sig -ceq '' -and
    ($release.size -is [int] -or $release.size -is [long]) -and $release.size -eq 0) {
    Write-Output 'Manual installation notice. No 1.x file to synchronize.'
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
