plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// ---------------------------------------------------------------------------
// vqrlib native library (prebuilt with cargo ndk, capture feature OFF).
// Copies libvqrlib_ffi.so from the Rust workspace into jniLibs/<abi>/ so the
// APK packages it and dart:ffi's DynamicLibrary.open('libvqrlib_ffi.so')
// resolves it at runtime. Without this the APK would package whatever stale
// copy happens to sit in jniLibs/ — e.g. missing newly added exports.
// ---------------------------------------------------------------------------
val vqrlibCoreTarget: java.nio.file.Path =
    rootProject.projectDir.parentFile.toPath()
    .resolve("..").resolve("..").resolve("core/target")

val copyVqrlibJniLibs by tasks.registering(Copy::class) {
    from(vqrlibCoreTarget.resolve("aarch64-linux-android/release")) {
        include("libvqrlib_ffi.so")
        into("arm64-v8a")
    }
    from(vqrlibCoreTarget.resolve("armv7-linux-androideabi/release")) {
        include("libvqrlib_ffi.so")
        into("armeabi-v7a")
    }
    from(vqrlibCoreTarget.resolve("x86_64-linux-android/release")) {
        include("libvqrlib_ffi.so")
        into("x86_64")
    }
    into(layout.projectDirectory.dir("src/main/jniLibs"))
}

tasks.named("preBuild") { dependsOn(copyVqrlibJniLibs) }

android {
    namespace = "com.vqrlib.flutter_android_simple"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    lint {
        // The AGP bundled with this Flutter crashes the lint task when Gradle
        // runs on JDK 17: its CommentDetector calls List.removeLast() — a JDK
        // 21 API — so `flutter build apk` (release) dies with
        // NoSuchMethodError before packaging anything. This app does its
        // static analysis with `flutter analyze` / `dart analyze`, so release
        // builds skip Android lint. To re-enable: run Gradle on JDK 21+
        // (e.g. PowerShell: $env:JAVA_HOME='C:\Program Files\Zulu\zulu-21')
        // and delete this block.
        checkReleaseBuilds = false
        abortOnError = false
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.vqrlib.flutter_android_simple"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // Android 10 (API 29) and up — SAF-based save dialogs need no storage
        // permission from here on.
        minSdk = maxOf(flutter.minSdkVersion, 29)
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
