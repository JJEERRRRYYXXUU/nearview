pluginManagement {
    repositories {
        google {
            content {
                includeGroupByRegex("com[.]android.*")
                includeGroupByRegex("androidx[.].*")
                includeGroupByRegex("com[.]google[.]testing.*")
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
    plugins {
        id("com.android.application") version "8.7.3"
        id("org.jetbrains.kotlin.android") version "2.0.21"
        id("org.jetbrains.kotlin.plugin.compose") version "2.0.21"
        id("org.jetbrains.kotlin.jvm") version "2.0.21"
    }
}

dependencyResolutionManagement {
    // Keep runtime and instrumented UI code on the same AndroidX train
    // tested against compileSdk 35, AGP 8.7 and Kotlin 2.0.21. Updating the
    // graphics-path transitive native payload also requires a binary review.
    versionCatalogs {
        create("viewerUi") {
            version("compose", "1.7.6")
            library("activity", "androidx.activity:activity-compose:1.9.3")
            library("ui", "androidx.compose.ui", "ui").versionRef("compose")
            library("testing", "androidx.compose.ui", "ui-test-junit4").versionRef("compose")
            library("material", "androidx.compose.material3:material3:1.3.1")
        }
    }
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google {
            content {
                includeGroupByRegex("com[.]android.*")
                includeGroupByRegex("androidx[.].*")
            }
        }
        mavenCentral()
    }
}

rootProject.name = "NearviewAndroid"
// Keep protocol, media, input and pairing checks usable without an SDK.
// Activity and Compose previews use the Android plugin's resource-aware JVM runner.
if (providers.gradleProperty("jvmOnly").isPresent) include(":host-tests") else include(":app")
