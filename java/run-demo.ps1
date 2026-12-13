# run-demo.ps1 - launches the JavaFX Send/Receive demo.
# Usage:  powershell -ExecutionPolicy Bypass -File run-demo.ps1
# The native DLL is located via -Dvqrlib.library; override with $env:vqrlibDll if needed.

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$out  = Join-Path $root 'out'
$jfx  = Join-Path $root 'lib/javafx'
$aafxJar = Join-Path $root 'lib/atlantafx/atlantafx-base-2.0.1.jar'

if (-not (Test-Path $aafxJar)) { throw "AtlantaFX jar not found: $aafxJar" }

if (-not (Test-Path "$out\demo\demo\VqrDemoApp.class")) {
    Write-Host "Not built yet - running build.ps1 first ..."
    & (Join-Path $root 'build.ps1')
}

# The demo links against AtlantaFX 2.1.0 (class-file major 65 = Java 21), so a
# JDK 17+ runtime is required; JAVA_HOME is only honoured when it is 17+.
function Get-JavaMajor {
    param([string]$bin)
    # java -version writes to stderr; don't let that trip ErrorActionPreference=Stop.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $txt = (& (Join-Path $bin 'java.exe') -version 2>&1 | Out-String)
    $ErrorActionPreference = $prev
    if ($txt -match '"(1\.)?(\d+)') { return [int]$Matches[2] }
    return 0
}
function Find-JdkBin {
    $cands = @()
    if ($env:VQR_JDK)   { $cands += $env:VQR_JDK }
    # Common install locations (Zulu first), discovered dynamically so the
    # script works on any machine.
    $pf = ${env:ProgramFiles}
    $cands += @(Get-ChildItem -Path "$pf\Zulu", "$pf\Java", "$pf\Eclipse Adoptium", "$pf\Microsoft", "$pf\Temurin" -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    if ($env:JAVA_HOME) { $cands += $env:JAVA_HOME }
    foreach ($c in $cands) {
        if (-not $c) { continue }
        $bin = Join-Path $c 'bin'
        if (Test-Path (Join-Path $bin 'java.exe')) {
            $maj = Get-JavaMajor $bin
            if ($maj -ge 17) { return $bin }
            Write-Host "  (skipping $c : java $maj, AtlantaFX 2.1.0 needs major >= 61 / Java 17)"
        }
    }
    throw "no JRE/JDK 17+ found. Set `$env:VQR_JDK (or JAVA_HOME) to a JDK 17+."
}
$jdkBin = Find-JdkBin
$java   = Join-Path $jdkBin 'java.exe'

$dll = if ($env:vqrlibDll) { $env:vqrlibDll } else { (Resolve-Path (Join-Path $root '..\core\target\release\vqrlib_jni.dll')).Path }
if (-not (Test-Path $dll)) { throw "native library not found: $dll (set \$env:vqrlibDll)" }

$modPath = @((Get-ChildItem $jfx -Filter 'javafx-*-21.0.4-win.jar').FullName) -join ';'

& $java `
    "-Dvqrlib.library=$dll" `
    --module-path $modPath `
    --add-modules javafx.controls,javafx.graphics,javafx.base `
    -cp "$out\vqrlib-java;$out\demo;$aafxJar" `
    demo.VqrDemoApp
