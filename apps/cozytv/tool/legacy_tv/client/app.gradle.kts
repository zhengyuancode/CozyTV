plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "app.cozytv.legacy"
    compileSdk = 36
    ndkVersion = "28.2.13676358"
    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    defaultConfig {
        applicationId = "app.cozytv.legacy"
        minSdk = 22
        ndk { abiFilters.add("arm64-v8a") }
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }
    externalNativeBuild {
        cmake {
            path = file("../../../../../packages/cozy_js_runtime/src/CMakeLists.txt")
            version = "3.22.1"
        }
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            proguardFiles("vlc.pro")
        }
    }
}

flutter { source = "../.." }

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    implementation("org.rustls:rustls-platform-verifier:0.2.0")
    implementation("androidx.webkit:webkit:1.14.0")
    implementation(files("libvlc-all-3.6.5.aar"))
}

repositories {
    maven {
        url = uri("https://raw.githubusercontent.com/rustls/rustls-platform-verifier/maven-archive/android-release-support/maven/")
        content { includeGroup("org.rustls") }
    }
}
