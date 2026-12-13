# run-test.ps1 - runs the headless round-trip test (no display needed).

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$out  = Join-Path $root 'out'

if (-not (Test-Path "$out\test\VqrRoundTripTest.class")) {
    & (Join-Path $root 'build.ps1')
}

function Find-JdkBin {
    if ($env:VQR_JDK -and (Test-Path "$env:VQR_JDK\bin\java.exe")) { return "$env:VQR_JDK\bin" }
    if ($env:JAVA_HOME -and (Test-Path "$env:JAVA_HOME\bin\java.exe")) { return "$env:JAVA_HOME\bin" }
    $pf = ${env:ProgramFiles}
    foreach ($dir in @('Zulu', 'Java', 'Eclipse Adoptium', 'Microsoft', 'Temurin')) {
        foreach ($c in @(Get-ChildItem -Path "$pf\$dir" -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })) {
            if (Test-Path "$c\bin\java.exe") { return "$c\bin" }
        }
    }
    throw "java not found. Set VQR_JDK or JAVA_HOME to a JDK 17+."
}
$java = Join-Path (Find-JdkBin) 'java.exe'

$dll = if ($env:vqrlibDll) { $env:vqrlibDll } else { (Resolve-Path (Join-Path $root '..\core\target\release\vqrlib_jni.dll')).Path }

& $java "-Dvqrlib.library=$dll" -cp "$out\vqrlib-java;$out\test" VqrRoundTripTest
exit $LASTEXITCODE
