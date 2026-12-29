plugins {
    id("com.android.application")
    kotlin("android")
}

val checkout = rootDir.resolve("../..").canonicalFile
val rustNdkVersion = "27.2.12479018"
android {
    namespace = "local.nearview.viewer"
    compileSdk = 35
    buildToolsVersion = "35.0.0"
    ndkVersion = rustNdkVersion
    defaultConfig {
        applicationId = "local.nearview.viewer"
        minSdk = 28
        targetSdk = 35
        versionCode = 1
        versionName = "0.3.0-dev"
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
    buildTypes {
        release { isMinifyEnabled = false }
    }
    lint { abortOnError = true }
}
kotlin { jvmToolchain(17) }

dependencies {
    implementation("com.google.zxing:core:3.5.3")
    implementation("net.java.dev.jna:jna:5.17.0@aar")
    testImplementation("junit:junit:4.13.2")
}

val sdkRoot = androidComponents.sdkComponents.sdkDirectory
val buildRust by tasks.registering(Exec::class) {
    group = "nearview"
    description = "Build the pinned UniFFI bridge for ARM64 phones and x86_64 emulators"
    dependsOn(":generateBindings")
    workingDir = checkout
    doFirst {
        environment("ANDROID_NDK_HOME", sdkRoot.get().asFile.resolve("ndk/$rustNdkVersion"))
    }
    commandLine("bash", "Scripts/build-android-core.sh")
    outputs.dir(layout.buildDirectory.dir("generated/nearview/jniLibs"))
    outputs.upToDateWhen { false }
}
tasks.named("preBuild") { dependsOn(buildRust) }
