val checkout = rootDir.resolve("../..").canonicalFile
tasks.register<Exec>("generateBindings") {
    group = "nearview"
    description = "Generate Kotlin and Swift from the identical locked Rust interface"
    workingDir = checkout
    commandLine("bash", "Scripts/generate-uniffi-bindings.sh")
    // Cargo owns its dependency and native artifact cache. Run it even if
    // Gradle still has Kotlin sources but a clean removed the native library.
    inputs.files(fileTree(checkout.resolve("Core/nearview-core")) {
        include("**/*.rs", "**/*.toml", "Cargo.lock")
        exclude("target/**")
    })
    outputs.dir(rootDir.resolve("app/build/generated/nearview/kotlin"))
    outputs.upToDateWhen { false }
}
