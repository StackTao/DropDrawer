import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val releaseSigning = listOf(
    "DROPDRAWER_ANDROID_KEYSTORE",
    "DROPDRAWER_ANDROID_STORE_PASSWORD",
    "DROPDRAWER_ANDROID_KEY_ALIAS",
    "DROPDRAWER_ANDROID_KEY_PASSWORD",
).map(System::getenv)
val hasReleaseSigning = releaseSigning.all { !it.isNullOrBlank() }
require(hasReleaseSigning || releaseSigning.all { it.isNullOrBlank() }) {
    "Configure all four DropDrawer Android signing variables together."
}

// Flutter passes the same base64-encoded defines to Gradle and Dart.
val dartDefines = providers.gradleProperty("dart-defines").orNull.orEmpty()
    .split(",").filter(String::isNotEmpty)
    .map { Base64.getDecoder().decode(it).toString(Charsets.UTF_8) }
require(hasReleaseSigning || dartDefines.none {
    it.startsWith("DROPDRAWER_RELEASE_TAG=") && it.substringAfter('=').isNotBlank()
}) {
    "Tagged Android builds require the DropDrawer distribution signing key."
}
val distributionChannel = dartDefines
    .lastOrNull { it.startsWith("DROPDRAWER_CHANNEL=") }
    ?.substringAfter('=') ?: "direct"
val directInstall = distributionChannel == "direct"

android {
    buildFeatures { buildConfig = true }
    if (directInstall) {
        sourceSets.getByName("release").manifest.srcFile("src/direct/AndroidManifest.xml")
    }

    namespace = "com.dropdrawer.dropdrawer_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.dropdrawer.dropdrawer_app"
        minSdk = maxOf(flutter.minSdkVersion, 24)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        buildConfigField("boolean", "DIRECT_INSTALL", directInstall.toString())

        // Flutter's non-split filters include x86_64 even for ARM-only builds.
        // An ABI with only plugin libraries can be selected ahead of a usable one.
        val targets = providers.gradleProperty("target-platform").orNull?.split(",")
        if (targets != null && "android-x64" !in targets) {
            ndk.abiFilters.remove("x86_64")
        }
    }

    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }

    if (hasReleaseSigning) {
        signingConfigs.create("distribution") {
            storeFile = file(releaseSigning[0]!!)
            storePassword = releaseSigning[1]
            keyAlias = releaseSigning[2]
            keyPassword = releaseSigning[3]
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (hasReleaseSigning) "distribution" else "debug")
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

dependencies {
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
    // Push notifications. Firebase is initialized at runtime with the options the
    // server provides, so no google-services.json or Gradle plugin is needed.
    implementation("com.google.firebase:firebase-messaging:24.1.0")
}
