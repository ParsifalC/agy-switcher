param(
    [string]$SwiftRelease = "swift-6.2.3-RELEASE"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
Set-Location (Join-Path $PSScriptRoot "..")

swift build -c release --product agy-switcher
if ($LASTEXITCODE -ne 0) { throw "Swift release build failed." }
$binDirectory = (swift build -c release --show-bin-path).Trim()
if ($LASTEXITCODE -ne 0) { throw "Cannot locate the Swift release build." }

$package = "agy-switcher-windows-x86_64"
$stage = Join-Path ([IO.Path]::GetTempPath()) ("agy-package-" + [guid]::NewGuid())
$packageDirectory = Join-Path $stage $package
New-Item -ItemType Directory -Path $packageDirectory -Force | Out-Null
New-Item -ItemType Directory -Path "dist" -Force | Out-Null

try {
    $executable = Join-Path $packageDirectory "agy-switcher.exe"
    Copy-Item (Join-Path $binDirectory "agy-switcher.exe") $executable
    Copy-Item README.md, LICENSE, THIRD-PARTY-NOTICES $packageDirectory

    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio/Installer/vswhere.exe"
    $visualStudio = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($LASTEXITCODE -ne 0 -or !$visualStudio) { throw "Visual Studio C++ tools are required for packaging." }
    $compiler = Get-ChildItem (Join-Path $visualStudio "VC/Tools/MSVC") -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $dumpbin = Join-Path $compiler.FullName "bin/Hostx64/x64/dumpbin.exe"
    $runtimeDirectories = @(Get-ChildItem (Join-Path $visualStudio "VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT") -Directory |
        Sort-Object FullName -Descending | Select-Object -ExpandProperty FullName)
    if (!$runtimeDirectories) { throw "Cannot locate Visual C++ x64 redistributable libraries." }
    $searchDirectories = @($binDirectory) + $runtimeDirectories + @($env:Path -split ';')
    $searchDirectories = @($searchDirectories | Where-Object { $_ -and (Test-Path $_ -PathType Container) } | Select-Object -Unique)

    # Traverse PE imports so the archive runs without an installed Swift SDK.
    $queue = [Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($executable)
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    while ($queue.Count -gt 0) {
        $binary = $queue.Dequeue()
        $imports = & $dumpbin /nologo /dependents $binary
        if ($LASTEXITCODE -ne 0) { throw "Cannot inspect dependencies of $binary" }
        foreach ($line in $imports) {
            if ($line -notmatch '^\s+([\w.+-]+\.dll)\s*$') { continue }
            $name = $Matches[1]
            if (!$visited.Add($name) -or $name -match '^(api-ms-|ext-ms-)') { continue }
            $source = $null
            foreach ($directory in $searchDirectories) {
                $candidate = Join-Path $directory $name
                if (Test-Path $candidate -PathType Leaf) { $source = $candidate; break }
            }
            $systemDirectory = Join-Path $env:SystemRoot "System32"
            if ($source -and !$source.StartsWith($systemDirectory, [StringComparison]::OrdinalIgnoreCase)) {
                $destination = Join-Path $packageDirectory $name
                Copy-Item $source $destination
                $queue.Enqueue($destination)
                Write-Host "Bundled $name"
            } elseif (!(Test-Path (Join-Path $systemDirectory $name))) {
                throw "Missing runtime dependency $name"
            }
        }
    }

    $licenses = Join-Path $packageDirectory "licenses"
    New-Item -ItemType Directory -Path $licenses | Out-Null
    Invoke-WebRequest "https://raw.githubusercontent.com/swiftlang/swift/$SwiftRelease/LICENSE.txt" -OutFile (Join-Path $licenses "Swift.txt")
    Invoke-WebRequest "https://raw.githubusercontent.com/swiftlang/swift-foundation/$SwiftRelease/NOTICE.txt" -OutFile (Join-Path $licenses "Foundation-NOTICE.txt")
    $icuLibrary = Get-ChildItem $packageDirectory -Filter 'icuuc*.dll' | Select-Object -First 1
    if ($icuLibrary -and $icuLibrary.BaseName -match '^icuuc(\d+)$') {
        $icuRelease = "release-$($Matches[1])-1"
        Invoke-WebRequest "https://raw.githubusercontent.com/unicode-org/icu/$icuRelease/LICENSE" -OutFile (Join-Path $licenses "ICU.txt")
    }
    if (Test-Path (Join-Path $packageDirectory "_FoundationICU.dll")) {
        $foundationICU = "https://raw.githubusercontent.com/swiftlang/swift-foundation-icu/$SwiftRelease"
        Invoke-WebRequest "$foundationICU/LICENSE.md" -OutFile (Join-Path $licenses "FoundationICU.txt")
        $header = (Invoke-WebRequest "$foundationICU/icuSources/include/_foundation_unicode/uvernum.h").Content
        $major = [regex]::Match($header, '#define U_ICU_VERSION_MAJOR_NUM\s+(\d+)').Groups[1].Value
        $minor = [regex]::Match($header, '#define U_ICU_VERSION_MINOR_NUM\s+(\d+)').Groups[1].Value
        if (!$major -or !$minor) { throw "Cannot identify the bundled Foundation ICU license version." }
        Invoke-WebRequest "https://raw.githubusercontent.com/unicode-org/icu/release-$major-$minor/LICENSE" -OutFile (Join-Path $licenses "ICU-Foundation.txt")
    }
    @'
The Swift runtime, Foundation and libdispatch are distributed under the Apache
License 2.0 with the Swift Runtime Library Exception. See licenses/Swift.txt.
Foundation includes the third-party notices in licenses/Foundation-NOTICE.txt.
The bundled ICU library licenses and notices are included in licenses/.
Microsoft Visual C++ runtime components are redistributable files supplied by
Visual Studio. Their redistribution terms are available at
https://visualstudio.microsoft.com/license-terms/
'@ | Set-Content (Join-Path $packageDirectory "THIRD-PARTY-NOTICES.txt")

    # Exercise the delivered executable with only Windows system directories on PATH.
    $originalPath = $env:Path
    try {
        $env:Path = "$env:SystemRoot/System32;$env:SystemRoot"
        Push-Location $packageDirectory
        try {
            & $executable --help
            if ($LASTEXITCODE -ne 0) { throw "Packaged executable cannot run without the Swift SDK." }
        } finally { Pop-Location }
    } finally { $env:Path = $originalPath }

    $archive = Join-Path (Resolve-Path "dist") "$package.zip"
    Compress-Archive -Path $packageDirectory -DestinationPath $archive -Force
    $hash = (Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $package.zip" | Set-Content "$archive.sha256" -Encoding ascii
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
