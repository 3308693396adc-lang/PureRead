param(
    [string]$Version = '1.0.0',
    [int]$BuildNumber = 0,
    [string]$Flutter = 'F:\dev\flutter\bin\flutter.bat',
    [string]$AndroidSdk = 'F:\dev\android-sdk',
    [string]$Java = 'F:\dev\jdk17',
    [string]$Inno = 'F:\dev\inno\app\ISCC.exe',
    [string]$SharedReleaseDir = ''
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

# Auto-derive a monotonically increasing safe internal build number (minutes since 2026-01-01 UTC)
# so Android / Windows installers always upgrade smoothly in place without manual version bumping.
if ($BuildNumber -le 0) {
    $epoch = [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $elapsedMinutes = [int][Math]::Floor(([datetime]::UtcNow - $epoch).TotalMinutes)
    $BuildNumber = [Math]::Max(100, $elapsedMinutes)
}

function Invoke-Native([scriptblock]$Command) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Command } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "Native command failed with exit code $LASTEXITCODE" }
}

$rawProjectRoot = Split-Path -Parent $PSScriptRoot
$substDrive = $null
$projectRoot = $rawProjectRoot
if ($rawProjectRoot -match '\s') {
    foreach ($code in 90..72) {
        $candidate = "$([char]$code):"
        if (-not (Test-Path -LiteralPath "$candidate\")) {
            & subst $candidate $rawProjectRoot | Out-Null
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath "$candidate\app" -PathType Container)) {
                $substDrive = $candidate
                $projectRoot = "$candidate\"
                break
            }
        }
    }
    if (-not $substDrive) {
        try {
            $fso = New-Object -ComObject Scripting.FileSystemObject
            $shortRoot = $fso.GetFolder($rawProjectRoot).ShortPath
            if ($shortRoot -and (Test-Path -LiteralPath $shortRoot -PathType Container)) {
                $projectRoot = $shortRoot
            }
        } catch {}
    }
}
$env:JAVA_HOME = $Java
$env:ANDROID_HOME = $AndroidSdk
$env:ANDROID_SDK_ROOT = $AndroidSdk
$env:PATH = "$Java\bin;" + $env:PATH

# Clean stale Windows CMake cache when repository path moved or drive mapping changed.
$cmakeCache = Join-Path $projectRoot 'app\build\windows\x64\CMakeCache.txt'
if (Test-Path -LiteralPath $cmakeCache) {
    $cacheHomeLine = Select-String -LiteralPath $cmakeCache -Pattern '^CMAKE_HOME_DIRECTORY:INTERNAL=(.+)$' | Select-Object -First 1
    $expectedWindowsDir = (Join-Path $projectRoot 'app\windows') -replace '\\', '/'
    if ($cacheHomeLine) {
        $cachedDir = ($cacheHomeLine.Matches[0].Groups[1].Value.Trim()) -replace '\\', '/'
        if ($cachedDir.ToLowerInvariant() -ne $expectedWindowsDir.ToLowerInvariant()) {
            Remove-Item -LiteralPath (Join-Path $projectRoot 'app\build\windows') -Recurse -Force
            $genCfg = Join-Path $projectRoot 'app\windows\flutter\ephemeral\generated_config.cmake'
            if (Test-Path -LiteralPath $genCfg) { Remove-Item -LiteralPath $genCfg -Force }
        }
    }
}

