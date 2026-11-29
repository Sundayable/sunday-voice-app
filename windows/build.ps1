param(
    [string] $Dotnet = 'dotnet',
    [string] $MakeNsis,
    [switch] $SkipInstaller
)
$ErrorActionPreference = 'Stop'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$root = $PSScriptRoot
[xml] $project = Get-Content (Join-Path $root 'App\SundayVoice.csproj')
$version = $project.Project.PropertyGroup.Version
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid package version' }

& $Dotnet test (Join-Path $root 'Tests\SundayVoice.Tests.csproj') -c Release --verbosity minimal
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$out = Join-Path $root 'out'
$publish = Join-Path $out 'publish'
if (Test-Path -LiteralPath $publish) { Remove-Item -LiteralPath $publish -Recurse -Force }
& $Dotnet publish (Join-Path $root 'App\SundayVoice.csproj') -c Release -r win-x64 --self-contained true -o $publish
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
# Whisper packages copy some runtimes for other platforms into the publish directory.
# Preserve only the Windows x64 native files targeted by this installer.
Get-ChildItem -LiteralPath (Join-Path $publish 'runtimes') -Recurse -Directory |
    Where-Object { $_.Name -match '^(linux-|macos-|win-(arm64|x86)$)' } |
    Remove-Item -Recurse -Force
Copy-Item (Join-Path $root 'licenses') -Destination $publish -Recurse
if ($SkipInstaller) { exit 0 }
if (!$MakeNsis) {
    $tools = Join-Path $out 'tools'
    $MakeNsis = Join-Path $tools 'nsis-3.11\makensis.exe'
    if (!(Test-Path -LiteralPath $MakeNsis)) {
        $ProgressPreference = 'SilentlyContinue'
        New-Item -ItemType Directory -Path $tools -Force | Out-Null
        $archive = Join-Path $tools 'nsis.zip'
        try {
            & curl.exe --fail --silent --show-error --location 'https://netactuate.dl.sourceforge.net/project/nsis/NSIS%203/3.11/nsis-3.11.zip' --output $archive
            if ($LASTEXITCODE -ne 0) { throw 'NSIS download failed' }
            if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne 'C7D27F780DDB6CFFB4730138CD1591E841F4B7EDB155856901CDF5F214394FA1') {
                throw 'NSIS archive checksum mismatch'
            }
            Expand-Archive -LiteralPath $archive -DestinationPath $tools -Force
        } finally { Remove-Item -LiteralPath $archive -ErrorAction SilentlyContinue }
    }
}
$removeFiles = Join-Path $out 'remove-files.nsh'
$removeCommands = @(
    Get-ChildItem -LiteralPath $publish -File -Recurse | ForEach-Object {
        'Delete "$INSTDIR\' + $_.FullName.Substring($publish.Length + 1) + '"'
    }
    Get-ChildItem -LiteralPath $publish -Directory -Recurse | Sort-Object { $_.FullName.Length } -Descending | ForEach-Object {
        'RMDir "$INSTDIR\' + $_.FullName.Substring($publish.Length + 1) + '"'
    }
)
[IO.File]::WriteAllLines($removeFiles, [string[]] $removeCommands)
$installer = Join-Path $out "SundayVoice-Windows-$version-x64-Setup.exe"
& $MakeNsis '/WX' '/INPUTCHARSET' 'UTF8' "/DVERSION=$version" "/DPUBLISH=$publish" "/DOUTPUT=$installer" "/DREMOVEFILES=$removeFiles" (Join-Path $root 'Installer\SundayVoice.nsi')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$sha = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
"$sha  $([IO.Path]::GetFileName($installer))" | Set-Content -LiteralPath ($installer + '.sha256') -Encoding ascii
