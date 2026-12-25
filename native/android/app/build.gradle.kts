import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// The Compose screens. They only show the state of `presentation` and call its actions.
plugins {
    id("com.android.application")
    kotlin("plugin.compose")
}

android {
    namespace = "com.sendcopy.app"
    compileSdk { version = release(37) { minorApiLevel = 1 } }
    defaultConfig {
        applicationId = "com.azrapps.sendcopy"
        minSdk = 29
        // From 37 on Android asks the user before an app reaches the local network, and direct transfers need that.
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    val keystore = providers.environmentVariable("SENDCOPY_KEYSTORE").orNull
    if (keystore != null) signingConfigs.create("release") {
        storeFile = file(keystore)
        storePassword = providers.environmentVariable("SENDCOPY_KEYSTORE_PASSWORD").get()
        keyAlias = providers.environmentVariable("SENDCOPY_KEY_ALIAS").get()
        keyPassword = storePassword
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // Without a key of its own the app is only for tests. A later version with another key cannot replace it.
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }
    buildFeatures {
        buildConfig = true
        compose = true
    }
    // The core exists only for these. An emulator needs x86_64, but a phone does not.
    defaultConfig.ndk.abiFilters += setOf("arm64-v8a", "armeabi-v7a")
    if (!providers.gradleProperty("sendcopy.phoneOnly").isPresent) defaultConfig.ndk.abiFilters += "x86_64"
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    lint {
        warningsAsErrors = true
        // New versions of libraries and of Android are not a problem of this code.
        disable += setOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion", "OldTargetApi")
        // An APK for phones leaves out the core for x86_64.
        disable += "ChromeOsAbiSupport"
        // Google Play services bring an old Fragment library. No screen of this app is a FragmentActivity, so results do not pass through it.
        disable += "InvalidFragmentVersionForActivityResult"
    }
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
        allWarningsAsErrors = true
    }
}

dependencies {
    implementation(project(":platform"))
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.1")
    // Draws the QR code of a group, and finds the one of another device in the pictures of the camera.
    implementation("com.google.zxing:core:3.5.4")
    implementation("androidx.camera:camera-camera2:1.7.0")
    implementation("androidx.camera:camera-lifecycle:1.7.0")
    // SendCopy records no videos, and no screen uses AppCompat.
    implementation("androidx.camera:camera-view:1.7.0") {
        exclude("androidx.camera", "camera-video")
        exclude("androidx.appcompat")
    }
    testImplementation(kotlin("test-junit"))
    androidTestImplementation(testFixtures(project(":session")))
    androidTestImplementation(kotlin("test-junit"))
    androidTestImplementation(platform("androidx.compose:compose-bom:2026.12.00"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
    androidTestImplementation("androidx.test:runner:1.7.0")
}