# Clean stale Android Flutter depfile if it references a different drive letter (e.g. from an earlier subst drive),
# which otherwise triggers Gradle PreCreateOutputParentsStep NPE when the previous drive no longer exists.
$androidFlutterDepfile = Join-Path $projectRoot 'app\build\app\intermediates\flutter\release\flutter_build.d'
if (Test-Path -LiteralPath $androidFlutterDepfile) {
    $depHeader = Get-Content -LiteralPath $androidFlutterDepfile -TotalCount 1 -ErrorAction SilentlyContinue
    if ($depHeader) {
        $escapedRoot = ($projectRoot.TrimEnd('\')) -replace '\\', '\\\\'
        if ($depHeader -notmatch [regex]::Escape($escapedRoot) -and $depHeader -match '[A-Z]:\\\\app\\\\build') {
            Remove-Item -LiteralPath $androidFlutterDepfile -Force
        }
    }
}

# Remove non-shared Dart hooks_runner metadata (preserving downloaded binaries in hooks_runner/shared)
# so stale drive letters (e.g. from previous workspace path or temporary subst drive) never break builds.
function Clear-HooksRunnerMetadata([string]$RootPath) {
    $hooksRoot = Join-Path $RootPath 'app\.dart_tool\hooks_runner'
    if (Test-Path -LiteralPath $hooksRoot -PathType Container) {
        Get-ChildItem -LiteralPath $hooksRoot -Directory | Where-Object { $_.Name -ne 'shared' } | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force
        }
    }
}
if ($substDrive) {
    Clear-HooksRunnerMetadata $projectRoot
}

# Forward local HTTP/HTTPS proxy to Gradle JVM when present, bypassing proxy for Aliyun mirror (no '|' for cmd.exe).
$proxyUrl = if ($env:HTTPS_PROXY) { $env:HTTPS_PROXY } elseif ($env:HTTP_PROXY) { $env:HTTP_PROXY } else { $null }
if ($proxyUrl) {
    try {
        $uri = [System.Uri]$proxyUrl
        $proxyFlags = "-Dhttp.proxyHost=$($uri.Host) -Dhttp.proxyPort=$($uri.Port) -Dhttps.proxyHost=$($uri.Host) -Dhttps.proxyPort=$($uri.Port) -Dhttp.nonProxyHosts=maven.aliyun.com"
        if ($env:GRADLE_OPTS) {
            if ($env:GRADLE_OPTS -notmatch 'https\.proxyHost') { $env:GRADLE_OPTS = "$($env:GRADLE_OPTS) $proxyFlags" }
        } else {
            $env:GRADLE_OPTS = $proxyFlags
        }
    } catch {}
}

$scratch = Join-Path $projectRoot '.tmp'
if (-not (Test-Path -LiteralPath $scratch -PathType Container)) {
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null
}
$env:TEMP = $scratch
$env:TMP = $scratch

Push-Location $projectRoot
$previousAbi = $env:PUREREAD_ANDROID_ABI
try {
    $publish = Join-Path $projectRoot 'dist\latest'
    if (Test-Path -LiteralPath $publish) { Remove-Item -LiteralPath $publish -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $publish | Out-Null
    $logs = Join-Path $publish 'evidence'
    New-Item -ItemType Directory -Force -Path $logs | Out-Null

    # Windows PE / Inno Setup version segments are 16-bit unsigned integers (<= 65535).
    $winBuildNumber = [Math]::Max(1, $BuildNumber % 65000)

    $debugSymbolsWin = Join-Path $publish 'debug-symbols\windows'
    $debugSymbolsAndroid = Join-Path $publish 'debug-symbols\android'
    New-Item -ItemType Directory -Force -Path $debugSymbolsWin, $debugSymbolsAndroid | Out-Null

    Push-Location app
    try {
        Invoke-Native { & $Flutter analyze --no-pub *> (Join-Path $logs 'flutter-analyze.log') }
        Invoke-Native { & $Flutter test --no-pub --concurrency=1 --reporter expanded *> (Join-Path $logs 'flutter-test.log') }

        Invoke-Native { & $Flutter build windows --release --no-pub --split-debug-info=$debugSymbolsWin --build-name=$Version --build-number=$winBuildNumber *> (Join-Path $logs 'build-windows.log') }

        $env:PUREREAD_ANDROID_ABI = 'arm64-v8a'
        Invoke-Native { & $Flutter build apk --release --no-pub --target-platform android-arm64 --split-debug-info=$debugSymbolsAndroid --build-name=$Version --build-number=$BuildNumber *> (Join-Path $logs 'build-android-arm64.log') }
        Copy-Item -LiteralPath 'build\app\outputs\flutter-apk\app-release.apk' -Destination (Join-Path $publish 'PureRead-android.apk') -Force
    } finally { Pop-Location }

    $binary = Join-Path $projectRoot 'app\build\windows\x64\runner\Release'
    if (-not (Test-Path -LiteralPath (Join-Path $binary 'tsnet_bridge.dll'))) {
        throw 'Missing tsnet_bridge.dll in Windows Release output!'
    }

    $portableStage = Join-Path $publish 'portable-stage'
    if (Test-Path -LiteralPath $portableStage) { Remove-Item -Recurse -Force $portableStage }
    $portableWin = Join-Path $portableStage 'windows'
    New-Item -ItemType Directory -Force -Path $portableWin | Out-Null
    Copy-Item -Path (Join-Path $binary '*') -Destination $portableWin -Recurse
    $portableZip = Join-Path $publish 'PureRead-windows-portable.zip'
    if (Test-Path -LiteralPath $portableZip) { Remove-Item -Force $portableZip }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipLevel = [System.IO.Compression.CompressionLevel]::Optimal
    if ([Enum]::GetNames([System.IO.Compression.CompressionLevel]) -contains 'SmallestSize') {
        $zipLevel = [System.IO.Compression.CompressionLevel]::SmallestSize
    }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($portableStage, $portableZip, $zipLevel, $false)

    Invoke-Native { & $Inno "/DAppVersion=$Version" "/DAppBuild=$winBuildNumber" "/DBuildDir=$binary" "/DPublishDir=$publish" 'installer\PureRead.iss' *> (Join-Path $logs 'build-installer.log') }

    $sums = @('PureRead-windows-setup.exe', 'PureRead-windows-portable.zip', 'PureRead-android.apk') | ForEach-Object {
        $hash = Get-FileHash -LiteralPath (Join-Path $publish $_) -Algorithm SHA256
        "$($hash.Hash)  $_"
    }
    $sums | Set-Content -LiteralPath (Join-Path $publish 'SHA256SUMS.txt') -Encoding ascii

    # Sync latest artifacts to dist/ root for direct installation
    foreach ($artifact in @('PureRead-windows-setup.exe', 'PureRead-windows-portable.zip', 'PureRead-android.apk', 'SHA256SUMS.txt')) {
        Copy-Item -LiteralPath (Join-Path $publish $artifact) -Destination (Join-Path $projectRoot "dist\$artifact") -Force
    }

    # Sync latest unversioned artifacts to shared Pure series Release\read directory,
    # automatically archiving previous installers into the same path's "旧版" folder.
    $resolvedSharedRelease = if ($SharedReleaseDir) {
        $SharedReleaseDir
    } else {
        Join-Path (Split-Path -Parent $rawProjectRoot) 'Release\read'
    }
    if ($resolvedSharedRelease) {
        New-Item -ItemType Directory -Force -Path $resolvedSharedRelease | Out-Null

        # Pure ASCII Unicode construction for Chinese folder name "旧版" (safe on PowerShell 5.1 & 7+)
        $archiveRootName = "$([char]0x65E7)$([char]0x7248)"
        $archiveRoot = Join-Path $resolvedSharedRelease $archiveRootName

        $existingReleaseFiles = @(Get-ChildItem -LiteralPath $resolvedSharedRelease -File -Filter 'PureRead-*' -ErrorAction SilentlyContinue)
        if ($existingReleaseFiles.Count -gt 0) {
            New-Item -ItemType Directory -Force -Path $archiveRoot | Out-Null
            $latestWriteTime = ($existingReleaseFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
            $stamp = $latestWriteTime.ToString('yyyyMMdd-HHmmss')
            $archiveSubDir = Join-Path $archiveRoot $stamp
            if (Test-Path -LiteralPath $archiveSubDir) {
                $archiveSubDir = Join-Path $archiveRoot (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
            }
            New-Item -ItemType Directory -Force -Path $archiveSubDir | Out-Null
            foreach ($oldFile in $existingReleaseFiles) {
                Move-Item -LiteralPath $oldFile.FullName -Destination (Join-Path $archiveSubDir $oldFile.Name) -Force
            }
            Write-Output "Archived $($existingReleaseFiles.Count) previous release file(s) to: $archiveSubDir"
        }

        $releaseMap = @{
            'PureRead-android.apk'          = 'PureRead-android-arm64.apk'
            'PureRead-windows-setup.exe'    = 'PureRead-windows-x64-setup.exe'
            'PureRead-windows-portable.zip' = 'PureRead-windows-x64-portable.zip'
        }
        $sharedSums = foreach ($kv in $releaseMap.GetEnumerator() | Sort-Object Name) {
            $destPath = Join-Path $resolvedSharedRelease $kv.Value
            Copy-Item -LiteralPath (Join-Path $publish $kv.Key) -Destination $destPath -Force
            $h = Get-FileHash -LiteralPath $destPath -Algorithm SHA256
            "$($h.Hash)  $($kv.Value)"
        }
        $sharedSums | Set-Content -LiteralPath (Join-Path $resolvedSharedRelease 'PureRead-SHA256SUMS.txt') -Encoding ascii
        Write-Output "Synced latest release artifacts to: $resolvedSharedRelease"
    }

    $finalPublish = Join-Path $rawProjectRoot 'dist\latest'
    Write-Output "PureRead release built successfully (build $BuildNumber): $finalPublish"
} finally {
    $env:PUREREAD_ANDROID_ABI = $previousAbi
    Pop-Location
    if ($substDrive) {
        Clear-HooksRunnerMetadata $rawProjectRoot
        & subst $substDrive /D | Out-Null
    }
}
