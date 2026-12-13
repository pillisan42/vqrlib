# run-selftest.ps1 - drives demo.SelfTest against the built JavaFX demo.
#
#   powershell -ExecutionPolicy Bypass -File run-selftest.ps1 -mode all -iters 12
#
# modes: race | raceprobe | jank | gifjank | gifjankfx | all
# Exit code: 0 = all selected self-tests passed, 1 = a test failed, 2 = harness error.

param(
    [string] $mode    = "all",
    [int]    $iters   = 12,
    [int]    $hold    = 120,
    [int]    $kb      = 20,
    [double] $maxjank = 250
)

$ErrorActionPreference = 'Stop'
$demoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path   # java/javafx-demo
$javaRoot = Split-Path $demoRoot                                 # java
$out      = Join-Path $javaRoot 'out'
$jfx      = Join-Path $javaRoot 'lib/javafx'
$aafxJar  = Join-Path $javaRoot 'lib/atlantafx/atlantafx-base-2.0.1.jar'

if (-not (Test-Path $aafxJar)) { throw "AtlantaFX jar not found: $aafxJar" }

if (-not (Test-Path "$out\demo\demo\SelfTest.class")) {
    Write-Host "Not built yet - running build.ps1 first ..."
    & (Join-Path $javaRoot 'build.ps1')
}

# The demo (and therefore the self-test) links against AtlantaFX 2.1.0,
# which is class-file major 65 = Java 21, so a 21+ runtime is required.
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
            Write-Host "  (skipping $c : java $maj, needs >= 21)"
        }
    }
    throw "no JRE/JDK 17+ found. Set `$env:VQR_JDK (or JAVA_HOME) to a JDK 17+."
}
$java = Join-Path (Find-JdkBin) 'java.exe'
$dll  = if ($env:vqrlibDll) { $env:vqrlibDll } else { (Resolve-Path (Join-Path $javaRoot '..\core\target\release\vqrlib_jni.dll')).Path }
if (-not (Test-Path $dll)) { throw "native library not found: $dll (set `$env:vqrlibDll)" }

$modPath = @((Get-ChildItem $jfx -Filter 'javafx-*-21.0.4-win.jar').FullName) -join ';'

& $java `
    "-Dvqrlib.library=$dll" `
    "-Ddemo.selftest=$mode" `
    "-Ddemo.selftest.iters=$iters" `
    "-Ddemo.selftest.hold=$hold" `
    "-Ddemo.selftest.kb=$kb" `
    "-Ddemo.selftest.maxjank=$maxjank" `
    --module-path $modPath `
    --add-modules javafx.controls,javafx.graphics,javafx.base `
    -cp "$out\vqrlib-java;$out\demo;$aafxJar" `
    demo.VqrDemoApp

Write-Host ""
Write-Host "selftest exit code: $LASTEXITCODE"
exit $LASTEXITCODE
