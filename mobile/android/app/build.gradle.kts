import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

val releaseStoreFile = keystoreProperties.getProperty("storeFile")
    ?: System.getenv("COMANDOS_KEYSTORE_PATH")
val releaseStorePassword = keystoreProperties.getProperty("storePassword")
    ?: System.getenv("COMANDOS_KEYSTORE_PASSWORD")
val releaseKeyAlias = keystoreProperties.getProperty("keyAlias")
    ?: System.getenv("COMANDOS_KEY_ALIAS")
val releaseKeyPassword = keystoreProperties.getProperty("keyPassword")
    ?: System.getenv("COMANDOS_KEY_PASSWORD")
val hasReleaseKeystore = !releaseStoreFile.isNullOrBlank()
    && !releaseStorePassword.isNullOrBlank()
    && !releaseKeyAlias.isNullOrBlank()
    && !releaseKeyPassword.isNullOrBlank()

android {
    namespace = "app.comandos.comandos_mobile"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "app.comandos.comandos_mobile"
        minSdk = 26
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Only Spanish (the app's language) and English resources from libraries.
    androidResources {
        localeFilters += listOf("es", "en")
    }

    packaging {
        resources {
            // Library version stamps and the coroutines debug agent: unused at runtime.
            excludes += listOf("META-INF/*.version", "DebugProbesKt.bin")
        }
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = file(releaseStoreFile!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            // Uses real upload keystore when `android/key.properties` or
            // `COMANDOS_KEYSTORE_*` env vars are provided; falls back to the
            // local debug keystore only for personal local sideload builds.
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

dependencies {
    // QR decoding for the pairing scanner (ScanActivity). R8 keeps only the QR reader.
    implementation("com.google.zxing:core:3.5.3")
    // Real VoIP call registration with Android Telecom so car Bluetooth HFP
    // displays "ComandOS · <sesión>" instead of "10000000000" and routes mic cleanly.
    implementation("androidx.core:core-telecom:1.1.0")
    // Android Auto media browser service: honored by Android Auto's "Unknown
    // sources" for sideloaded APKs so ComandOS appears in the truck launcher.
    implementation("androidx.media:media:1.7.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    // Plain JVM tests of pure Kotlin pieces.
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}
