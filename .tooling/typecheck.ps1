# Offline type check for this project (real libraries, no hand-written stubs).
#
# Why this exists: this machine has no internet access, so `gradlew` cannot resolve
# dependencies from Maven. But Android Studio's sync populated the Gradle cache with the
# REAL Compose / androidx artifacts, so we can compile the app sources against those
# actual libraries - a much stronger check than API stubs.
#
# It compiles app/src/main/java against:
#   * the real androidx/Compose AARs (extracted by extract-aars.ps1)
#   * the real android.jar for the highest installed android-XX platform
#   * the real Compose compiler plugin (org.jetbrains.kotlin.plugin.compose equivalent)
#
# Keep this file ASCII-only: Windows PowerShell 5.1 reads .ps1 as ANSI unless a UTF-8 BOM
# is present, which corrupts non-ASCII characters.
#
# Usage:  powershell -File .tooling/typecheck.ps1
# Exit code 0 means the app sources fully compile (frontend + backend) against the real
# dependency set. It still does NOT prove the APK packages/installs/runs.

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$m = Join-Path $env:USERPROFILE '.gradle\caches\modules-2\files-2.1'

function Find-Jar([string]$group, [string]$artifact, [string]$version) {
    $dir = Join-Path (Join-Path $m $group) "$artifact\$version"
    if (-not (Test-Path $dir)) { return $null }
    # Skip -sources.jar / -javadoc.jar (no classes in them).
    $jar = Get-ChildItem $dir -Recurse -Filter '*.jar' |
        Where-Object { $_.Name -notmatch '-(sources|javadoc)\.jar$' } |
        Select-Object -First 1
    if ($null -eq $jar) { return $null }
    return $jar.FullName
}

# Pick a version "close to" the wanted one: exact if present, else the highest version that is
# NOT newer than the wanted one, else the newest available. Gradle's cache cleanup deletes
# versions the project no longer resolves; newer is not always safe (kotlin-reflect 2.4.0
# cannot be loaded by the 2.2.x compiler).
function Find-JarNear([string]$group, [string]$artifact, [string]$wanted) {
    $dir = Join-Path (Join-Path $m $group) $artifact
    if (-not (Test-Path $dir)) { return $null }
    $max = $null
    [void][version]::TryParse($wanted, [ref]$max)
    $candidates = @()
    foreach ($ver in Get-ChildItem $dir -Directory) {
        $v = $null
        if (-not [version]::TryParse($ver.Name, [ref]$v)) { continue }
        $jar = Get-ChildItem $ver.FullName -Recurse -Filter '*.jar' |
            Where-Object { $_.Name -notmatch '-(sources|javadoc)\.jar$' } |
            Select-Object -First 1
        if ($jar) { $candidates += [pscustomobject]@{ Version = $v; Path = $jar.FullName } }
    }
    if (-not $candidates) { return $null }
    if ($max) {
        $exact = $candidates | Where-Object { $_.Version -eq $max } | Select-Object -First 1
        if ($exact) { return $exact.Path }
        $below = $candidates | Where-Object { $_.Version -le $max } | Sort-Object Version -Descending | Select-Object -First 1
        if ($below) { return $below.Path }
    }
    return ($candidates | Sort-Object Version -Descending | Select-Object -First 1).Path
}

function Get-JarVersion([string]$path) {
    $m2 = [regex]::Match([System.IO.Path]::GetFileName($path), '-(\d+\.\d+(?:\.\d+)?[^/\\]*)\.jar$')
    if ($m2.Success) { return $m2.Groups[1].Value }
    return $null
}

# --- 1. Extract the real library jars from the Gradle cache -------------------
Write-Host '=== step 1: extract real androidx/Compose jars from cache ===' -ForegroundColor Cyan
& (Join-Path $PSScriptRoot 'extract-aars.ps1')
$realJars = Get-ChildItem (Join-Path $PSScriptRoot 'aarjava') -Recurse -Filter '*.jar' |
    Select-Object -ExpandProperty FullName
if ($realJars.Count -lt 30) {
    throw "only $($realJars.Count) library jars extracted - run a Gradle sync in Android Studio first"
}

# --- 2. Locate the Kotlin compiler + Compose compiler plugin ------------------
# Keep the compiler and the Compose plugin on the SAME version: the plugin must match the
# compiler that applies it.
$kotlinVersion = '2.2.21'
$compiler = Find-JarNear 'org.jetbrains.kotlin' 'kotlin-compiler-embeddable' $kotlinVersion
if (-not $compiler) { throw 'kotlin-compiler-embeddable not found in the Gradle cache' }
$resolvedKotlin = Get-JarVersion $compiler
if (-not $resolvedKotlin) { $resolvedKotlin = $kotlinVersion }

