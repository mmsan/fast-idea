#requires -Version 7.0
[CmdletBinding()]
param(
    [switch]$Plan,
    [switch]$PrepareOnly,
    [switch]$Resume,
    [switch]$VerifyMicrosoftTrust,
    [switch]$MicrosoftPat,
    [switch]$ConfigureCredentials,
    [switch]$JetBrainsOnly,
    [string]$IdeaPackage,
    [ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [ValidateSet('JetBrains', 'VisualStudio', 'VSCode')][string[]]$ConfirmSubmitted = @(),
    [string]$VisualStudioRoot = (Join-Path (Split-Path $PSScriptRoot) 'fast-visual-studio'),
    [string]$VSCodeRoot = (Join-Path (Split-Path $PSScriptRoot) 'fast-vscode')
)

$ErrorActionPreference = 'Stop'
$releaseRoot = Join-Path $PSScriptRoot '.marketplace-release'
$statePath = Join-Path $releaseRoot 'latest.json'
$ideaProperties = Join-Path $PSScriptRoot 'gradle.properties'
$vsManifest = Join-Path $VisualStudioRoot 'FastVisualStudioBridge/source.extension.vsixmanifest'
$vsAssembly = Join-Path $VisualStudioRoot 'FastVisualStudioBridge/AssemblyInfo.cs'
$codePackage = Join-Path $VSCodeRoot 'package.json'
$codeLock = Join-Path $VSCodeRoot 'package-lock.json'
$credentialPath = Join-Path $env:LOCALAPPDATA 'FastGoTo/marketplace-credentials.xml'
$marketplaceRepo = 'mmsan/fast-idea'
$marketplaceWorkflow = 'publish-microsoft-marketplace.yml'

if ($ConfigureCredentials) {
    if ($Plan -or $PrepareOnly -or $Resume -or $VerifyMicrosoftTrust -or $MicrosoftPat -or $Version -or $ConfirmSubmitted.Count -or $IdeaPackage) { throw 'Invalid options for -ConfigureCredentials.' }
    $credentials = if ($JetBrainsOnly -and (Test-Path -LiteralPath $credentialPath)) {
        Import-Clixml -LiteralPath $credentialPath
    } else { @{} }
    $credentials.JetBrains = Read-Host 'JetBrains Marketplace token' -AsSecureString
    if (!$credentials.JetBrains.Length) { throw 'JetBrains token is required; nothing was saved.' }
    if (!$JetBrainsOnly) {
        $credentials.Microsoft = Read-Host 'Microsoft Marketplace PAT (mmsan, Marketplace Manage)' -AsSecureString
        if (!$credentials.Microsoft.Length) { throw 'Microsoft token is required; nothing was saved.' }
    }
    New-Item -ItemType Directory -Path (Split-Path $credentialPath) -Force | Out-Null
    $credentials | Export-Clixml -LiteralPath $credentialPath
    Write-Host "Credentials encrypted for this Windows user: $credentialPath"
    exit 0
}

function Invoke-ReleaseCommand {
    <# Runs a native tool and preserves a nonzero exit as a release failure. #>
    param([string]$Command, [string[]]$Arguments)
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$([IO.Path]::GetFileName($Command)) failed (exit $LASTEXITCODE)." }
}

function Save-ReleaseState {
    <# Replaces the journal atomically without storing credentials. #>
    $temporaryState = "$statePath.tmp"
    [IO.File]::WriteAllText($temporaryState, ($script:release | ConvertTo-Json -Depth 8))
    [IO.File]::Move($temporaryState, $statePath, $true)
}

function Read-ZipText {
    <# Reads a required UTF-8 package entry without extracting files. #>
    param([string]$Path, [string]$Entry)
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $item = $archive.GetEntry($Entry)
        if (!$item) { throw "Missing $Entry in $Path" }
        $reader = [IO.StreamReader]::new($item.Open())
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $archive.Dispose() }
}

