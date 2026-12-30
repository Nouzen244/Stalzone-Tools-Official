# Production public key (Ed25519, DER SubjectPublicKeyInfo). Never accept a key from a manifest.
$szPublicKey = '302a300506032b65700321007f78f5b9734354199cf822177cd6e482536187202fef5cbae2df6f8f23a4c0fc'
$szRepo = 'Nouzen244/Stalzone-Tools-Official'
$szLegacyVersion = '^1\.[0-9]+\.[0-9]+(?:\.[0-9]+)?\z'
$szSetupVersion = '^(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){3}\z'

function Assert-SzManifest {
    param($Release, [switch] $Installer)

    $version = $Release.version
    $hash = $Release.sha256
    if ($Release -is [array] -or $version -isnot [string] -or
        $hash -isnot [string] -or $hash -cnotmatch '^[0-9a-f]{64}\z' -or
        $Release.sig -isnot [string] -or $Release.sig -cnotmatch '^[0-9a-f]{128}\z') {
        throw 'Invalid production release manifest.'
    }
    if ($hash -in @(
        '943225991862b1bf3fb4979ad7b2b8105ba3b6f138c3d48f80c8611f43dffa19',
        '3f4d779b7311dfbb2eb5f2403fca4b7425dee4337892cfdb589267476cdc39bf'
    ) -or $version -match '^0*1\.0*4\.0*8\.0*2\z') {
        throw 'Withdrawn Windows release.'
    }
    if ($Installer) {
        $size = $Release.size
        $url = $Release.download_url
        if ($Release.package_type -isnot [string] -or $Release.package_type -cne 'inno-setup' -or
            $version -cnotmatch $szSetupVersion -or [version]$version -lt [version]'2.0.0.0' -or
            ($version.Split('.') | Where-Object { [int]$_ -gt 65535 }) -or
            ($size -isnot [int] -and $size -isnot [long]) -or $size -lt 2 -or $size -gt 500MB -or
            $url -isnot [string] -or $url -cnotin @(
                "https://stalzone-tools.online/download/SZ-Tools-Setup-$version.exe",
                "https://github.com/$szRepo/releases/download/v$version/SZ-Tools-Setup.exe"
            )) {
            throw 'Invalid Inno Setup release manifest.'
        }
        $message = "SZ-Tools inno-setup $version $hash $size $url"
    } else {
        if ($version -cnotmatch $szLegacyVersion -or $Release.PSObject.Properties['package_type'] -or
            $Release.download_url -match 'SZ-Tools-Setup') {
            throw 'Only signed 1.x single-file releases belong in the legacy channel.'
        }
        $message = "SZ-Tools $version $hash"
    }
    # Pass data as arguments, never as JavaScript source. Works in Windows PowerShell and pwsh.
    @'
const {createPublicKey,verify}=require("node:crypto");
const [key,message,signature]=process.argv.slice(2);
const publicKey=createPublicKey({key:Buffer.from(key,"hex"),format:"der",type:"spki"});
process.exit(verify(null,Buffer.from(message,"utf8"),publicKey,Buffer.from(signature,"hex"))?0:1);
'@ | node - $szPublicKey $message $Release.sig
    if ($LASTEXITCODE -ne 0) { throw 'Production signature verification failed.' }
}