$composePlugin = Find-JarNear 'org.jetbrains.kotlin' 'kotlin-compose-compiler-plugin-embeddable' $resolvedKotlin
if (-not $composePlugin) {
    throw "Compose compiler plugin not found in cache; without it @Composable code cannot be code-generated"
}

$stdlib = Find-JarNear 'org.jetbrains.kotlin' 'kotlin-stdlib' $resolvedKotlin
$reflect = Find-JarNear 'org.jetbrains.kotlin' 'kotlin-reflect' $resolvedKotlin
$coroutines = Find-JarNear 'org.jetbrains.kotlinx' 'kotlinx-coroutines-core-jvm' '1.9.0'
$annotations = Find-JarNear 'org.jetbrains' 'annotations' '13.0'
$compilerJars = @(
    $compiler,
    $stdlib,
    $reflect,
    (Find-JarNear 'org.jetbrains.kotlin' 'kotlin-daemon-embeddable' $resolvedKotlin),
    (Find-JarNear 'org.jetbrains.intellij.deps' 'trove4j' '1.0.20200330'),
    $coroutines,
    $annotations
) | Where-Object { $_ }

# --- 3. Highest installed android-XX platform --------------------------------
$sdkPlatforms = 'Z:\AiPlayModel\AndroidStudioSDK\platforms'
$androidJar = Get-ChildItem $sdkPlatforms -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^android-(\d+)' } |
    Sort-Object { [int]([regex]::Match($_.Name, '^android-(\d+)').Groups[1].Value) } -Descending |
    ForEach-Object { Join-Path $_.FullName 'android.jar' } |
    Where-Object { Test-Path $_ } |
    Select-Object -First 1
if (-not $androidJar) { throw "no android.jar found under $sdkPlatforms" }
Write-Host "platform jar: $androidJar" -ForegroundColor DarkGray

$libs = @(
    $stdlib,
    $reflect,
    $coroutines,
    $androidJar
) | Where-Object { $_ }

# --- 4. Generate the BuildConfig stub -----------------------------------------
# BuildConfig is produced by AGP at build time, so it does not exist as a source file.
# The app reads BuildConfig.VERSION_NAME / VERSION_CODE, so a stub must be provided or
# those references fail to resolve here. Values are kept in sync with app/build.gradle.kts.
Write-Host '=== step 2: generate BuildConfig stub ===' -ForegroundColor Cyan
$stubDir = Join-Path $PSScriptRoot 'out-stub-src\com\mr5u\glovestatistics'
Remove-Item (Join-Path $PSScriptRoot 'out-stub-src') -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
$stubFile = Join-Path $stubDir 'BuildConfig.kt'
$stubSource = @'
package com.mr5u.glovestatistics

// Generated by .tooling/typecheck.ps1 only. The real BuildConfig comes from AGP.
object BuildConfig {
    const val APPLICATION_ID: String = "com.mr5u.glovestatistics"
    const val BUILD_TYPE: String = "release"
    const val VERSION_CODE: Int = 6
    const val VERSION_NAME: String = "0.5.1"
}
'@
Set-Content -LiteralPath $stubFile -Value $stubSource -Encoding UTF8

# --- 5. Compile the app sources ---------------------------------------------
Write-Host '=== step 3: compile app sources against real libraries ===' -ForegroundColor Cyan
$appOut = Join-Path $PSScriptRoot 'out-app'
Remove-Item $appOut -Recurse -Force -ErrorAction SilentlyContinue

$classpath = (($libs + $realJars) -join ';')
$appSrc = Join-Path $root 'app\src\main\java\com\mr5u\glovestatistics'
$pluginArg = '-Xplugin=' + $composePlugin

$output = & java '-Dfile.encoding=UTF-8' -cp ($compilerJars -join ';') org.jetbrains.kotlin.cli.jvm.K2JVMCompiler `
    -no-stdlib -nowarn -jvm-target 11 -classpath $classpath -d $appOut `
    $pluginArg $appSrc $stubFile 2>&1
$exit = $LASTEXITCODE

$problems = $output | Where-Object { $_ -match 'error:|exception:' }
if ($problems) { $problems | ForEach-Object { $_ } }

if ($exit -eq 0) {
    $classes = (Get-ChildItem $appOut -Recurse -Filter '*.class' -ErrorAction SilentlyContinue).Count
    Write-Host "OK: app sources compile cleanly against the real libraries ($classes classes)" -ForegroundColor Green
} else {
    Write-Host 'FAIL: compile errors (see above)' -ForegroundColor Red
}

Remove-Item $appOut -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $PSScriptRoot 'out-stub-src') -Recurse -Force -ErrorAction SilentlyContinue
exit $exit
