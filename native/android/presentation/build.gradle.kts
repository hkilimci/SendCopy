import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// Plain Kotlin. The Compose screens only show this state and call these actions.
plugins {
    kotlin("jvm")
}

dependencies {
    api(project(":session"))
    testImplementation(kotlin("test-junit5"))
    testImplementation(testFixtures(project(":session")))
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
        allWarningsAsErrors = true
    }
}

tasks.test {
    useJUnitPlatform()
}
