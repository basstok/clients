import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

// The shared design directories also contain their own documentation. Stage only
// the fixture's data/media into the instrumentation APK, never the product APK.
abstract class StageMarketingTestAssets : DefaultTask() {
    @get:InputDirectory
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val marketing: DirectoryProperty
    @get:InputDirectory
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val portraits: DirectoryProperty
    @get:OutputDirectory
    abstract val destination: DirectoryProperty
    @get:javax.inject.Inject
    abstract val files: FileSystemOperations

    @TaskAction
    fun stage() {
        files.sync {
            from(marketing) { include("football.json", "media/**") }
            from(portraits) { include("*.jpg") }
            into(destination)
        }
    }
}

val firebaseInputs = mapOf(
    "google_app_id" to providers.environmentVariable("BASSTOK_ANDROID_FIREBASE_APP_ID").orNull,
    "google_api_key" to providers.environmentVariable("BASSTOK_ANDROID_FIREBASE_API_KEY").orNull,
    "gcm_defaultSenderId" to providers.environmentVariable("BASSTOK_ANDROID_FIREBASE_SENDER_ID").orNull,
    "project_id" to providers.environmentVariable("BASSTOK_ANDROID_FIREBASE_PROJECT_ID").orNull,
)
val firebaseConfigured = firebaseInputs.values.all { !it.isNullOrBlank() }
if (!firebaseConfigured && firebaseInputs.values.any { it != null })
    throw GradleException("Firebase configuration is incomplete; supply all four protected BASSTOK_ANDROID_FIREBASE_* inputs or none")
if (firebaseConfigured && firebaseInputs.values.any { !requireNotNull(it).matches(Regex("[A-Za-z0-9_:.-]{1,256}")) })
    throw GradleException("Firebase configuration contains invalid characters")

val externalSigningValues = mapOf(
    "storeFile" to providers.environmentVariable("BASSTOK_ANDROID_KEYSTORE_FILE").orNull,
    "storePassword" to providers.environmentVariable("BASSTOK_ANDROID_KEYSTORE_PASSWORD").orNull,
    "keyAlias" to providers.environmentVariable("BASSTOK_ANDROID_KEY_ALIAS").orNull,
    "keyPassword" to providers.environmentVariable("BASSTOK_ANDROID_KEY_PASSWORD").orNull,
)
val externalSigningConfigured = externalSigningValues.values.all { !it.isNullOrBlank() }
if (!externalSigningConfigured && externalSigningValues.values.any { !it.isNullOrBlank() }) {
    throw GradleException(
        "Android release signing is partially configured; provide all " +
            "BASSTOK_ANDROID_KEYSTORE_* and BASSTOK_ANDROID_KEY_* inputs",
    )
}

val candidateVersionCodeInput = providers.environmentVariable("BASSTOK_ANDROID_VERSION_CODE").orNull
val candidateVersionCode = candidateVersionCodeInput?.toIntOrNull()?.takeIf { it > 0 }
    ?: if (candidateVersionCodeInput == null) 1 else throw GradleException(
        "BASSTOK_ANDROID_VERSION_CODE must be a positive integer",
    )
val candidateVersionName = providers.environmentVariable("BASSTOK_ANDROID_VERSION_NAME")
    .orNull
    ?.takeIf { it.isNotBlank() }
    ?: "0.1.0"

val nativeToolchain = Properties().apply {
    val pins = providers.fileContents(rootProject.layout.projectDirectory.file("native-toolchain.properties"))
    load(pins.asText.get().reader())
}

