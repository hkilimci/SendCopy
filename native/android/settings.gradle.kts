pluginManagement {
    repositories {
        google { mavenContent { includeGroupAndSubgroups("androidx"); includeGroupAndSubgroups("com.android"); includeGroupAndSubgroups("com.google.testing") } }
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode = RepositoriesMode.FAIL_ON_PROJECT_REPOS
    repositories {
        google {
            mavenContent {
                includeGroupAndSubgroups("androidx")
                includeGroupAndSubgroups("com.android")
                // The scanner for QR codes.
                includeGroupAndSubgroups("com.google.android")
                includeGroupAndSubgroups("com.google.firebase")
                includeGroupAndSubgroups("com.google.mlkit")
            }
        }
        mavenCentral()
    }
}

rootProject.name = "SendCopy"
include(":domain", ":session", ":presentation")
// The other modules need no Android SDK, so their tests run anywhere.
if (System.getenv("ANDROID_HOME") != null || file("local.properties").exists()) include(":platform", ":app")
