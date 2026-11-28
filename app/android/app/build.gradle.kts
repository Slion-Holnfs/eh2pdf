import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val releasePropertiesFile = rootProject.file(
    providers.environmentVariable("EH2PDF_ANDROID_KEY_PROPERTIES").orElse("key.properties").get()
)
val releaseProperties = Properties()
val releaseRequested = gradle.startParameter.taskNames.any {
    it.contains("release", ignoreCase = true)
}
if (releasePropertiesFile.exists()) {
    FileInputStream(releasePropertiesFile).use { releaseProperties.load(it) }
}
val signingStore = providers.environmentVariable("EH2PDF_ANDROID_KEYSTORE").orNull?.takeIf { it.isNotBlank() }
    ?.let { file(it) }
    ?: releaseProperties.getProperty("storeFile")?.takeIf { it.isNotBlank() }
        ?.let { releasePropertiesFile.parentFile.resolve("app").resolve(it) }
val signingAlias = providers.environmentVariable("EH2PDF_ANDROID_KEY_ALIAS").orNull
    ?: releaseProperties.getProperty("keyAlias")
val signingStorePassword = providers.environmentVariable("EH2PDF_ANDROID_STORE_PASSWORD").orNull
    ?: releaseProperties.getProperty("storePassword")
val signingKeyPassword = providers.environmentVariable("EH2PDF_ANDROID_KEY_PASSWORD").orNull
    ?: releaseProperties.getProperty("keyPassword")
val releaseSigningReady = signingStore != null && listOf(signingAlias, signingStorePassword, signingKeyPassword)
    .all { !it.isNullOrBlank() }

android {
    namespace = "org.slion.eh2pdf"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // flutter_local_notifications 10+ 要求 core library desugaring
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "org.slion.eh2pdf"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (releaseSigningReady) {
            create("release") {
                keyAlias = signingAlias
                keyPassword = signingKeyPassword
                storeFile = requireNotNull(signingStore)
                storePassword = signingStorePassword
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        release {
            if (releaseSigningReady) {
                signingConfig = signingConfigs.getByName("release")
            } else if (releaseRequested) {
                throw GradleException(
                    "Release signing requires a keystore, alias and passwords from EH2PDF_ANDROID_* or app/android/key.properties."
                )
            }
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

// Only the desktop browser-cookie importer opens SQLite. Android uses WebView's
// CookieManager, so it does not need the native library from sqlite3_flutter_libs.
configurations.configureEach {
    exclude(group = "eu.simonbinder", module = "sqlite3-native-library")
}

dependencies {
    implementation("androidx.webkit:webkit:1.15.0")
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
