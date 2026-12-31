# Run with pwsh -NoProfile -File ./tests/test-release.ps1. No Pester, network or real keys.
# A child process isolates the synthetic environment from the caller's shell.
param([switch] $Child)
$ErrorActionPreference = 'Stop'
if (!$Child) {
    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $PSCommandPath -Child
    if ($LASTEXITCODE) { throw 'Offline release tests failed.' }
    return
}
$env:GH_TOKEN = 'mock'
$env:SZ_RELEASE_ORIGIN = 'https://origin.invalid'
$root = Split-Path -Parent $PSScriptRoot
$work = Join-Path $PSScriptRoot ('.fixtures-' + [guid]::NewGuid())
$env:TEMP = $env:TMP = $env:TMPDIR = $work
$repo = 'Nouzen244/Stalzone-Tools-Official'
$api = "https://api.github.com/repos/$repo/releases"
$mock = @{ latest = $null; status = 200; writes = 0; calls = 0; downloads = 0; deletes = @(); badUpload = $false }

function Assert-True($Ok, $Description) {
    if (!$Ok) { throw "FAILED: $Description" }
    Write-Output "OK $Description"
}
function Assert-Fails([scriptblock] $Action, $Pattern) {
    try { & $Action | Out-Null } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        Write-Output "OK rejected: $Pattern"
        return
    }
    throw "Expected rejection: $Pattern"
}

function git { throw 'Unexpected credential request' }
function Invoke-WebRequest($Uri, $MaximumRedirection, $OutFile, $TimeoutSec) {
    if ($Uri -cne 'https://origin.invalid/download/SZ-Tools-1.4.9.0.exe' -or $MaximumRedirection -ne 0) {
        throw "Unexpected download: $Uri"
    }
    $mock.downloads++
    [IO.File]::WriteAllText($OutFile, $mock.payload)
}
function Invoke-RestMethod($Uri, $Headers, $Method = 'Get', $TimeoutSec, [switch]$SkipHttpErrorCheck,
                           $StatusCodeVariable, $ContentType, $Body, $InFile, $MaximumRedirection) {
    $mock.calls++
    if ($mock.verify) {
        if ($Method -cne 'Get' -or $null -eq $MaximumRedirection -or $MaximumRedirection -ne 0 -or $Body -or $InFile) {
            throw 'Expected a metadata GET without redirects'
        }
        if ($mock.outage -gt 0) { $mock.outage--; throw 'Temporary network failure' }
        if ($Uri -ceq 'https://origin.invalid/api/v1/version/latest' -and !$Headers) { return $mock.source }
        if ($Uri -ceq 'https://origin.invalid/api/v1/version/installer/latest' -and !$Headers) { return $mock.setup }
        if ($Headers.Authorization -cne 'Bearer mock') { throw 'Unexpected request headers' }
        if ($Uri -ceq "$api/latest") { return $mock.latest }
        if ($Uri -ceq "$api/tags/v2.0.0.0") { return $mock.installer }
        throw 'Unexpected channel request'
    }
    if ($Uri -ceq 'https://origin.invalid/api/v1/version/latest' -and !$Headers -and $Method -eq 'Get') {
        return $mock.source
    }
    if ($Headers.Authorization -cne 'Bearer mock') { throw 'Unexpected GitHub credentials' }
    if ($Method -eq 'Get' -and $Uri -ceq "$api/latest") {
        Set-Variable -Name $StatusCodeVariable -Value $mock.status -Scope 1
        return $mock.latest
    }
    if ($Method -eq 'Get' -and $Uri -ceq "${api}?per_page=100&page=1") { return ,$mock.releases }
    $mock.writes++
    if ($Method -eq 'Post' -and $Uri -ceq $api) {
        $draft = $Body | ConvertFrom-Json
        if (!$draft.draft -or $draft.make_latest -or $null -eq $draft.prerelease) { throw 'Unexpected draft payload' }
        $draft | Add-Member -NotePropertyName id -NotePropertyValue (100 + $mock.writes)
        $mock.draft = $draft
        return $draft
    }
    $id = $mock.draft.id
    $asset = if ($mock.draft.prerelease) { 'SZ-Tools-Setup.exe' } else { 'SZ-Tools.exe' }
    if ($Method -eq 'Post' -and $Uri -ceq "https://uploads.github.com/repos/$repo/releases/$id/assets?name=$asset") {
        $hash = (Get-FileHash -LiteralPath $InFile).Hash.ToLowerInvariant()
        if ($mock.badUpload) { $hash = 'bad' }
        $mock.asset = [pscustomobject]@{name=$asset; size=(Get-Item -LiteralPath $InFile).Length; digest="sha256:$hash"; state='uploaded'}
        return $mock.asset
    }
    if ($Method -eq 'Patch' -and $Uri -ceq "$api/$id") {
        $patch = $Body | ConvertFrom-Json
        if ($patch.draft -ne $false -or $patch.prerelease -ne $mock.draft.prerelease -or
            ($patch.prerelease -and $patch.PSObject.Properties['make_latest']) -or
            (!$patch.prerelease -and $patch.make_latest -cne 'true')) { throw 'Unexpected patch payload' }
        $published = [pscustomobject]@{
            id=$id; tag_name=$mock.draft.tag_name; prerelease=$patch.prerelease; draft=$false
            assets=@($mock.asset); published_at='now'; html_url="https://github.com/$repo/releases/tag/$($mock.draft.tag_name)"
        }
        if (!$patch.prerelease) { $mock.latest = $published }
        $mock.releases += $published
        return $published
    }
    if ($Method -eq 'Delete' -and $Uri -ceq "$api/1") {
        $mock.deletes += $Uri
        $mock.releases = @($mock.releases | Where-Object { $_.id -ne 1 })
        return
    }
    throw "Unexpected request: $Method $Uri"
}

