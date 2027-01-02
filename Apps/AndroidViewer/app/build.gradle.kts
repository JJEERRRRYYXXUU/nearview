import java.util.Properties

plugins {
    id("com.android.application")
    kotlin("android")
    id("org.jetbrains.kotlin.plugin.compose")
}

val checkout = rootDir.resolve("../..").canonicalFile
val supportPage = checkout.resolve("Core/Support.txt").readText().trim().also {
    require(it.startsWith("https://") && it.none { c -> c.isWhitespace() || c == '"' || c == '\\' })
}
// Only a developer's local release build can see release credentials.
// A partial configuration fails closed. Never sign a release with a debug key.
val signingFile = rootDir.resolve("signing.local.properties")
val localSigning = if (System.getenv("CI") == null && signingFile.isFile)
    Properties().apply { signingFile.inputStream().use { load(it) } } else null
fun Properties.secret(key: String): String =
    requireNotNull(getProperty(key)?.takeIf { it.isNotBlank() }) { "Missing $key in local signing properties" }

val rustNdk = providers.exec {
    workingDir = checkout
    commandLine("python3", "-B", "Scripts/android_ndk.py")
}.standardOutput.asText.get().trim()
val rustNdkProperties = Properties().apply {
    file("$rustNdk/source.properties").inputStream().use { load(it) }
}
android {
    namespace = "local.nearview.viewer"
    compileSdk = 35
    buildToolsVersion = "35.0.0"
    ndkVersion = rustNdkProperties.getProperty("Pkg.Revision").trim()
    ndkPath = rustNdk
    defaultConfig {
        applicationId = "local.nearview.viewer"
        minSdk = 28
        targetSdk = 35
        versionCode = 2
        versionName = "0.5.0"
        buildConfigField("String", "SUPPORT_URL", "\"$supportPage\"")
        ndk { abiFilters += setOf("arm64-v8a", "x86_64") }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    sourceSets["main"].apply {
        java.srcDirs("src/main/kotlin", "build/generated/nearview/kotlin")
        jniLibs.srcDir("build/generated/nearview/jniLibs")
    }
    // Opt in only for builds that need ConnectivityManager's default-network callback.
    if (providers.gradleProperty("networkCallback").orNull == "true") {
        sourceSets["debug"].manifest.srcFile("src/callback/AndroidManifest.xml")
    }
    signingConfigs.getByName("debug") {
        enableV2Signing = true
        enableV3Signing = true
    }
    val localRelease = localSigning?.let { config ->
        signingConfigs.create("localRelease") {
            storeFile = rootDir.resolve(config.secret("storeFile")).canonicalFile.also {
                require(it.isFile && it.extension in setOf("jks", "keystore")) { "Check the local release keystore" }
            }
            storePassword = config.secret("storePassword")
            keyAlias = config.secret("keyAlias")
            keyPassword = config.secret("keyPassword")
            enableV2Signing = true
            enableV3Signing = true
        }
    }
    buildTypes {
        release {
            isDebuggable = false
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = localRelease
        }
    }
    buildFeatures { compose = true; buildConfig = true }
    sourceSets["test"].java.srcDir("src/uiTest/kotlin")
    testOptions.unitTests.isIncludeAndroidResources = true
    lint { abortOnError = true }
}
kotlin {
    jvmToolchain(17)
    sourceSets["test"].kotlin.srcDir("../host-tests/src/test/kotlin")
    sourceSets["test"].kotlin.exclude("**/AndroidMediaTest.kt", "**/BindingTest.kt", "**/MobileInputTest.kt",
        "**/ViewportParityTest.kt", "**/KeyboardTest.kt")
}

dependencies {
    implementation("com.google.zxing:core:3.5.3")
    implementation("net.java.dev.jna:jna:5.17.0@aar")
    implementation(viewerUi.activity)
    implementation(viewerUi.ui)
    implementation(viewerUi.material)
    testImplementation("junit:junit:4.13.2")
    testImplementation(viewerUi.testing)
    testImplementation("org.robolectric:robolectric:4.15.1")
    testImplementation("net.java.dev.jna:jna:5.17.0")
}

val buildRust by tasks.registering(Exec::class) {
    group = "nearview"
    description = "Build the pinned UniFFI bridge for ARM64 phones and x86_64 emulators"
    dependsOn(":generateBindings")
    workingDir = checkout
    environment("ANDROID_NDK_HOME", rustNdk)
    commandLine("bash", "Scripts/build-android-core.sh")
    outputs.dir(layout.buildDirectory.dir("generated/nearview/jniLibs"))
    outputs.upToDateWhen { false }
}
tasks.named("preBuild") { dependsOn(buildRust) }

// These are host-side tests against the same generated Kotlin API, with
// Android resources and Compose enabled. No test activity enters the APK.
tasks.withType<Test>().configureEach {
    val native = System.getenv("CARGO_TARGET_DIR")?.let(::file) ?: checkout.resolve(".build/rust")
    val desktop = native.resolve("debug")
    val vectors = checkout.resolve("Tests/Fixtures/CoreParity.json")
    inputs.file(desktop.resolve(System.mapLibraryName("nearview_bridge")))
    inputs.file(vectors)
    systemProperty("nearview.vectors", vectors.absolutePath)
    System.getenv("NEARVIEW_TEST_QR")?.let { path ->
        inputs.file(path)
        systemProperty("nearview.hostQR", path)
    }
    systemProperty("jna.library.path", desktop.absolutePath)
    systemProperty("robolectric.dependency.repo.url", "https://repo.maven.apache.org/maven2")
    systemProperty("nearview.captures", layout.buildDirectory.dir("previews").get().asFile.absolutePath)
    outputs.dir(layout.buildDirectory.dir("previews"))
    maxHeapSize = "3g"
    maxParallelForks = 1
    testLogging { events("passed", "failed", "skipped") }
}
