plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

val coreTag = providers.gradleProperty("coreVersion")
    .orElse(providers.fileContents(layout.projectDirectory.file("libs/core-version.txt")).asText.map { it.trim() })
    .getOrElse("dev")
require(coreTag.matches(Regex("[A-Za-z0-9._-]+")))
val buildNumber = providers.gradleProperty("buildNumber").getOrElse("100000").toInt()
val licenses = tasks.register<Sync>("bundleLicenses") {
    into(layout.buildDirectory.dir("generated/licenses"))
    from(rootProject.files("LICENSE", "NOTICE"))
    from(rootProject.file("third_party")) { into("third_party") }
    from("libs/licenses") { into("dependencies") }
}

// Release signing material is supplied through the environment only; no secret
// or keystore path is stored in this repository. scripts/build-stream-apk.sh
// decodes TSUBASA_STREAM_KEYSTORE_BASE64 (if used) into a private temp file and
// exports TSUBASA_STREAM_KEYSTORE for Gradle. Without all required variables the
// release variant is intentionally built unsigned.
val signingStore = System.getenv("TSUBASA_STREAM_KEYSTORE")?.takeIf { it.isNotBlank() }
val signingStorePassword = System.getenv("TSUBASA_STREAM_KEYSTORE_PASSWORD")?.takeIf { it.isNotBlank() }
val signingAlias = System.getenv("TSUBASA_STREAM_KEY_ALIAS")?.takeIf { it.isNotBlank() }
val signingKeyPassword = System.getenv("TSUBASA_STREAM_KEY_PASSWORD")?.takeIf { it.isNotBlank() } ?: signingStorePassword
val signingRequested = listOf(
    System.getenv("TSUBASA_STREAM_KEYSTORE"),
    System.getenv("TSUBASA_STREAM_KEYSTORE_PASSWORD"),
    System.getenv("TSUBASA_STREAM_KEY_ALIAS"),
).any { !it.isNullOrBlank() }
val signingConfigured = signingStore != null && signingStorePassword != null && signingAlias != null
if (signingRequested && !signingConfigured) {
    throw GradleException(
        "Incomplete release signing environment: set TSUBASA_STREAM_KEYSTORE, " +
            "TSUBASA_STREAM_KEYSTORE_PASSWORD and TSUBASA_STREAM_KEY_ALIAS together " +
            "(TSUBASA_STREAM_KEY_PASSWORD defaults to the store password), " +
            "or unset all of them to build an unsigned release."
    )
}
if (signingStore != null && !file(signingStore).isFile) {
    throw GradleException("TSUBASA_STREAM_KEYSTORE does not point to a readable file")
}

android {
    namespace = "dev.reihard.tsubasa.stream"
    compileSdk = 35
    defaultConfig {
        applicationId = "dev.reihard.tsubasa.stream"
        minSdk = 26
        targetSdk = 35
        versionCode = buildNumber
        versionName = "${coreTag.removePrefix("v")}-$buildNumber"
        buildConfigField("String", "CORE_VERSION", "\"$coreTag\"")
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk { abiFilters += "arm64-v8a" }
    }
    signingConfigs {
        if (signingConfigured) {
            create("release") {
                storeFile = file(signingStore!!)
                storePassword = signingStorePassword
                keyAlias = signingAlias
                keyPassword = signingKeyPassword
            }
        }
    }
    buildTypes {
        debug {
            applicationIdSuffix = ".debug"
            if (file("libs/emulator-enabled").isFile) ndk { abiFilters += "x86_64" }
        }
        release {
            isDebuggable = false
            isJniDebuggable = false
            isMinifyEnabled = false
            isShrinkResources = false
            signingConfig = signingConfigs.findByName("release")
        }
    }
    buildFeatures { compose = true; buildConfig = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    sourceSets["main"].assets.srcDir(layout.buildDirectory.dir("generated/licenses"))
}
tasks.named("preBuild") { dependsOn(licenses) }
kotlin { jvmToolchain(17) }
dependencies {
    implementation(files("libs/yamabiko.aar"))
    implementation(platform("androidx.compose:compose-bom:2025.05.01"))
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.core:core-ktx:1.16.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    // Local-only QR enrollment scanner: CameraX for the preview/analysis pipeline and
    // ZXing core for on-device QR decoding. No Play Services, no ML Kit, no network.
    implementation("androidx.camera:camera-core:1.4.2")
    implementation("androidx.camera:camera-camera2:1.4.2")
    implementation("androidx.camera:camera-lifecycle:1.4.2")
    implementation("androidx.camera:camera-view:1.4.2")
    implementation("com.google.zxing:core:3.5.4")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20250517")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}