New-Item -ItemType Directory -Path $work | Out-Null
try {
    # Independent signing oracle. The private key never leaves this short-lived Node process.
    $fixtures = @'
const {generateKeyPairSync,createHash,sign} = require("node:crypto");
const {privateKey,publicKey} = generateKeyPairSync("ed25519");
const legacy = "MZ legacy", setup = "MZ setup";
function manifest(version, installer=false, github=false) {
    const data = installer ? setup : legacy;
    const sha256 = createHash("sha256").update(data).digest("hex");
    const release = {version,sha256,download_url:"https://origin.invalid/download/SZ-Tools-"+version+".exe"};
    let text = "SZ-Tools "+version+" "+sha256;
    if (installer) {
        release.size = data.length;
        release.package_type = "inno-setup";
        release.download_url = github ?
            "https://github.com/Nouzen244/Stalzone-Tools-Official/releases/download/v"+version+"/SZ-Tools-Setup.exe" :
            "https://stalzone-tools.online/download/SZ-Tools-Setup-"+version+".exe";
        text = "SZ-Tools inno-setup "+version+" "+sha256+" "+data.length+" "+release.download_url;
    }
    release.sig = sign(null,Buffer.from(text),privateKey).toString("hex");
    return release;
}
console.log(JSON.stringify({key:publicKey.export({type:"spki",format:"der"}).toString("hex"),legacy,setup,
    stable:manifest("1.4.8.1"),patch:manifest("1.4.9.0"),withdrawn:manifest("1.4.8.2"),wrongChannel:manifest("2.0.0.0"),
    site:manifest("2.0.0.0",true),github:manifest("2.0.0.0",true,true),next:manifest("2.0.0.1",true)}));
'@ | node - | ConvertFrom-Json
    if ($LASTEXITCODE -or !$fixtures.key) { throw 'Fixture generation failed.' }
    foreach ($script in 'sync-release.ps1','publish-release.ps1','publish-installer.ps1','release-common.ps1') {
        Copy-Item -LiteralPath (Join-Path $root $script) -Destination $work
    }
    # Only patch the PUBLIC key, only in an isolated copy. Production has no test switch.
    $common = Join-Path $work 'release-common.ps1'
    $source = Get-Content -LiteralPath $common -Raw -Encoding utf8
    $source -replace '302a300506032b6570032100[0-9a-f]{64}', $fixtures.key | Set-Content -LiteralPath $common -Encoding utf8
    $sync = Join-Path $work 'sync-release.ps1'
    $publish = Join-Path $work 'publish-installer.ps1'
    $legacy = Join-Path $work 'publish-release.ps1'
    $manifest = Join-Path $work 'manifest.json'
    $setup = Join-Path $work 'SZ-Tools-Setup.exe'
    [IO.File]::WriteAllText($setup, $fixtures.setup)
    function Write-Manifest($Data) { $Data | ConvertTo-Json | Set-Content -LiteralPath $manifest -Encoding utf8 }

    Write-Manifest $fixtures.site
    Assert-Fails { & "$root/publish-installer.ps1" -Setup $setup -Manifest $manifest } 'signature verification'
    $expected = $fixtures.github.download_url
    foreach ($case in $fixtures.site, $fixtures.github) {
        Write-Manifest $case
        $result = & $publish -Setup $setup -Manifest $manifest
        Assert-True ($result -ceq "Verified locally: $expected") "offline verification - $($case.download_url)"
    }
    foreach ($badVersion in '1.9.9.9','2.0.0','02.0.0.0','2.0.0.65536') {
        $bad = $fixtures.site.PSObject.Copy()
        $bad.version = $badVersion
        $bad.download_url = $bad.download_url.Replace('2.0.0.0',$badVersion)
        Write-Manifest $bad
        Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'Invalid Inno Setup'
    }
    $bad = $fixtures.site.PSObject.Copy()
    $bad.download_url = $expected
    Write-Manifest $bad
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'signature verification'
    $bad.download_url = $expected.Replace('download/v2.0.0.0','latest/download')
    Write-Manifest $bad
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'Invalid Inno Setup'
    Write-Manifest $fixtures.stable
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'Invalid Inno Setup'
    Assert-Fails { & $legacy -Exe $setup -Manifest $manifest -Changes 'test' } 'Expected a single-file'
    Write-Manifest $fixtures.site
    Assert-Fails { & $legacy -Exe $setup -Manifest $manifest -Changes 'test' } 'Only signed 1.x'
    [IO.File]::WriteAllText($setup, 'MZ')
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'filename or size'
    [IO.File]::WriteAllText($setup, 'XX setup')
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'Invalid installer EXE header'
    [IO.File]::WriteAllText($setup, 'MZ wrong')
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'EXE does not match'
    [IO.File]::WriteAllText($setup, $fixtures.setup)
    Assert-True ($mock.calls -eq 0) 'no GitHub or origin requests during validation'

    $mock.releases = @(foreach ($id in 1..3) {
        $tag = @('v1.4.6','v1.4.7','v1.4.8.1')[$id-1]
        [pscustomobject]@{id=$id; tag_name=$tag; draft=$false; prerelease=$false
            assets=@([pscustomobject]@{name='SZ-Tools.exe';digest="sha256:$($fixtures.stable.sha256)"})}
    })
    $mock.latest = $mock.releases[2]
    & $publish -Setup $setup -Manifest $manifest -Publish | Out-Null
    $setupRelease = $mock.releases[-1]
    Assert-True ($setupRelease.tag_name -ceq 'v2.0.0.0' -and $setupRelease.prerelease -and
        $setupRelease.assets[0].name -ceq 'SZ-Tools-Setup.exe' -and $mock.writes -eq 3 -and
        $mock.latest.tag_name -ceq 'v1.4.8.1') 'tagged setup prerelease keeps 1.4.8.1 Latest'
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'Only a newer version'
    $mock.source = [pscustomobject]@{ version='2.0.0.0'; min_supported_version='1.4.8';
        notes='Install from stalzone-tools.online'; download_url=''; size=0; sig=''; sha256='' }
    # Use public metadata only for the frozen 1.x asset. The test Setup is freshly signed.
    $oldLatest = $mock.latest
    $mock.latest = [pscustomobject]@{tag_name='v1.4.8.1'; draft=$false; prerelease=$false; assets=@(
        [pscustomobject]@{name='SZ-Tools.exe'; state='uploaded'; size=40058880
            digest='sha256:73f1f25887a4b431e02f0faeb0be5249432a6c8e23cd4dde3860a2b099d08fe2'
            browser_download_url="https://github.com/$repo/releases/download/v1.4.8.1/SZ-Tools.exe"}
    )}
    $mock.setup = $fixtures.github.PSObject.Copy()
    $mock.installer = [pscustomobject]@{tag_name='v2.0.0.0'; draft=$false; prerelease=$true; assets=@(
        [pscustomobject]@{name='SZ-Tools-Setup.exe'; state='uploaded'; size=$mock.setup.size
            digest="sha256:$($mock.setup.sha256)"; browser_download_url=$mock.setup.download_url}
    )}
    $mock.verify = $true
    $mock.outage = 1
    $mock.sleeps = 0
    function Start-Sleep($Seconds) { $mock.sleeps++ }
    $before = $mock.calls
    Assert-True ((& $sync) -match 'Manual installation notice verified' -and $mock.calls -eq ($before + 5) -and
        $mock.sleeps -eq 1) 'read-only workflow retries a temporary network failure'
    $mock.outage = 3
    Assert-Fails { & $sync } 'Cannot read 1.x manifest .*attempt 3'
    Assert-True ($mock.outage -eq 0 -and $mock.sleeps -eq 3) 'bounded retry count'
    $mock.source.download_url = $fixtures.github.download_url
    Assert-Fails { & $sync } 'Invalid production release manifest'
    $mock.source.download_url = ''
    $mock.source.min_supported_version = '2.0.0.0'
    Assert-Fails { & $sync } 'text-only'
    $mock.source.min_supported_version = '1.4.8'
    $mock.source.version = '2.0.0.1'
    Assert-Fails { & $sync } 'versions differ'
    $mock.source.version = '2.0.0.0'
    $mock.setup.sig = $fixtures.site.sig
    Assert-Fails { & $sync } 'signature verification'
    $mock.setup = $fixtures.github
    $mock.latest.prerelease = $true
    Assert-Fails { & $sync } 'metadata mismatch for v1'
    $mock.latest.prerelease = $false
    $mock.latest.assets += $mock.installer.assets[0]
    Assert-Fails { & $sync } 'metadata mismatch for v1'
    $mock.latest.assets = @($mock.latest.assets[0])
    $mock.installer.prerelease = $false
    Assert-Fails { & $sync } 'metadata mismatch for v2'
    $mock.installer.prerelease = $true
    foreach ($field in 'name','size','digest','state','browser_download_url') {
        $saved = $mock.installer.assets[0].$field
        $mock.installer.assets[0].$field = '0'
        Assert-Fails { & $sync } 'metadata mismatch for v2'
        $mock.installer.assets[0].$field = $saved
    }
    $calls = $mock.calls
    Assert-True ((& $sync) -match 'Manual installation notice verified' -and $mock.calls -eq ($calls + 4) -and
        $mock.writes -eq 3 -and $mock.downloads -eq 0) 'four metadata reads, no downloads or release changes'
    $mock.latest = $oldLatest
    $mock.verify = $false
    $mock.source.download_url = $fixtures.site.download_url
    Assert-Fails { & $sync } 'Invalid production release manifest'
    $mock.source = $fixtures.withdrawn
    Assert-Fails { & $sync } 'Withdrawn Windows release'
    $mock.source = $fixtures.stable
    Assert-True ((& $sync) -match 'already synchronized' -and $mock.downloads -eq 0) 'unchanged legacy sync'
    $mock.source = $fixtures.stable.PSObject.Copy()
    $mock.source.download_url = 'https://stalzone-tools.online/download/SZ-Tools-1.4.8.1.exe'
    Assert-True ((& $sync) -match 'already synchronized' -and $mock.downloads -eq 0 -and
        $mock.writes -eq 3) 'public website distinct from API, identical 1.x asset, no writes'
    $mock.status = 404
    Assert-Fails { & $sync } 'Unexpected production EXE URL for download'
    $mock.status = 403
    Assert-Fails { & $sync } 'HTTP 403'
    $mock.status = 200
    $mock.latest = $setupRelease
    Assert-Fails { & $sync } 'GitHub Latest must be'
    $mock.latest = $mock.releases[2].PSObject.Copy()
    $mock.latest.assets = @([pscustomobject]@{name='SZ-Tools.exe'; digest='sha256:wrong'})
    Assert-Fails { & $sync } 'Published file differs'
    $mock.latest = $mock.releases[2]
    $mock.source.download_url += '?redirect=1'
    Assert-Fails { & $sync } 'Unexpected production EXE URL'
    $mock.source = $fixtures.patch.PSObject.Copy()
    $mock.source.download_url = 'https://stalzone-tools.online/download/SZ-Tools-1.4.9.0.exe'
    Assert-Fails { & $sync } 'Unexpected production EXE URL for download'
    Assert-True ($mock.downloads -eq 0 -and $mock.writes -eq 3) 'site URL cannot select the download host'
    $mock.source = $fixtures.stable.PSObject.Copy()
    $mock.source.download_url = 'https://other.invalid/file.exe'
    Assert-Fails { & $sync } 'Unexpected production EXE URL'
    $mock.source = $fixtures.site
    Assert-Fails { & $sync } 'Only signed 1.x'
    $mock.source = $fixtures.wrongChannel
    Assert-Fails { & $sync } 'Only signed 1.x'
    $mock.source = $fixtures.patch.PSObject.Copy()
    $mock.source.sig = $fixtures.stable.sig
    Assert-Fails { & $sync } 'signature verification'
    $mock.source = $fixtures.patch
    $mock.payload = 'MZ wrong'
    Assert-Fails { & $sync } 'EXE does not match'
    Assert-True ($mock.writes -eq 3 -and $mock.downloads -eq 1) 'sync rejects tampered data before publication'
    $mock.payload = $fixtures.legacy
    & $sync | Out-Null
    Assert-True ($mock.latest.tag_name -ceq 'v1.4.9.0' -and !$mock.latest.prerelease -and
        $mock.latest.assets[0].name -ceq 'SZ-Tools.exe' -and $mock.deletes.Count -eq 1 -and
        $mock.releases -contains $setupRelease) 'signed 1.x patch becomes Latest, pruning only old 1.x'
    $mock.source = $fixtures.stable
    Assert-True ((& $sync) -match 'Ignoring older') 'sync skips downgrade'
    Write-Manifest $fixtures.next
    $mock.badUpload = $true
    Assert-Fails { & $publish -Setup $setup -Manifest $manifest -Publish } 'release remains a draft'
    Assert-True ($mock.latest.tag_name -ceq 'v1.4.9.0' -and $mock.releases.Count -eq 4) 'bad upload leaves both channels unchanged'
} finally {
    # Only remove our own files, never recursively delete an arbitrary path.
    foreach ($name in 'sync-release.ps1','publish-release.ps1','publish-installer.ps1','release-common.ps1','manifest.json','SZ-Tools-Setup.exe') {
        [IO.File]::Delete((Join-Path $work $name))
    }
    [IO.Directory]::Delete($work)
}