function Get-IdeaPackageVersion {
    <# Reads the version of the expected plugin from its actual installable ZIP. #>
    param([string]$IdeaZip)
    $outer = [IO.Compression.ZipFile]::OpenRead($IdeaZip)
    try {
        foreach ($entry in $outer.Entries | Where-Object FullName -Like '*.jar') {
            $memory = [IO.MemoryStream]::new()
            try {
                $stream = $entry.Open()
                try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
                $memory.Position = 0
                $jar = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Read, $true)
                try {
                    $descriptor = $jar.GetEntry('META-INF/plugin.xml')
                    if (!$descriptor) { continue }
                    $reader = [IO.StreamReader]::new($descriptor.Open())
                    try { [xml]$idea = $reader.ReadToEnd() } finally { $reader.Dispose() }
                    if ($idea.'idea-plugin'.id -eq 'com.mirror.ideafocusbridge') { return [string]$idea.'idea-plugin'.version }
                } finally { $jar.Dispose() }
            } finally { $memory.Dispose() }
        }
        throw 'IDEA package identity was not found.'
    } finally { $outer.Dispose() }
}

function Assert-Packages {
    <# Checks the actual installable package identities and synchronized versions. #>
    param([string]$IdeaZip, [string]$VsZip, [string]$CodeZip, [string]$ExpectedVersion)
    [xml]$vs = Read-ZipText $VsZip 'extension.vsixmanifest'
    if ($vs.PackageManifest.Metadata.Identity.Id -ne 'FastVisualStudioBridge.27861355-A640-4497-911A-EA99B558E93F' -or
        $vs.PackageManifest.Metadata.Identity.Publisher -ne 'mmsan' -or $vs.PackageManifest.Metadata.Identity.Version -ne $ExpectedVersion) {
        throw 'Visual Studio package identity/version mismatch.'
    }
    $code = (Read-ZipText $CodeZip 'extension/package.json') | ConvertFrom-Json
    if ($code.name -ne 'scs' -or $code.publisher -ne 'mmsan' -or $code.version -ne $ExpectedVersion) {
        throw 'VS Code package identity/version mismatch.'
    }
    if ((Get-IdeaPackageVersion $IdeaZip) -ne $ExpectedVersion) { throw 'IDEA package version mismatch.' }
}

function Submit-IdeaPackage {
    <# Uploads an installable ZIP to the existing JetBrains Marketplace entry. #>
    param([string]$IdeaZip, [string]$Token)
    $response = Invoke-RestMethod -Method Post -Uri 'https://plugins.jetbrains.com/api/updates/upload' -Headers @{ Authorization = "Bearer $Token" } -Form @{ pluginId = '35046'; file = Get-Item -LiteralPath $IdeaZip; channel = '' } -TimeoutSec 300
    if (!$response) { throw 'JetBrains returned an empty response. Check the marketplace before resuming.' }
    return $response
}

function Get-MicrosoftStagingDraft {
    <# Stages only the verified Microsoft package files in a nonpublic GitHub release draft. #>
    param([string]$Gh, $Release)
    $tag = "marketplace-staging-$($Release.version)"
    $names = @('FastVisualStudioBridge.vsix', "scs-$($Release.version).vsix", 'overview.md', 'vs-publish.json')
    $hashes = [ordered]@{}
    foreach ($name in $names) {
        $releaseFiles = @($Release.files | Where-Object name -CEQ $name)
        if ($releaseFiles.Count -ne 1) { throw "Expected one verified release file named $name." }
        $hashes[$name] = $releaseFiles[0].sha256
    }

    $view = @('release', 'view', $tag, '--repo', $marketplaceRepo, '--json', 'isDraft,databaseId,assets')
    $draftJson = & $Gh @view 2>$null
    if ($LASTEXITCODE) {
        $files = @($names | ForEach-Object { Join-Path $Release.directory $_ })
        Invoke-ReleaseCommand $Gh (@('release', 'create', $tag, '--repo', $marketplaceRepo, '--draft', '--target', 'master',
            '--title', "Marketplace package staging $($Release.version)", '--notes', 'Draft for transferring the verified Microsoft Marketplace installation packages to GitHub Actions.') + $files) | Out-Host
        $draftJson = & $Gh @view
        if ($LASTEXITCODE) { throw 'Could not read the Microsoft Marketplace staging draft.' }
    }
    $draft = $draftJson | ConvertFrom-Json
    if (!$draft.isDraft -or !$draft.databaseId) { throw "Expected a draft GitHub release at $tag." }
    foreach ($name in $names) {
        $asset = @($draft.assets | Where-Object name -CEQ $name)
        if (!$asset.Count) {
            Invoke-ReleaseCommand $Gh @('release', 'upload', $tag, (Join-Path $Release.directory $name), '--repo', $marketplaceRepo) | Out-Host
            continue
        }
        if ($asset.Count -ne 1 -or ($asset[0].digest -and $asset[0].digest -ine "sha256:$($hashes[$name])")) {
            throw "GitHub draft asset does not match the verified release: $name."
        }
    }
    return [pscustomobject]@{ id = $draft.databaseId; tag = $tag; hashes = $hashes }
}

