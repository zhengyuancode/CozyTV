import groovy.json.JsonSlurper
import java.net.URI

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "app.cozytv.cozytv"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    defaultConfig {
        applicationId = "app.cozytv.cozytv"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }
    buildTypes {
        release {
            // Local previews only. Distribution requires a persistent release key.
            signingConfig = signingConfigs.getByName("debug")
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

flutter { source = "../.." }

repositories {
    maven {
        url = uri("https://raw.githubusercontent.com/rustls/rustls-platform-verifier/maven-archive/android-release-support/maven/")
        content { includeGroup("org.rustls") }
    }
}

dependencies {
    // Must match rustls-platform-verifier-android in iroh_quic/rust/Cargo.lock.
    implementation("org.rustls:rustls-platform-verifier:0.2.0")
    implementation("androidx.webkit:webkit:1.14.0")
}

// Use the Rust sources shipped with the locked Dart package. Adding the
// cross-platform iroh_flutter plugin would also replace our Apple/Windows builds.
val config = file("../../.dart_tool/package_config.json")
val packages = (JsonSlurper().parse(config) as Map<*, *>)["packages"] as List<*>
val iroh = packages.filterIsInstance<Map<*, *>>().single { it["name"] == "iroh_quic" }
val rust = File(config.toURI().resolve(URI(iroh["rootUri"] as String))).resolve("rust")
val targets = mapOf(
    "android-arm64" to Pair("arm64-v8a", "aarch64-linux-android"),
    "android-arm" to Pair("armeabi-v7a", "armv7-linux-androideabi"),
    "android-x64" to Pair("x86_64", "x86_64-linux-android")
)
val selected = providers.gradleProperty("target-platform").orNull?.split(",") ?: targets.keys
// Flutter defaults to all supported ABIs even for a single target. Do not
// advertise architectures that only have transitive plugin libraries.
if (providers.gradleProperty("split-per-abi").orNull != "true") {
    android.defaultConfig.ndk {
        abiFilters.clear()
        abiFilters.addAll(selected.map { targets.getValue(it).first })
    }
}
val cargoDir = layout.buildDirectory.dir("cargo").get().asFile
val ndk = androidComponents.sdkComponents.ndkDirectory
for (platform in selected) {
    val (abi, triple) = targets.getValue(platform)
    val jni = layout.buildDirectory.dir("iroh/$abi/jni").get().asFile
    android.sourceSets.getByName("main").jniLibs.srcDir(jni)
    val buildIroh = tasks.register<Exec>("buildIroh_${abi}") {
        inputs.dir(rust.resolve("src"))
        inputs.files(rust.resolve("Cargo.lock"), rust.resolve("Cargo.toml"), rust.resolve("build.rs"))
        outputs.file(jni.resolve("$abi/libirohdart_ffi.so"))
        workingDir(rootDir)
        commandLine("cargo", "build", "--release", "--locked", "--lib",
            "--manifest-path", rust.resolve("Cargo.toml"), "--target", triple,
            "--target-dir", cargoDir)
        doFirst {
            val bin = ndk.get().asFile.resolve("toolchains/llvm/prebuilt").listFiles()!!
                .single { it.isDirectory }.resolve("bin")
            val prefix = triple.replace("armv7-", "armv7a-") + "24"
            val windows = System.getProperty("os.name").startsWith("Windows")
            val clang = bin.resolve(prefix + if (windows) "-clang.cmd" else "-clang")
            val key = triple.replace('-', '_')
            environment("CC_$key", clang)
            environment("AR_$key", bin.resolve(if (windows) "llvm-ar.exe" else "llvm-ar"))
            environment("CARGO_TARGET_${key.uppercase()}_LINKER", clang)
        }
        doLast {
            cargoDir.resolve("$triple/release/libirohdart_ffi.so")
                .copyTo(jni.resolve("$abi/libirohdart_ffi.so"), overwrite = true)
        }
    }
    tasks.named("preBuild") { dependsOn(buildIroh) }
}
