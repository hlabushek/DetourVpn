[CmdletBinding()]
param(
    [ValidateSet('android/arm64', 'android/arm64,android/amd64')]
    [string]$AndroidPlatforms = 'android/arm64,android/amd64',
    [string]$GoRoot = (Join-Path $PSScriptRoot '..\.cache\toolchains\go1.26.10\go'),
    [string]$GoPath = (Join-Path $PSScriptRoot '..\.cache\toolchains\go1.26.10\gopath'),
    [string]$JdkHome = (Join-Path $PSScriptRoot '..\.cache\toolchains\temurin17.0.21\extract\jdk-17.0.21+9'),
    [string]$AndroidSdk = (Join-Path $env:LOCALAPPDATA 'Android\Sdk'),
    [string]$AndroidNdk = (Join-Path $env:LOCALAPPDATA 'Android\Sdk\ndk\28.2.13676358'),
    # Set to 'off' to refuse any module download (offline reproduction check).
    [string]$GoProxy = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
# Build tags come from the source lock (ADR-114: `with_utls` added for VLESS + Reality).
$lock = Get-Content -LiteralPath (Join-Path $repoRoot 'third_party\amnezia-box\source-lock.json') -Raw | ConvertFrom-Json
$tags = ($lock.android_tags -join ',')
if ($tags -notmatch '^with_[a-z0-9_]+(,with_[a-z0-9_]+)*$') { throw 'Unexpected Android build tags in the source lock.' }
# A uTLS build gets its own file name so the earlier AWG-only AARs are never overwritten.
$tagSuffix = if ($lock.android_tags -contains 'with_utls') { '-utls' } else { '' }
$sourceArchive = Join-Path $repoRoot 'third_party\amnezia-box\amnezia-box-v1.260910.0-src.zip'
$patchFiles = @(
    (Join-Path $repoRoot 'third_party\amnezia-box\peer-stats.patch'),
    (Join-Path $repoRoot 'third_party\amnezia-box\i030-network-monitor-race.patch'),
    (Join-Path $repoRoot 'third_party\amnezia-box\android-bounded-close.patch'),
    (Join-Path $repoRoot 'third_party\amnezia-box\android-peer-clock.patch')
)
$expectedArchiveHash = '2c7563405aa61cd973a7bd43aef0e22e1ed3ee74e6724a18244a641b8bbfe152'
$sourceParent = Join-Path $repoRoot '.cache\upstream\amnezia-box-v1.260910.0-src'
$sourceRoot = Join-Path $sourceParent 'amnezia-box-1.260910.0'
$outputDirectory = Join-Path $repoRoot '.cache\amnezia-box-go126-build'
$aarName = if ($AndroidPlatforms -eq 'android/arm64') {
    "libbox-1.260910-arm64$tagSuffix.aar"
} else {
    "libbox-1.260910-arm64-x86_64$tagSuffix.aar"
}
$output = Join-Path $outputDirectory $aarName

$requiredPaths = @($sourceArchive) + $patchFiles + @(
    (Join-Path $GoRoot 'bin\go.exe'), (Join-Path $GoPath 'bin\gomobile.exe'),
    (Join-Path $GoPath 'bin\gobind.exe'), (Join-Path $JdkHome 'bin\java.exe'), $AndroidSdk, $AndroidNdk
)
foreach ($path in $requiredPaths) {
    if (-not (Test-Path -LiteralPath $path)) { throw "Required pinned build input is missing: $path" }
}
$actualArchiveHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $sourceArchive).Hash.ToLowerInvariant()
if ($actualArchiveHash -ne $expectedArchiveHash) { throw 'Pinned Amnezia Box source archive checksum mismatch.' }

