# run-test.ps1 - runs the headless round-trip test (no display needed).

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$out  = Join-Path $root 'out'

if (-not (Test-Path "$out\test\VqrRoundTripTest.class")) {
    & (Join-Path $root 'build.ps1')
}

function Find-JdkBin {
    if ($env:JAVA_HOME -and (Test-Path "$env:JAVA_HOME\bin\java.exe")) { return "$env:JAVA_HOME\bin" }
    foreach ($c in @('C:\Program Files\Zulu\zulu-21', 'C:\Program Files\Java\jdk-21')) {
        if (Test-Path "$c\bin\java.exe") { return "$c\bin" }
    }
    throw "java not found. Set JAVA_HOME to a JDK 21."
}
$java = Join-Path (Find-JdkBin) 'java.exe'

$dll = if ($env:vqrlibDll) { $env:vqrlibDll } else { "C:\P\200.DEV\vqrlib\core\target\release\vqrlib_jni.dll" }

& $java "-Dvqrlib.library=$dll" -cp "$out\vqrlib-java;$out\test" VqrRoundTripTest
exit $LASTEXITCODE
