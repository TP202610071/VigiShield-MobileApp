import java.io.FileInputStream
import java.util.Properties
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

// Notificaciones de Android por FCM. google-services.json no se versiona (el
// repo es público): sin él la app compila igual y simplemente no recibe push.
if (file("google-services.json").exists()) {
    apply(plugin = "com.google.gms.google-services")
}

// Release signing key (not versioned). Locally: android/key.properties;
// in CI it is written from the KEYSTORE_BASE64 / KEYSTORE_PASSWORD secrets.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "com.vigishield.app"
    compileSdk = 37
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    defaultConfig {
        applicationId = "com.vigishield.app"
        minSdk = 26 // Android 8.0+ (required by flutter_secure_storage v9)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties["keyAlias"] as String?
            keyPassword = keystoreProperties["keyPassword"] as String?
            storeFile = keystoreProperties["storeFile"]?.let { file(it) }
            storePassword = keystoreProperties["storePassword"] as String?
        }
    }

    // El release por defecto es el de tienda. Para un APK de validacion (OE4):
    // flutter build apk --release --dart-define=VIGISHIELD_VALIDATION=true
    //   --android-project-arg=validation=true
    // Build interno (grabadora de audio de pruebas):
    // flutter build apk --release --dart-define=VIGISHIELD_INTERNO=true --android-project-arg=interno=true
    if (project.findProperty("validation") != "true") {
        val manifiesto = if (project.findProperty("interno") == "true") "src/interno/AndroidManifest.xml"
            else "src/store/AndroidManifest.xml"
        sourceSets.getByName("release").manifest.srcFile(manifiesto)
    }

    buildTypes {
        release {
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_11
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
    // Solo para compilar RotacionCamara: la librería la trae flutter_webrtc
    // (misma versión), pero como dependencia interna no la expone a la app.
    compileOnly("io.github.webrtc-sdk:android:150.7871.01")
    // Solo Android: en iPhone las notificaciones van directo por APNs, sin Firebase.
    implementation(platform("com.google.firebase:firebase-bom:33.7.0"))
    implementation("com.google.firebase:firebase-messaging")
}

flutter {
    source = "../.."
}
