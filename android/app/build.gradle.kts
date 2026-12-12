plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Self-test hooks (`--cfg zigner_selftest*`, see tool/vault_selftest.sh) may be
// compiled only into the isolated self-test debug variant, and that variant only
// with them. Release and profile packaging can never contain the hooks.
val vaultSelfTest = providers.gradleProperty("zignerVaultSelfTest").orNull == "true"
val selfTestRustFlags =
    System.getenv()
        .filterKeys {
            it == "CARGO_ENCODED_RUSTFLAGS" ||
                it == "RUSTFLAGS" ||
                it == "CARGO_BUILD_RUSTFLAGS" ||
                (it.startsWith("CARGO_TARGET_") && it.endsWith("_RUSTFLAGS"))
        }
        .values
        .any { it.contains("zigner_selftest") }
val requestedTasks = gradle.startParameter.taskNames.map { it.lowercase() }
val buildsOtherThanDebug = requestedTasks.any { it.contains("release") || it.contains("profile") }

if (selfTestRustFlags && (!vaultSelfTest || buildsOtherThanDebug)) {
    throw GradleException(
        "Rust self-test cfgs are set, but this is not the self-test debug build. " +
            "Unset the Rust flags, or build with tool/vault_selftest.sh."
    )
}

if (vaultSelfTest && buildsOtherThanDebug) {
    throw GradleException("zignerVaultSelfTest=true applies only to the debug build.")
}

if (vaultSelfTest && requestedTasks.isNotEmpty() && !selfTestRustFlags) {
    throw GradleException(
        "The vault self-test build requires its Rust cfg. Build it with tool/vault_selftest.sh."
    )
}

// Requested task names do not name every variant: `assemble`, `build` or `bundle`
// schedule release and profile too. With either self-test switch set, refuse any
// scheduled task of a non-debug variant, in any project (including the Rust build).
if (selfTestRustFlags || vaultSelfTest) {
    val nonDebugVariantTask = Regex("(?<!Art|Baseline)(Release|Profile)([A-Z]|$)")
    gradle.taskGraph.whenReady {
        val offending =
            allTasks.filter { nonDebugVariantTask.containsMatchIn(it.name) }.take(3).map { it.path }
        if (offending.isNotEmpty()) {
            throw GradleException(
                "Vault self-test settings apply only to the debug build, but this build " +
                    "schedules ${offending.joinToString()}. Build with tool/vault_selftest.sh."
            )
        }
    }
}

// The native interface version Kotlin accepts (rust/src/native_signer.rs).
val nativeAbi = 2
val nativeSelfTestFlag = 0x100

android {
    namespace = "org.zcash.airgap.airgapped_zcash_signer"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "org.zcash.airgap.airgapped_zcash_signer"
        // Auth-per-use CryptoObject with device-credential fallback requires API 30.
        minSdk = 30
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        buildConfigField("int", "EXPECTED_NATIVE_ABI", "$nativeAbi")
        buildConfigField("boolean", "VAULT_SELF_TEST", "false")
    }

    buildTypes {
        debug {
            // Exercise real authenticated crypto without touching the user's app data.
            if (vaultSelfTest) {
                applicationIdSuffix = ".vault_test"
                manifestPlaceholders["appLabel"] = "Zigner vault self-test"
                buildConfigField("int", "EXPECTED_NATIVE_ABI", "${nativeAbi or nativeSelfTestFlag}")
                buildConfigField("boolean", "VAULT_SELF_TEST", "true")
            }
        }
        release {
            // Production signing must be configured explicitly; never ship a debug-signed release.
            signingConfig = null
        }
    }

    defaultConfig.manifestPlaceholders["appLabel"] = "Zigner"
    sourceSets.getByName("test").resources.srcDir("src/main/res/raw")
    // Shared cross-language fixtures (test classpath only; not packaged).
    sourceSets.getByName("test").resources.srcDir("../../test_vectors")
    if (vaultSelfTest) {
        sourceSets.getByName("debug").java.srcDir("src/vaultTest/kotlin")
        sourceSets.getByName("test").java.srcDir("src/vaultTestTest/kotlin")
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

dependencies {
    // Open-source QR reading: CameraX frames decoded by ZXing (pure Java, no dependencies).
    implementation("com.google.zxing:core:3.5.4")
    implementation("androidx.camera:camera-camera2:1.6.1")
    implementation("androidx.camera:camera-lifecycle:1.6.1")
    implementation("androidx.camera:camera-view:1.6.1")
    testImplementation("junit:junit:4.13.2")
}
