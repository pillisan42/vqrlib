# build.ps1 - compiles the vqrlib Java binding + headless test + JavaFX demo.
# No Maven/Gradle: plain javac against the downloaded JavaFX 21 jars in lib/javafx
# and lib/atlantafx/atlantafx-base-2.0.1.jar (the AtlantaFX theme library).
# Usage:  powershell -ExecutionPolicy Bypass -File build.ps1

$ErrorActionPreference = 'Stop'
$root    = $PSScriptRoot
$out     = Join-Path $root 'out'
$jfxDir  = Join-Path $root 'lib/javafx'
$aafxJar = Join-Path $root 'lib/atlantafx/atlantafx-base-2.0.1.jar'

if (-not (Test-Path $aafxJar)) { throw "AtlantaFX jar not found: $aafxJar" }

# --- locate javac -----------------------------------------------------------
# Target runtime: JDK 17. atlantafx-base-2.0.1.jar is class-file major 61
# (Java 17) and JavaFX 21.0.4 is also major 61, so a JDK 17 toolchain builds
# and runs everything here. (AtlantaFX 2.1.0/3.0.0 are major 65/69 and would
# have forced JDK 21/25 -- that is why 2.0.1 is pinned.)
# Resolution order: $env:VQR_JDK (override), then the Zulu 17 install below
# (preferred), then JAVA_HOME, then generic fallbacks.
function Get-JavacMajor {
    param([string]$bin)
    # -version may write to stderr; don't let that trip ErrorActionPreference=Stop.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $txt = (& (Join-Path $bin 'javac.exe') -version 2>&1 | Out-String)
    $ErrorActionPreference = $prev
    if ($txt -match 'javac (1\.)?(\d+)') { return [int]$Matches[2] }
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
        if (Test-Path (Join-Path $bin 'javac.exe')) {
            $maj = Get-JavacMajor $bin
            if ($maj -ge 17) { return $bin }
            Write-Host "  (skipping $c : javac $maj, AtlantaFX 2.1.0 needs major >= 61 / Java 17)"
        }
    }
    throw "no JDK 17+ found. Set `$env:VQR_JDK (or JAVA_HOME) to a JDK 17+."
}
$jdkBin = Find-JdkBin
$javac  = Join-Path $jdkBin 'javac.exe'
Write-Host "javac: $javac (major $(Get-JavacMajor $jdkBin))"

# --- JavaFX module path (the -win jars contain both classes and native dlls) --
$modPath = @((Get-ChildItem $jfxDir -Filter 'javafx-*-21.0.4-win.jar').FullName) -join ';'
if (-not $modPath) { throw "No JavaFX jars in $jfxDir - run the download step (see README)." }

New-Item -ItemType Directory -Force "$out\vqrlib-java" | Out-Null
New-Item -ItemType Directory -Force "$out\test"       | Out-Null
New-Item -ItemType Directory -Force "$out\demo"       | Out-Null

# --- 1. binding library ------------------------------------------------------
# --release 17 keeps the binding + headless test at class-file major 61 so they
# still run on an older JRE (run-test.ps1 resolves its own java and must keep
# working unchanged); the JavaFX/AtlantaFX demo needs 17.
Write-Host "[1/4] compiling org.vqrlib ..."
& $javac --release 17 -d "$out\vqrlib-java" (Get-ChildItem "$root\vqrlib-java\src\main\java" -Recurse -Filter '*.java').FullName
if ($LASTEXITCODE) { throw "binding compile failed" }

# --- 2. headless round-trip test ---------------------------------------------
Write-Host "[2/4] compiling VqrRoundTripTest ..."
& $javac --release 17 -cp "$out\vqrlib-java" -d "$out\test" (Get-ChildItem "$root\vqrlib-java\src\test\java" -Recurse -Filter '*.java').FullName
if ($LASTEXITCODE) { throw "test compile failed" }

# --- 3. JavaFX demo -----------------------------------------------------------
# AtlantaFX is a plain/automatic-module jar: it goes on the CLASSPATH, not the
# module path, so no --add-modules entry is needed for it.
Write-Host "[3/4] compiling JavaFX demo (AtlantaFX) ..."
& $javac --module-path $modPath --add-modules javafx.controls,javafx.graphics,javafx.base `
    -cp "$out\vqrlib-java;$aafxJar" -d "$out\demo" (Get-ChildItem "$root\javafx-demo\src\main\java" -Recurse -Filter '*.java').FullName
if ($LASTEXITCODE) { throw "demo compile failed" }

# demo.css and any other classpath resources the demo loads at runtime.
Copy-Item -Recurse -Force (Join-Path $root 'javafx-demo\src\main\resources\*') "$out\demo\"
if (-not (Test-Path "$out\demo\demo\demo.css")) { throw "demo resources were not copied" }

# --- 4. jar the binding -------------------------------------------------------
Write-Host "[4/4] packaging vqrlib-java.jar ..."
& (Join-Path $jdkBin 'jar.exe') --create --file "$out\vqrlib-java.jar" -C "$out\vqrlib-java" .
if ($LASTEXITCODE) { throw "jar failed" }

Write-Host ""
Write-Host "Build OK."
Write-Host "  binding : $out\vqrlib-java.jar"
Write-Host "  test    : run with 'run-test.ps1' or see java\README.md"
Write-Host "  demo    : powershell -ExecutionPolicy Bypass -File run-demo.ps1"
