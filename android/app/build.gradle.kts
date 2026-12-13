plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// ---------------------------------------------------------------------------
// Native library packaging.
//
// The Rust workspace at <repo>/core builds the Android shared objects with
// cargo-ndk (or `cargo build --target ...`). We expect them at:
//
//   core/target/aarch64-linux-android/release/libvqrlib_jni.so  -> jniLibs/arm64-v8a/
//   core/target/armv7-linux-androideabi/release/libvqrlib_jni.so -> jniLibs/armeabi-v7a/
//
// `copyNativeLibs` runs before every build. If an artifact is missing it logs
// a warning and continues (so the app still compiles while the Rust build is
// pending) — but the APK will NOT contain the .so for that ABI and
// System.loadLibrary("vqrlib_jni") will fail at runtime on that device.
// ---------------------------------------------------------------------------

val coreTarget = rootProject.projectDir.parentFile.resolve("core").resolve("target")

data class AbiSpec(val targetDir: String, val abi: String)

val abiSpecs = listOf(
    AbiSpec("aarch64-linux-android", "arm64-v8a"),
    AbiSpec("armv7-linux-androideabi", "armeabi-v7a"),
)

tasks.register("copyNativeLibs") {
    group = "native"
    description = "Copies libvqrlib_jni.so from the Rust workspace into jniLibs/<abi>/"
    for (spec in abiSpecs) {
        val src = coreTarget.resolve(spec.targetDir).resolve("release").resolve("libvqrlib_jni.so")
        inputs.file(src)
        outputs.dir(layout.projectDirectory.dir("src/main/jniLibs/${spec.abi}"))
    }
    doLast {
        for (spec in abiSpecs) {
            val src = coreTarget.resolve(spec.targetDir).resolve("release").resolve("libvqrlib_jni.so")
            val dstDir = layout.projectDirectory.dir("src/main/jniLibs/${spec.abi}").asFile
            if (src.exists()) {
                dstDir.mkdirs()
                copy { from(src); into(dstDir) }
                logger.lifecycle("copyNativeLibs: ${spec.abi} <- $src")
            } else {
                logger.warn(
                    "copyNativeLibs: MISSING $src — no libvqrlib_jni.so for ${spec.abi}. " +
                        "APK will build but the native library is NOT packaged for this ABI."
                )
            }
        }
    }
}

tasks.named("preBuild") { dependsOn("copyNativeLibs") }

android {
    namespace = "org.vqrlib.androiddemo"
    compileSdk = 35

    defaultConfig {
        applicationId = "org.vqrlib.androiddemo"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"

        // Only ship ABIs the Rust workspace actually builds.
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }

    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    // CameraX
    implementation("androidx.camera:camera-core:1.4.0")
    implementation("androidx.camera:camera-camera2:1.4.0")
    implementation("androidx.camera:camera-lifecycle:1.4.0")
    implementation("androidx.camera:camera-view:1.4.0")
}
