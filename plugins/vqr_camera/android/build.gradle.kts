// vqr_camera — Flutter plugin module.
//
// The Rust half (libvqrlib_camera.so) is built by scripts/build-rust.ps1 into
// core/target/<triple>/release/. The copy task below mirrors the pattern used
// by the host apps: fresh .so files are copied into src/main/jniLibs/<abi>/ on
// every preBuild so the APK always packages the current native library.
//
// rootProject is the host app's android project (Flutter includes plugin
// modules as subprojects), so the core/target path resolves the same way the
// app's own copy task resolves it.

group = "org.vqrlib.camera"
version = "1.0-SNAPSHOT"

buildscript {
    // Versions mirror camera_android_camerax 0.7.6+4 — the proven pattern for
    // plugin modules inside this host app's gradle setup.
    val kotlinVersion = "2.3.0"
    repositories {
        google()
        mavenCentral()
    }
    dependencies {
        classpath("com.android.tools.build:gradle:8.13.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

// ---------------------------------------------------------------------------
// Copy libvqrlib_camera.so for every Android ABI into jniLibs.
// ---------------------------------------------------------------------------
val vqrlibCoreTarget: java.nio.file.Path =
    rootProject.projectDir.parentFile.toPath()
    .resolve("..").resolve("..").resolve("core/target")

val abiDirs = mapOf(
    "aarch64-linux-android" to "arm64-v8a",
    "armv7-linux-androideabi" to "armeabi-v7a",
    "x86_64-linux-android" to "x86_64",
)

val copyVqrCameraJniLibs by tasks.registering(Copy::class) {
    for ((triple, abi) in abiDirs) {
        from(vqrlibCoreTarget.resolve("$triple/release")) {
            include("libvqrlib_camera.so")
            into(abi)
        }
    }
    into(layout.projectDirectory.dir("src/main/jniLibs"))
}

tasks.named("preBuild") { dependsOn(copyVqrCameraJniLibs) }

android {
    namespace = "org.vqrlib.camera"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        minSdk = 26
    }

    lint {
        // Static analysis happens with flutter analyze / dart analyze (see the
        // host app's build.gradle.kts for the same AGP/JDK quirk).
        checkReleaseBuilds = false
    }
}

dependencies {
    // CameraX core library using the camera2 implementation must use the same
    // version number. 1.6.2 matches camera_android_camerax 0.7.6+4.
    val cameraxVersion = "1.6.2"
    implementation("androidx.camera:camera-core:$cameraxVersion")
    implementation("androidx.camera:camera-camera2:$cameraxVersion")
    implementation("androidx.camera:camera-lifecycle:$cameraxVersion")
    implementation("androidx.camera:camera-view:$cameraxVersion")
}