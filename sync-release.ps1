$ErrorActionPreference = 'Stop'
$origin = $env:SZ_RELEASE_ORIGIN
if (!$origin -or $origin -notmatch '^https://[A-Za-z0-9.-]+$') { throw 'Configure the HTTPS release origin before synchronization.' }
$repo = 'Nouzen244/Stalzone-Tools-Official'
$release = Invoke-RestMethod "$origin/api/v1/version/latest" -TimeoutSec 25
if ($release.version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?\z' -or $release.sha256 -notmatch '^[0-9a-f]{64}$' -or $release.sig -notmatch '^[0-9a-f]{128}$') {
    throw 'Invalid production release manifest.'
}
$tag = "v$($release.version)"
$publicKey = '302a300506032b65700321007f78f5b9734354199cf822177cd6e482536187202fef5cbae2df6f8f23a4c0fc'
node -e 'const {createPublicKey,verify}=require("node:crypto"); const [key, version, hash, signature]=process.argv.slice(1); const publicKey=createPublicKey({key:Buffer.from(key,"hex"),format:"der",type:"spki"}); process.exit(verify(null,Buffer.from("SZ-Tools "+version+" "+hash),publicKey,Buffer.from(signature,"hex"))?0:1);' $publicKey $release.version $release.sha256 $release.sig
if ($LASTEXITCODE -ne 0) { throw 'Production signature verification failed.' }

$headers = @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' }
$latest = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -Headers $headers -SkipHttpErrorCheck -StatusCodeVariable status
if ($status -notin @(200, 404)) { throw "GitHub latest release request failed: HTTP $status" }
if ($status -eq 200 -and $latest.tag_name -eq $tag) {
    $asset = $latest.assets | Where-Object { $_.name -eq 'SZ-Tools.exe' }
    if ($asset.digest -ne "sha256:$($release.sha256)") { throw "Published file differs from production for $tag. Publish a new version number." }
    Write-Output "$tag is already synchronized."
    exit 0
}
if ($status -eq 200 -and [version]($latest.tag_name.TrimStart('v')) -gt [version]$release.version) {
    Write-Output "Ignoring older VPS version $tag."
    exit 0
}

$url = "$origin/download/SZ-Tools-$($release.version).exe"
if ($release.download_url -cne $url) { throw 'Unexpected production EXE URL.' }
$temp = Join-Path ([IO.Path]::GetTempPath()) ("sz-release-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $temp | Out-Null
$exe = Join-Path $temp 'SZ-Tools.exe'
$manifest = Join-Path $temp 'version.json'
Invoke-WebRequest $url -MaximumRedirection 0 -OutFile $exe -TimeoutSec 180
$release | ConvertTo-Json | Set-Content -LiteralPath $manifest -Encoding utf8
$notes = if ($release.notes) { [string]$release.notes } else { "Выпуск SZ Tools $($release.version)." }
& "$PSScriptRoot/publish-release.ps1" -Exe $exe -Manifest $manifest -Changes $notes