if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot 'go.mod'))) {
    New-Item -ItemType Directory -Path $sourceParent -Force | Out-Null
    Expand-Archive -LiteralPath $sourceArchive -DestinationPath $sourceParent -Force
}
if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot 'cmd\internal\build_libbox\main.go'))) {
    throw 'Pinned Amnezia Box source tree is incomplete.'
}
Push-Location $sourceRoot
$previousGitCeiling = $env:GIT_CEILING_DIRECTORIES
try {
    # This unpacked source lives under the DetourVPN checkout. Without a
    # discovery ceiling, git apply sees the outer repo and silently skips every
    # patch path outside the current .cache subdirectory, even in --check mode.
    $env:GIT_CEILING_DIRECTORIES = (Resolve-Path -LiteralPath $sourceParent).Path
    & git rev-parse --is-inside-work-tree 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { throw 'Refusing to patch libbox through an enclosing Git worktree.' }
    # Restore the preceding peer-stats patch context before checking the
    # additive clock hunk on a previously prepared source tree.
    $clockPatch = $patchFiles[-1]
    & git apply --reverse --check $clockPatch 2>$null
    if ($LASTEXITCODE -eq 0) {
        & git apply --reverse $clockPatch
        if ($LASTEXITCODE -ne 0) { throw 'Could not refresh the peer-clock patch.' }
    }
    foreach ($patchFile in $patchFiles) {
        & git apply --reverse --check $patchFile 2>$null
        if ($LASTEXITCODE -eq 0) { continue }
        & git apply --check $patchFile
        if ($LASTEXITCODE -ne 0) { throw 'Pinned Amnezia Box patch does not apply cleanly.' }
        & git apply $patchFile
        if ($LASTEXITCODE -ne 0) { throw 'Pinned Amnezia Box patch failed to apply.' }
    }
    $serviceSource = Get-Content -LiteralPath 'experimental/libbox/service.go' -Raw
    $monitorSource = Get-Content -LiteralPath 'experimental/libbox/monitor.go' -Raw
    $hasPeerStats = $serviceSource.Contains('func (s *BoxService) PeerStats() (string, error)')
    $hasMonitorLock = $monitorSource.Contains('m.interfaceUpdateAccess.Lock()')
    if (!$hasPeerStats -or !$hasMonitorLock) {
        throw 'Required libbox peer statistics or interface synchronization patch is absent.'
    }
    if (-not (Select-String -Quiet -LiteralPath (Join-Path $sourceRoot 'experimental\libbox\service.go') -Pattern 's\.boundedClose\.wait')) {
        throw 'Bounded native close is missing after patch application.'
    }
} finally {
    $env:GIT_CEILING_DIRECTORIES = $previousGitCeiling
    Pop-Location
}
$goVersion = (& (Join-Path $GoRoot 'bin\go.exe') version | Out-String).Trim()
if ($goVersion -ne 'go version go1.26.10 windows/amd64') { throw "Unexpected Go toolchain: $goVersion" }
$cgoGenerator = Join-Path $GoRoot 'src\cmd\cgo\out.go'
if (-not (Select-String -Quiet -SimpleMatch -LiteralPath $cgoGenerator -Pattern '__attribute__((aligned(%d))) _cgo_argtype')) {
    throw 'The Android toolchain must align exported cgo argument frames (golang/go#46893).'
}
$javaVersionInfo = New-Object System.Diagnostics.ProcessStartInfo
$javaVersionInfo.FileName = Join-Path $JdkHome 'bin\java.exe'
$javaVersionInfo.Arguments = '-version'
$javaVersionInfo.UseShellExecute = $false
$javaVersionInfo.RedirectStandardError = $true
$javaVersionInfo.CreateNoWindow = $true
$javaVersionProcess = [System.Diagnostics.Process]::Start($javaVersionInfo)
try {
    $javaVersion = $javaVersionProcess.StandardError.ReadToEnd()
    $javaVersionProcess.WaitForExit()
    if ($javaVersionProcess.ExitCode -ne 0) { throw 'OpenJDK version probe failed.' }
} finally { $javaVersionProcess.Dispose() }
if ($javaVersion -notmatch 'version "17\.') { throw 'OpenJDK 17 is required for the Android binding build.' }

New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
$oldPath = $env:PATH
$oldJavaHome = $env:JAVA_HOME
$oldAndroidHome = $env:ANDROID_HOME
$oldNdkHome = $env:ANDROID_NDK_HOME
$oldGoPath = $env:GOPATH
$oldToolchain = $env:GOTOOLCHAIN
$oldGoWork = $env:GOWORK
$oldGoProxy = $env:GOPROXY
$oldGoFlags = $env:GOFLAGS
try {
    $env:GOFLAGS = '-mod=readonly'
    if ($GoProxy) { $env:GOPROXY = $GoProxy }
    $env:PATH = "$(Join-Path $GoRoot 'bin');$(Join-Path $GoPath 'bin');$(Join-Path $JdkHome 'bin');$oldPath"
    $env:JAVA_HOME = (Resolve-Path $JdkHome).Path
    $env:ANDROID_HOME = (Resolve-Path $AndroidSdk).Path
    $env:ANDROID_NDK_HOME = (Resolve-Path $AndroidNdk).Path
    $env:GOPATH = (Resolve-Path $GoPath).Path
    $env:GOTOOLCHAIN = 'local'
    $env:GOWORK = 'off'
    Push-Location $sourceRoot
    # Go prints build progress on stderr; Windows PowerShell 5.1 would turn that into a
    # terminating error under 'Stop'. The exit code is the result (same as the Windows script).
    $ErrorActionPreference = 'Continue'
    try {
        & (Join-Path $GoRoot 'bin\go.exe') run ./cmd/internal/build_libbox `
            -target android -version 1.260910.0 -tags $tags `
            -platform $AndroidPlatforms -output $output -copy=false
        $buildExit = $LASTEXITCODE
    } finally { Pop-Location; $ErrorActionPreference = 'Stop' }
    if ($buildExit -ne 0) { throw "Amnezia Box Android build failed with exit code $buildExit." }
} finally {
    $env:PATH = $oldPath
    $env:JAVA_HOME = $oldJavaHome
    $env:ANDROID_HOME = $oldAndroidHome
    $env:ANDROID_NDK_HOME = $oldNdkHome
    $env:GOPATH = $oldGoPath
    $env:GOTOOLCHAIN = $oldToolchain
    $env:GOWORK = $oldGoWork
    $env:GOPROXY = $oldGoProxy
    $env:GOFLAGS = $oldGoFlags
}
if (-not (Test-Path -LiteralPath $output)) { throw 'Amnezia Box build did not produce the expected AAR.' }
$outputHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $output).Hash.ToLowerInvariant()
$abisLabel = if ($AndroidPlatforms -eq 'android/arm64') { 'arm64-v8a' } else { 'arm64-v8a,x86_64' }
Write-Output "libbox_version=1.260910.0; tags=$tags; abis=$abisLabel; aar_bytes=$((Get-Item -LiteralPath $output).Length); sha256=$outputHash"
