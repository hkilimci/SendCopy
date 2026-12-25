import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// The calls to Android. The Rust core for the phone comes from build-core.sh.
plugins {
    id("com.android.library")
}

android {
    namespace = "com.sendcopy.platform"
    compileSdk { version = release(37) { minorApiLevel = 1 } }
    defaultConfig {
        // Android 10 is the first version that saves to Downloads without a storage permission.
        minSdk = 29
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    // Android 17 asks the user before an app reaches the local network, but only from target 37 on.
    testOptions.targetSdk = 36
    sourceSets["main"].jniLibs.directories.add("jniLibs")
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    lint {
        warningsAsErrors = true
        abortOnError = true
        // New versions of libraries are not a problem of this code.
        disable += setOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion")
    }
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
        allWarningsAsErrors = true
    }
}

dependencies {
    api(project(":presentation"))
    implementation("androidx.core:core-ktx:1.20.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    // Reads the text in pictures. Google Play services hold the model, so the app stays small.
    implementation("com.google.android.gms:play-services-mlkit-text-recognition:19.0.1") { exclude("androidx.appcompat") }
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
    androidTestImplementation(kotlin("test-junit"))
}