function Invoke-MicrosoftTrustedPublishing {
    <# Dispatches exactly one Marketplace operation and waits for its GitHub Actions receipt. #>
    param([string]$Gh, [string]$Platform, $Release, $Draft, $Upload)
    $request = @{
        ref = 'master'
        return_run_details = $true
        inputs = @{
            platform = $Platform
            version = $Release.version
            'draft-id' = [string]$Draft.id
            hashes = ($Draft.hashes | ConvertTo-Json -Compress)
        }
    } | ConvertTo-Json -Depth 4 -Compress
    $responseJson = $request | & $Gh api --method POST "repos/$marketplaceRepo/actions/workflows/$marketplaceWorkflow/dispatches" --input -
    if ($LASTEXITCODE) { throw "GitHub could not dispatch $Platform. Check workflow runs before retrying." }
    $run = $responseJson | ConvertFrom-Json
    if (!$run.workflow_run_id) { throw "GitHub did not return a workflow run ID for $Platform. Check workflow runs before retrying." }
    if ($Upload) {
        $Upload | Add-Member -NotePropertyName workflowRunId -NotePropertyValue $run.workflow_run_id -Force
        Save-ReleaseState
    }
    Write-Host "GitHub Actions: https://github.com/$marketplaceRepo/actions/runs/$($run.workflow_run_id)"
    & $Gh run watch "$($run.workflow_run_id)" --repo $marketplaceRepo --interval 5 --exit-status
    if ($LASTEXITCODE) {
        & $Gh run view "$($run.workflow_run_id)" --repo $marketplaceRepo --log-failed
        throw "GitHub Actions did not confirm $Platform. Check the run and Marketplace before retrying."
    }
}

