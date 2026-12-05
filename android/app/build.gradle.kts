plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Self-test hooks (`--cfg zigner_selftest*`, see tool/vault_selftest.sh) may be
// compiled only into the isolated self-test debug variant, and that variant only
// with them. Release and profile packaging can never contain the hooks.
val vaultSelfTest = providers.gradleProperty("zignerVaultSelfTest").orNull == "true"
val selfTestRustFlags = System.getenv().filterKeys {
    it == "CARGO_ENCODED_RUSTFLAGS" || it == "RUSTFLAGS" ||
        (it.startsWith("CARGO_TARGET_") && it.endsWith("_RUSTFLAGS"))
}.values.any { it.contains("zigner_selftest") }
val requestedTasks = gradle.startParameter.taskNames.map { it.lowercase() }
val buildsOtherThanDebug = requestedTasks.any { it.contains("release") || it.contains("profile") }
if (selfTestRustFlags && (!vaultSelfTest || buildsOtherThanDebug)) {
    throw GradleException(
        "Rust self-test cfgs are set, but this is not the self-test debug build. " +
            "Unset the Rust flags, or build with tool/vault_selftest.sh.")
}
if (vaultSelfTest && buildsOtherThanDebug) {
    throw GradleException("zignerVaultSelfTest=true applies only to the debug build.")
}
if (vaultSelfTest && requestedTasks.isNotEmpty() && !selfTestRustFlags) {
    throw GradleException("The vault self-test build requires its Rust cfg. Build it with tool/vault_selftest.sh.")
}
// Requested task names do not name every variant: `assemble`, `build` or `bundle`
// schedule release and profile too. With either self-test switch set, refuse any
// scheduled task of a non-debug variant, in any project (including the Rust build).
if (selfTestRustFlags || vaultSelfTest) {
    val nonDebugVariantTask = Regex("(?<!Art|Baseline)(Release|Profile)([A-Z]|$)")
    gradle.taskGraph.whenReady {
        val offending = allTasks.map { it.path }.filter { nonDebugVariantTask.containsMatchIn(it.substringAfterLast(':')) }
        if (offending.isNotEmpty()) {
            throw GradleException(
                "Vault self-test settings apply only to the debug build, but this build " +
                    "schedules ${offending.take(3).joinToString()}. Build with tool/vault_selftest.sh.")
        }
    }
}
// The native interface version Kotlin accepts (rust/src/native_signer.rs).
val nativeAbi = 1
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
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "org.zcash.airgap.airgapped_zcash_signer"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // Per-operation CryptoObject authentication with device-credential fallback.
        minSdk = 30
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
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
    if (vaultSelfTest) sourceSets.getByName("debug").java.srcDir("src/vaultTest/kotlin")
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
