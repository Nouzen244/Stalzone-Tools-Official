param(
    [Parameter(Mandatory)] [string] $Exe,
    [Parameter(Mandatory)] [string] $Manifest,
    [Parameter(Mandatory)] [string] $Changes
)

$ErrorActionPreference = 'Stop'
$repo = 'Nouzen244/Stalzone-Tools-Official'
$asset = 'SZ-Tools.exe'
$file = Get-Item -LiteralPath $Exe
$release = Get-Content -LiteralPath $Manifest -Raw | ConvertFrom-Json
if ($release.version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?\z' -or $release.sig -notmatch '^[0-9a-f]{128}$') {
    throw 'Expected a signed production release manifest.'
}
$hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
if ($hash -ne $release.sha256 -or $file.Extension -ne '.exe') {
    throw 'EXE does not match the signed production release manifest.'
}

$token = $env:GH_TOKEN
if (!$token) {
    $credentials = "protocol=https`nhost=github.com`n`n" | git credential fill
    if ($LASTEXITCODE -ne 0) { throw 'GitHub credential lookup failed.' }
    $secret = $credentials | Where-Object { $_.StartsWith('password=') } | Select-Object -First 1
    if (!$secret) { throw 'Sign in to GitHub with Git Credential Manager.' }
    $token = $secret.Substring(9)
}
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/vnd.github+json' }
$api = "https://api.github.com/repos/$repo/releases"
$tag = "v$($release.version)"

function Get-StableReleases {
    $page = 1
    do {
        $batch = Invoke-RestMethod "${api}?per_page=100&page=$page" -Headers $headers
        $batch | Where-Object { !$_.draft -and !$_.prerelease -and $_.tag_name -match '^v[0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?\z' }
        $page++
    } while ($batch.Count -eq 100)
}

if (Get-StableReleases | Where-Object { [version]($_.tag_name.Substring(1)) -ge [version]$release.version }) {
    throw 'Only a version newer than the published releases can be uploaded.'
}

$body = @"
SZ Tools — приложение для Windows с аукционом STALZONE, историей цен, расчётом крафтов и бартером. Для активации нужен ключ.

$Changes

SHA-256: $hash
"@
$draft = Invoke-RestMethod $api -Method Post -Headers $headers -ContentType 'application/json' -Body (@{
    tag_name = $tag; name = "SZ Tools $($release.version)"; draft = $true; body = $body
} | ConvertTo-Json)
$upload = ($draft.upload_url -split '\{')[0]
$uploaded = Invoke-RestMethod "${upload}?name=$asset" -Headers $headers -Method Post -ContentType 'application/octet-stream' -InFile $file.FullName
if ($uploaded.state -ne 'uploaded' -or $uploaded.size -ne $file.Length -or $uploaded.digest -ne "sha256:$hash") {
    throw 'GitHub asset verification failed. The release remains a draft.'
}
$published = Invoke-RestMethod "$api/$($draft.id)" -Method Patch -Headers $headers -ContentType 'application/json' -Body '{"draft":false,"make_latest":"true"}'
if ($published.draft -or !$published.published_at) { throw 'GitHub did not publish the release.' }

Get-StableReleases |
    Sort-Object { [version]($_.tag_name.Substring(1)) } -Descending |
    Select-Object -Skip 3 |
    ForEach-Object { Invoke-RestMethod "$api/$($_.id)" -Method Delete -Headers $headers | Out-Null }
$published.html_url