function Invoke-SzRelease {
    param([string] $Exe, [string] $Manifest, [string] $Changes, [switch] $Installer, [switch] $Publish)

    $file = Get-Item -LiteralPath $Exe
    $release = Get-Content -LiteralPath $Manifest -Raw -Encoding utf8 | ConvertFrom-Json
    Assert-SzManifest $release -Installer:$Installer
    $version = $release.version
    $tag = "v$version"
    $asset = if ($Installer) { 'SZ-Tools-Setup.exe' } else { 'SZ-Tools.exe' }
    if ($Installer) {
        if ($file.Name -cnotin @($asset, "SZ-Tools-Setup-$version.exe") -or $file.Length -ne $release.size) {
            throw 'Unexpected installer filename or size.'
        }
        $stream = $file.OpenRead()
        try {
            if ($stream.ReadByte() -ne 77 -or $stream.ReadByte() -ne 90) { throw 'Invalid installer EXE header.' }
        } finally { $stream.Dispose() }
    } elseif ($file.Extension -ne '.exe' -or $file.Name -match 'Setup') {
        throw 'Expected a single-file EXE for the legacy channel.'
    }
    $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -cne $release.sha256) { throw 'EXE does not match the signed production release manifest.' }
    if (!$Publish) {
        Write-Output "Verified locally: https://github.com/$szRepo/releases/download/$tag/$asset"
        return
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
    $api = "https://api.github.com/repos/$szRepo/releases"

    function Get-ChannelReleases {
        $page = 1
        do {
            $batch = Invoke-RestMethod "${api}?per_page=100&page=$page" -Headers $headers
            foreach ($item in $batch) {
                if ($item.tag_name -cnotmatch '^v') { continue }
                $number = $item.tag_name.Substring(1)
                if ($Installer) {
                    if ($number -cmatch $szSetupVersion -and [version]$number -ge [version]'2.0.0.0') { $item }
                } elseif ($number -cmatch $szLegacyVersion -and !$item.draft -and !$item.prerelease) {
                    $item
                }
            }
            $page++
        } while ($batch.Count -eq 100)
    }
    if (Get-ChannelReleases | Where-Object { [version]($_.tag_name.Substring(1)) -ge [version]$version }) {
        throw 'Only a newer version in this channel can be uploaded.'
    }
    $name = if ($Installer) { "SZ Tools Setup $version" } else { "SZ Tools $version" }
    $body = @"
SZ Tools — приложение для Windows с аукционом STALZONE, историей цен, расчётом крафтов и бартером. Для активации нужен ключ.

$Changes

SHA-256: $hash
"@
    $draft = Invoke-RestMethod $api -Method Post -Headers $headers -ContentType 'application/json' -Body (@{
        tag_name = $tag; name = $name; draft = $true; prerelease = $Installer.IsPresent; body = $body
    } | ConvertTo-Json)
    if (!$draft.draft -or $draft.tag_name -cne $tag -or $draft.prerelease -ne $Installer.IsPresent -or
        $draft.id -notmatch '^[1-9][0-9]*\z') { throw 'Unexpected GitHub draft.' }
    $upload = "https://uploads.github.com/repos/$szRepo/releases/$($draft.id)/assets"
    $uploaded = Invoke-RestMethod "${upload}?name=$asset" -Headers $headers -Method Post -ContentType 'application/octet-stream' -InFile $file.FullName
    if ($uploaded.name -cne $asset -or $uploaded.state -ne 'uploaded' -or
        $uploaded.size -ne $file.Length -or $uploaded.digest -cne "sha256:$hash") {
        throw 'GitHub asset verification failed. The release remains a draft.'
    }
    $patch = @{ draft = $false; prerelease = $Installer.IsPresent }
    if (!$Installer) { $patch.make_latest = 'true' }
    $published = Invoke-RestMethod "$api/$($draft.id)" -Method Patch -Headers $headers -ContentType 'application/json' -Body ($patch | ConvertTo-Json)
    if ($published.draft -or !$published.published_at -or $published.tag_name -cne $tag -or
        $published.prerelease -ne $Installer.IsPresent) { throw 'Unexpected published GitHub release.' }

    if (!$Installer) {
        Get-ChannelReleases |
            Where-Object { $_.id -match '^[1-9][0-9]*\z' -and $_.assets.name -ccontains 'SZ-Tools.exe' -and $_.assets.name -notcontains 'SZ-Tools-Setup.exe' } |
            Sort-Object { [version]($_.tag_name.Substring(1)) } -Descending |
            Select-Object -Skip 3 |
            ForEach-Object { Invoke-RestMethod "$api/$($_.id)" -Method Delete -Headers $headers | Out-Null }
    }
    $published.html_url
}
