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
        id("org.jetbrains.kotlin.jvm") version "2.0.21"
    }
}

dependencyResolutionManagement {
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
// The host harness type-checks the same Activity, codec adapters and UniFFI
// sources without resolving the Android Gradle plugin or needing a device SDK.
if (providers.gradleProperty("jvmOnly").isPresent) include(":host-tests") else include(":app")
