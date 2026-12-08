plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "io.github.leafevans.hoshi_gba"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.github.leafevans.hoshi_gba"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // Signing with the debug keys until a release key exists.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// The emulator core is Zig, so the APK ships libraries built from the same
// sources the host tests use. Each ABI gets its own Zig build; staging copies
// them into one jniLibs tree that the Android plugin packages.
val coreRoot = rootProject.projectDir.resolve("../..")
val stagedLibs = layout.buildDirectory.dir("generated/hoshi-libs")

val cores = mapOf("arm64-v8a" to ("aarch64" to "android-core"), "x86_64" to ("x86_64" to "android-core-x86_64"))
val coreBuilds = cores.map { (abi, spec) ->
    val (arch, step) = spec
    val output = layout.buildDirectory.dir("generated/hoshi-jni/$abi")
    val build = tasks.register<Exec>("buildHoshiCore_$arch") {
        workingDir(coreRoot)
        inputs.files(coreRoot.resolve("build.zig"), coreRoot.resolve("build.zig.zon"))
        inputs.dir(coreRoot.resolve("src"))
        outputs.dir(output)
        commandLine(
            "zig", "build", step, "-Doptimize=ReleaseSafe",
            "-Dandroid-ndk=${android.ndkDirectory.absolutePath}",
            "--prefix", output.get().asFile.absolutePath,
        )
    }
    abi to build
}

val stageHoshiCore = tasks.register<Sync>("stageHoshiCore") {
    dependsOn(coreBuilds.map { it.second })
    into(stagedLibs)
    for ((abi, build) in coreBuilds) {
        from(build.map { layout.buildDirectory.dir("generated/hoshi-jni/$abi/lib").get().asFile }) { into(abi) }
    }
}

tasks.named("preBuild") { dependsOn(stageHoshiCore) }
android.sourceSets.getByName("main").jniLibs.srcDir(stagedLibs.get().asFile)
