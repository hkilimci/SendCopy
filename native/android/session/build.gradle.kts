import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// Plain Kotlin. `Platform` gives it the main thread, the Android Keystore and the files of the phone.
plugins {
    kotlin("jvm")
    kotlin("plugin.serialization")
    `java-test-fixtures`
}

dependencies {
    api(project(":domain"))
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
    // Requests and answers of `Core`.
    api("org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0")
    testImplementation(kotlin("test-junit5"))
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    // The bridge to the Rust core.
    sourceSets.main { kotlin.srcDir("../../../rust-core/native/android") }
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
        allWarningsAsErrors = true
    }
}

tasks.test {
    useJUnitPlatform()
    // Both come from test.sh. Without them the live tests are skipped.
    val libraries = providers.environmentVariable("SENDCOPY_CORE_LIBS").orNull
    if (libraries != null) systemProperty("java.library.path", libraries)
    inputs.property("backend", providers.environmentVariable("SENDCOPY_TEST_BACKEND").orElse(""))
    inputs.property("libraries", libraries.orEmpty())
    testLogging { events("failed", "skipped") }
}