android {
    namespace = "com.basstok.app"
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }
    buildToolsVersion = "37.0.0"
    ndkVersion = nativeToolchain.getProperty("android_ndk_version") ?: error("Missing Android NDK version")

    defaultConfig {
        applicationId = "com.basstok.app"
        minSdk = 26
        targetSdk = 37
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
        externalNativeBuild { cmake { arguments += "-DANDROID_PLATFORM=android-26" } }
        versionCode = candidateVersionCode
        versionName = candidateVersionName

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        buildConfigField("boolean", "FIREBASE_CONFIGURED", firebaseConfigured.toString())
        buildConfigField("boolean", "PUBLIC_FREE_RELEASE", "false")
        if (firebaseConfigured) firebaseInputs.forEach { (name, value) -> resValue("string", name, requireNotNull(value)) }
        buildConfigField("String", "PRIVACY_URL", "\"https://basstok.com/privacy\"")
        buildConfigField("String", "TERMS_URL", "\"https://basstok.com/terms\"")
        buildConfigField("String", "SUPPORT_URL", "\"https://basstok.com/support\"")
        buildConfigField("String", "ACCOUNT_DELETION_URL", "\"https://basstok.com/account-deletion\"")
    }

    signingConfigs {
        if (externalSigningConfigured) {
            create("externalRelease") {
                storeFile = file(externalSigningValues.getValue("storeFile")!!)
                storePassword = externalSigningValues.getValue("storePassword")
                keyAlias = externalSigningValues.getValue("keyAlias")
                keyPassword = externalSigningValues.getValue("keyPassword")
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
                enableV4Signing = true
            }
        }
    }

    buildTypes {
        debug {
            if (providers.environmentVariable("BASSTOK_ANDROID_STORE_GALLERY").orNull == "1") {
                buildConfigField("boolean", "PUBLIC_FREE_RELEASE", "true")
            }
        }
        release {
            // Public 1.0 is Free; debug remains the complete development surface.
            buildConfigField("boolean", "PUBLIC_FREE_RELEASE", "true")
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (externalSigningConfigured) {
                signingConfig = signingConfigs.getByName("externalRelease")
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = nativeToolchain.getProperty("android_cmake_version") ?: error("Missing Android CMake version")
        }
    }

    bundle {
        language { enableSplit = false }
    }

    buildFeatures {
        buildConfig = true
        compose = true
        resValues = firebaseConfigured
    }

    sourceSets.getByName("test").resources.directories.add(
        rootProject.layout.projectDirectory.dir("../docs/contract-fixtures").asFile.absolutePath,
    )
}

androidComponents.onVariants { variant ->
    val assets = variant.androidTest?.sources?.assets ?: return@onVariants
    val design = rootProject.layout.projectDirectory.dir("../design")
    val stage = tasks.register<StageMarketingTestAssets>("stage${variant.name.replaceFirstChar { it.uppercaseChar() }}MarketingTestAssets") {
        marketing.set(design.dir("marketing"))
        portraits.set(design.dir("photography/marketing-avatars-20261126"))
    }
    assets.addGeneratedSourceDirectory(stage, StageMarketingTestAssets::destination)
}

dependencies {
    implementation("com.android.billingclient:billing-ktx:9.1.0")
    implementation("com.google.android.play:integrity:1.6.0")
    implementation("com.google.firebase:firebase-messaging:25.1.3")
    implementation(platform("androidx.compose:compose-bom:2026.11.01"))
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.core:core-ktx:1.19.0")
    implementation("androidx.core:core-telecom:1.0.1")
    implementation("androidx.credentials:credentials:1.5.0")
    implementation("androidx.credentials:credentials-play-services-auth:1.5.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material3:material3-adaptive-navigation-suite")
    implementation("androidx.compose.material3.adaptive:adaptive")
    implementation("androidx.compose.material3.adaptive:adaptive-layout")
    implementation("androidx.compose.runtime:runtime-retain")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("androidx.media3:media3-exoplayer:1.11.0")
    implementation("androidx.media3:media3-ui:1.11.0")
    implementation("io.github.webrtc-sdk:android:144.7559.14")

    debugImplementation("androidx.compose.ui:ui-tooling")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
    androidTestImplementation(platform("androidx.compose:compose-bom:2026.11.01"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    androidTestImplementation("androidx.compose.ui:ui-test-junit4-accessibility")
    androidTestImplementation("androidx.test.ext:junit-ktx:1.3.0")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.espresso:espresso-intents:3.7.0")
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.4.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20260814")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}
