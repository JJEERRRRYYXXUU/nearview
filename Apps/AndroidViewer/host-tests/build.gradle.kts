import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.zip.ZipFile

plugins {
    kotlin("jvm")
}

val checkout = rootDir.resolve("../..").canonicalFile
val nativeTarget = System.getenv("CARGO_TARGET_DIR")?.let(::file) ?: checkout.resolve(".build/rust")
val androidAars by configurations.creating { isTransitive = false }
val extracted = layout.buildDirectory.dir("aar-classes")
val extractAndroidTestClasses by tasks.registering {
    inputs.files(androidAars)
    outputs.dir(extracted)
    doLast {
        val destination = extracted.get().asFile.toPath()
        Files.createDirectories(destination)
        androidAars.forEach { aar ->
            // AndroidX archives may mark classes.jar read-only. Copy its
            // bytes, without inheriting the ZIP mode on subsequent builds.
            ZipFile(aar).use { archive ->
                val target = destination.resolve(aar.nameWithoutExtension + ".jar")
                archive.getInputStream(checkNotNull(archive.getEntry("classes.jar"))).use {
                    Files.copy(it, target, StandardCopyOption.REPLACE_EXISTING)
                }
            }
        }
    }
}
dependencies {
    // API 35 framework classes for the desktop compiler. Never packaged in the APK.
    val framework = "org.robolectric:android-all:15-robolectric-12650502"
    compileOnly(framework)
    testImplementation(framework)
    implementation("com.google.zxing:core:3.5.3")
    implementation("net.java.dev.jna:jna:5.17.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.15.1") {
        exclude(group = "androidx.test", module = "monitor")
        exclude(group = "androidx.test.espresso", module = "espresso-idling-resource")
    }
    androidAars("androidx.test:monitor:1.7.2@aar")
    androidAars("androidx.test.espresso:espresso-idling-resource:3.6.1@aar")
    testImplementation(files(extracted.map { fileTree(it).matching { include("*.jar") } })
        .builtBy(extractAndroidTestClasses))
}

kotlin {
    jvmToolchain(17)
    sourceSets.main {
        kotlin.srcDirs("../app/src/main/kotlin", "../app/build/generated/nearview/kotlin")
        // The Android plugin compiles these with real Compose resources.
        kotlin.exclude("**/MainActivity.kt", "**/SessionScreen.kt", "**/Panels.kt",
            "**/SessionChrome.kt", "**/ViewerHome.kt", "**/StudioIcon.kt")
    }
    sourceSets.test {
        kotlin.srcDir("../app/src/test/kotlin")
        kotlin.exclude("**/ActivityTest.kt", "**/PreviewTest.kt", "**/TestKeyStore.kt")
    }
}
tasks.compileKotlin { dependsOn(":generateBindings") }
tasks.test {
    // A native-only fix can leave every generated Kotlin byte unchanged.
    inputs.file(nativeTarget.resolve("debug").resolve(System.mapLibraryName("nearview_bridge")))
    val vectors = checkout.resolve("Tests/Fixtures/CoreParity.json")
    inputs.file(vectors)
    systemProperty("nearview.vectors", vectors.absolutePath)
    outputs.dir(layout.buildDirectory.dir("previews"))
    maxHeapSize = "3g"
    maxParallelForks = 1
    systemProperty("jna.library.path", nativeTarget.resolve("debug").absolutePath)
    systemProperty("robolectric.dependency.repo.url", "https://repo.maven.apache.org/maven2")
    systemProperty("nearview.captures", layout.buildDirectory.dir("previews").get().asFile.absolutePath)
    testLogging { events("passed", "failed", "skipped") }
}