if ($JetBrainsOnly) {
    if (!$IdeaPackage -or $Version -or $PrepareOnly -or $Resume -or $VerifyMicrosoftTrust -or $MicrosoftPat -or $ConfirmSubmitted.Count) {
        throw '-JetBrainsOnly requires -IdeaPackage with a verified ZIP. Only -Plan is optional.'
    }
    $artifact = Get-Item -LiteralPath $IdeaPackage
    if ($artifact.PSIsContainer -or $artifact.Extension -ne '.zip') { throw 'Select the verified IDEA plugin ZIP.' }
    $ideaVersion = Get-IdeaPackageVersion $artifact.FullName
    if ($ideaVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid IDEA package version.' }
    $packageHash = (Get-FileHash -LiteralPath $artifact.FullName -Algorithm SHA256).Hash
    Write-Host "JetBrains Stable: $ideaVersion ($packageHash)"
    if ($Plan) { exit 0 }

    $jbToken = $env:JETBRAINS_MARKETPLACE_TOKEN
    if (!$jbToken -and (Test-Path -LiteralPath $credentialPath)) {
        $credentials = Import-Clixml -LiteralPath $credentialPath
        if ($credentials.JetBrains) { $jbToken = [Net.NetworkCredential]::new('', $credentials.JetBrains).Password }
    }
    if (!$jbToken) { throw 'Run publish-marketplace.cmd -ConfigureCredentials -JetBrainsOnly before publishing.' }

    New-Item -ItemType Directory -Path $releaseRoot -Force | Out-Null
    $lock = [IO.File]::Open((Join-Path $releaseRoot 'release.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $ideaState = Join-Path $releaseRoot "jetbrains-$ideaVersion.json"
        if (Test-Path -LiteralPath $ideaState) {
            $previous = Get-Content -LiteralPath $ideaState -Raw | ConvertFrom-Json
            if ($previous.status -eq 'Submitted') { Write-Host 'This version was already submitted.'; exit 0 }
            throw "Submission outcome is unknown. Check JetBrains Marketplace for $ideaVersion before retrying."
        }
        if ((Get-FileHash -LiteralPath $artifact.FullName -Algorithm SHA256).Hash -ne $packageHash) { throw 'IDEA package changed during preflight.' }
        $entry = @{ version = $ideaVersion; artifact = $artifact.Name; sha256 = $packageHash; status = 'Uploading' }
        $entry | ConvertTo-Json | Set-Content -LiteralPath $ideaState -Encoding utf8
        $response = Submit-IdeaPackage $artifact.FullName $jbToken
        $entry.status = 'Submitted'
        $entry.updateId = $response.id
        $entry | ConvertTo-Json | Set-Content -LiteralPath $ideaState -Encoding utf8
        Write-Host "JetBrains accepted $ideaVersion. Marketplace validation or moderation may still be pending."
        exit 0
    } finally { $lock.Dispose() }
}
if ($IdeaPackage) { throw '-IdeaPackage requires -JetBrainsOnly.' }

if ($Resume -and ($Version -or $PrepareOnly)) { throw '-Resume cannot be combined with -Version or -PrepareOnly.' }
if ($ConfirmSubmitted.Count -and !$Resume) { throw '-ConfirmSubmitted requires -Resume.' }
if ($VerifyMicrosoftTrust -and (!$Resume -or $ConfirmSubmitted.Count -or $MicrosoftPat)) {
    throw '-VerifyMicrosoftTrust requires -Resume and cannot be combined with confirmations or -MicrosoftPat.'
}

$originals = @{}
foreach ($file in @($ideaProperties, $vsManifest, $vsAssembly, $codePackage, $codeLock)) {
    $originals[$file] = [IO.File]::ReadAllBytes($file)
}
$ideaText = [IO.File]::ReadAllText($ideaProperties)
$match = [regex]::Match($ideaText, '(?m)^pluginVersion=(\d+\.\d+\.\d+)\r?$')
if (!$match.Success) { throw 'Invalid IDEA version.' }
[xml]$vsSource = [IO.File]::ReadAllText($vsManifest)
$package = [IO.File]::ReadAllText($codePackage) | ConvertFrom-Json
if ($vsSource.PackageManifest.Metadata.Identity.Id -ne 'FastVisualStudioBridge.27861355-A640-4497-911A-EA99B558E93F' -or
    $vsSource.PackageManifest.Metadata.Identity.Publisher -ne 'mmsan' -or $package.name -ne 'scs' -or $package.publisher -ne 'mmsan') {
    throw 'Unexpected source plugin identity/publisher. Refusing to modify or publish.'
}
$versions = @($match.Groups[1].Value, $vsSource.PackageManifest.Metadata.Identity.Version, $package.version)
$highest = $versions | ForEach-Object { [version]$_ } | Sort-Object -Descending | Select-Object -First 1
$nextVersion = if ($Version) { $Version } else { '{0}.{1}.{2}' -f $highest.Major, $highest.Minor, ($highest.Build + 1) }
if (!$Resume -and [version]$nextVersion -le $highest) { throw 'The release version must exceed every current plugin version. Use -Resume for an interrupted upload.' }
if ($Resume) {
    $script:release = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    $nextVersion = $release.version
}
Write-Host "Current: IDEA=$($versions[0]), Visual Studio=$($versions[1]), VS Code=$($versions[2])"
Write-Host "Release: $nextVersion; order: JetBrains -> Visual Studio -> VS Code"
Write-Host "Microsoft authentication: $(if ($MicrosoftPat) { 'PAT' } else { 'GitHub trusted publishing' })"
if ($Plan) {
    Write-Host 'Plan only: no versions changed, packages built, or uploads performed.'
    if ($Resume) { $release.uploads | Format-Table platform, status }
    exit 0
}

$npm = (Get-Command npm.cmd -ErrorAction Stop).Source
$vsixPublisher = $null
$gh = $null
if (!$PrepareOnly) {
    $needed = if ($VerifyMicrosoftTrust) { @() } elseif ($Resume) { @($release.uploads | Where-Object { $_.status -ne 'Submitted' -and $_.platform -notin $ConfirmSubmitted } | ForEach-Object platform) } else { @('JetBrains', 'VisualStudio', 'VSCode') }
    $needsMicrosoft = 'VisualStudio' -in $needed -or 'VSCode' -in $needed
    $jbToken = $env:JETBRAINS_MARKETPLACE_TOKEN
    $msToken = if ($env:VS_MARKETPLACE_TOKEN) { $env:VS_MARKETPLACE_TOKEN } else { $env:VSCE_PAT }
    if ((('JetBrains' -in $needed -and !$jbToken) -or ($MicrosoftPat -and $needsMicrosoft -and !$msToken)) -and (Test-Path $credentialPath)) {
        $credentials = Import-Clixml -LiteralPath $credentialPath
        if (!$jbToken -and $credentials.JetBrains) { $jbToken = [Net.NetworkCredential]::new('', $credentials.JetBrains).Password }
        if (!$msToken -and $credentials.Microsoft) { $msToken = [Net.NetworkCredential]::new('', $credentials.Microsoft).Password }
    }
    if ('JetBrains' -in $needed -and !$jbToken) { throw 'Run -ConfigureCredentials or set JETBRAINS_MARKETPLACE_TOKEN before publishing; -PrepareOnly builds without uploading.' }
    if ($MicrosoftPat -and $needsMicrosoft -and !$msToken) { throw 'Set VS_MARKETPLACE_TOKEN or VSCE_PAT, or run -ConfigureCredentials before using -MicrosoftPat.' }
    if (!$MicrosoftPat -and ($VerifyMicrosoftTrust -or $needsMicrosoft)) {
        $gh = (Get-Command gh.exe -ErrorAction Stop).Source
        $workflowState = & $gh api "repos/$marketplaceRepo/actions/workflows/$marketplaceWorkflow" --jq '.state'
        if ($LASTEXITCODE -or $workflowState -ne 'active') {
            throw 'Sign in with gh auth login and ensure the Microsoft trusted publishing workflow is active.'
        }
    }
    if ($MicrosoftPat -and 'VisualStudio' -in $needed) {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
        if (Test-Path $vswhere) { $vsixPublisher = & $vswhere -latest -products * -find 'VSSDK/VisualStudioIntegration/Tools/Bin/VsixPublisher.exe' | Select-Object -First 1 }
        if (!$vsixPublisher) {
            $vsixPublisher = Get-ChildItem "$env:USERPROFILE/.nuget/packages/microsoft.vssdk.buildtools/*/tools/vssdk/bin/VsixPublisher.exe" -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
        }
        if (!$vsixPublisher) { throw 'VsixPublisher.exe was not found. Install the Visual Studio extension development SDK.' }
    }
}

New-Item -ItemType Directory -Path $releaseRoot -Force | Out-Null
$lock = [IO.File]::Open((Join-Path $releaseRoot 'release.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    if ($Resume) {
        $script:release = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        if ($release.version -ne $nextVersion) { throw 'The release changed during preflight. Run -Resume again.' }
    }
    if (!$Resume) {
        foreach ($file in $originals.Keys) {
            if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) -ne [Convert]::ToBase64String($originals[$file])) {
                throw 'Source versions changed during preflight. Run the command again.'
            }
        }
        if (Test-Path $statePath) {
            $previous = Get-Content $statePath -Raw | ConvertFrom-Json
            if (@($previous.uploads | Where-Object status -NE 'Submitted').Count) { throw 'An unfinished release exists. Use -Resume before starting a new version.' }
        }
        $directory = Join-Path $releaseRoot $nextVersion
        if (Test-Path $directory) { throw "Release directory already exists: $directory" }
        $createdDirectory = $false
        try {
            [IO.File]::WriteAllText($ideaProperties, [regex]::Replace($ideaText, '(?m)^pluginVersion=[^\r\n]+', "pluginVersion=$nextVersion"))
            $text = [IO.File]::ReadAllText($vsManifest)
            [IO.File]::WriteAllText($vsManifest, [regex]::Replace($text, '(?<=<Identity Id="FastVisualStudioBridge\.27861355-A640-4497-911A-EA99B558E93F" Version=")[^"]+', $nextVersion))
            $text = [IO.File]::ReadAllText($vsAssembly)
            [IO.File]::WriteAllText($vsAssembly, [regex]::Replace($text, '(?<=Assembly(?:File)?Version\(")[^"]+', "$nextVersion.0"))
            foreach ($file in @($codePackage, $codeLock)) {
                $text = [IO.File]::ReadAllText($file)
                # Only the package and lockfile root versions occur before the first dependency entry.
                $limit = if ($file -eq $codeLock) { $text.IndexOf('"node_modules/') } else { $text.Length }
                if ($limit -lt 0) { $limit = $text.Length }
                $head = [regex]::Replace($text.Substring(0, $limit), '("version"\s*:\s*")[^"]+(")', "`${1}$nextVersion`${2}")
                [IO.File]::WriteAllText($file, $head + $text.Substring($limit))
            }
            Push-Location $PSScriptRoot
            try { & ./build-plugin.ps1 -VerifyCompatibility } finally { Pop-Location }
            Push-Location $VisualStudioRoot
            try { & ./build-plugin.ps1 -UpdateChannel Official } finally { Pop-Location }
            Push-Location $VSCodeRoot
            try {
                Invoke-ReleaseCommand (Get-Command node.exe).Source @('--check', 'extension.js')
                Invoke-ReleaseCommand (Get-Command node.exe).Source @('--check', 'fastBridge.js')
                & ./publish-local-plugin.ps1 -NoVersionBump -SkipInstall
                Invoke-ReleaseCommand $npm @('ls', '--omit=dev')
            } finally { Pop-Location }
            $ideaZip = Join-Path $PSScriptRoot "build/distributions/fast-idea-bridge-$nextVersion.zip"
            $vsZip = Join-Path $VisualStudioRoot 'dist/FastVisualStudioBridge.vsix'
            $codeZip = Join-Path $VSCodeRoot "scs-$nextVersion.vsix"
            Assert-Packages $ideaZip $vsZip $codeZip $nextVersion
            New-Item -ItemType Directory -Path $directory | Out-Null
            $createdDirectory = $true
            Copy-Item $ideaZip,$vsZip,$codeZip -Destination $directory
            Copy-Item (Join-Path $VisualStudioRoot 'README.md') (Join-Path $directory 'overview.md')
            $manifest = @{ categories = @('coding'); identity = @{ internalName = 'FastVisualStudioBridge' }; overview = 'overview.md'; priceCategory = 'free'; publisher = 'mmsan'; private = $false; qna = $true; repo = 'https://github.com/mmsan/fast-visual-studio' }
            $manifest | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $directory 'vs-publish.json') -Encoding utf8
            $script:release = [pscustomobject]@{ version = $nextVersion; directory = $directory; uploads = @(); files = @() }
            $artifacts = @($ideaZip, $vsZip, $codeZip)
            $platforms = @('JetBrains', 'VisualStudio', 'VSCode')
            for ($i = 0; $i -lt 3; $i++) {
                $release.uploads += [pscustomobject]@{ platform = $platforms[$i]; artifact = [IO.Path]::GetFileName($artifacts[$i]); status = 'Pending' }
            }
            foreach ($file in Get-ChildItem $directory -File) {
                $release.files += [pscustomobject]@{ name = $file.Name; sha256 = (Get-FileHash $file.FullName -Algorithm SHA256).Hash }
            }
            Save-ReleaseState
        } catch {
            foreach ($file in $originals.Keys) { [IO.File]::WriteAllBytes($file, $originals[$file]) }
            if ($createdDirectory) {
                $resolvedDirectory = [IO.Path]::GetFullPath($directory)
                $expectedParent = [IO.Path]::GetFullPath($releaseRoot)
                if ([IO.Path]::GetDirectoryName($resolvedDirectory) -eq $expectedParent) {
                    Remove-Item -LiteralPath $resolvedDirectory -Recurse -Force
                }
            }
            throw
        }
    }
    foreach ($file in $release.files) {
        if ((Get-FileHash (Join-Path $release.directory $file.name) -Algorithm SHA256).Hash -ne $file.sha256) { throw "Release file changed: $($file.name). Refusing to upload." }
    }
    if ($PrepareOnly) { Write-Host "Packages verified and saved. Publish with: .\publish-marketplace.cmd -Resume"; exit 0 }
    if ($VerifyMicrosoftTrust) {
        $draft = Get-MicrosoftStagingDraft $gh $release
        Invoke-MicrosoftTrustedPublishing $gh 'Verify' $release $draft $null
        exit 0
    }
    $draft = $null
    foreach ($upload in $release.uploads) {
        if ($upload.platform -in $ConfirmSubmitted) {
            if ($upload.status -ne 'Uploading') { throw '-ConfirmSubmitted is only valid for an interrupted upload with unknown outcome.' }
            $upload.status = 'Submitted'
            Save-ReleaseState
        }
        if ($upload.status -eq 'Submitted') { continue }
        if ($upload.status -eq 'Uploading') { throw "$($upload.platform) outcome is unknown. Check the marketplace first. If accepted, use -Resume -ConfirmSubmitted $($upload.platform); otherwise set its journal status to Pending and resume." }
        if ($gh -and $upload.platform -ne 'JetBrains' -and !$draft) { $draft = Get-MicrosoftStagingDraft $gh $release }
        $artifact = Join-Path $release.directory $upload.artifact
        $upload.status = 'Uploading'
        Save-ReleaseState
        Write-Host "Submitting $($upload.platform) $($release.version)..."
        switch ($upload.platform) {
            'JetBrains' {
                Submit-IdeaPackage $artifact $jbToken | Out-Null
            }
            'VisualStudio' {
                if ($gh) {
                    Invoke-MicrosoftTrustedPublishing $gh $upload.platform $release $draft $upload
                    break
                }
                # VsixPublisher only accepts PATs via its argument or its own saved login.
                $output = & $vsixPublisher publish -payload $artifact -publishManifest (Join-Path $release.directory 'vs-publish.json') -personalAccessToken $msToken 2>&1
                $publishExit = $LASTEXITCODE
                foreach ($line in $output) { Write-Host ("$line".Replace($msToken, '[REDACTED]')) }
                if ($publishExit -ne 0) { throw "VsixPublisher failed (exit $publishExit). Check the marketplace before resuming." }
            }
            'VSCode' {
                if ($gh) {
                    Invoke-MicrosoftTrustedPublishing $gh $upload.platform $release $draft $upload
                    break
                }
                $previousPat = $env:VSCE_PAT
                Push-Location $VSCodeRoot
                try {
                    $env:VSCE_PAT = $msToken
                    $npmCache = Join-Path ([IO.Path]::GetTempPath()) 'fast-vscode-npm-cache'
                    Invoke-ReleaseCommand $npm @('--cache', $npmCache, 'exec', '--yes', '--', '@vscode/vsce', 'publish', '--packagePath', $artifact)
                } finally {
                    $env:VSCE_PAT = $previousPat
                    Pop-Location
                }
            }
        }
        $upload.status = 'Submitted'
        Save-ReleaseState
    }
    Write-Host "All three $($release.version) uploads were accepted. Marketplace validation/moderation may still be pending."
    Write-Host 'Version changes remain in the source repositories; review and commit them normally.'
} finally { $lock.Dispose() }
