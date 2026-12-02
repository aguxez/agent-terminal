import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.aguxez.agent_terminal"
    // flutter_local_notifications 23 needs 37; Flutter's default lags it.
    compileSdk = 37
    ndkVersion = "28.2.13676358"

    compileOptions {
        // flutter_local_notifications needs core library desugaring.
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.redil.mobile"
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Release lint crashes inside camera_android_camerax's sources (a lint
    // JavaDocParser NoSuchMethodError), so it would fail every APK build.
    lint {
        checkReleaseBuilds = false
    }

    buildTypes {
        release {
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    // sherpa-onnx's native libraries (voice input) took the APK to 110 MB
    // stored uncompressed, past Telegram's 50 MB cap for bot uploads;
    // compressed, they are unpacked once at install instead.
    packaging {
        jniLibs {
            useLegacyPackaging = true
            // Plugin AARs ship armeabi-v7a and x86_64 libraries that --target-platform
            // and abiFilters leave in; AT_ABIS (CI sets it) keeps the APK to the ABIs built.
            System.getenv("AT_ABIS")?.split(" ")?.filter { it.isNotEmpty() }?.let { keep ->
                listOf("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
                    .filter { it !in keep }
                    .forEach { excludes += "lib/$it/**" }
            }
        }
    }
}

dependencies {
    // VoiceService keeps its route choice and playback accounting in plain
    // functions so they can be tested on the JVM, without a phone.
    testImplementation("junit:junit:4.13.2")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
}

flutter {
    source = "../.."
}

// A release APK without all four Firebase defines has no push token and
// registers for nothing (app/lib/notify/fcm.dart), and nothing in the APK says
// so. Release packaging refuses to start without them; an offline test build
// opts out with --dart-define=REDIL_ALLOW_NO_FIREBASE=true. Debug and profile
// builds are not checked.
val firebaseDefines = listOf(
    "FIREBASE_API_KEY",
    "FIREBASE_APP_ID",
    "FIREBASE_SENDER_ID",
    "FIREBASE_PROJECT_ID",
)
val optOutDefine = "REDIL_ALLOW_NO_FIREBASE"

// Flutter hands --dart-define values to Gradle as comma-separated base64 KEY=VALUE
// pairs in the `dart-defines` property; a repeated key keeps its last value.
val dartDefines: Map<String, String> =
    (project.findProperty("dart-defines") as String?)
        ?.split(",")
        ?.filter { it.isNotEmpty() }
        ?.map { String(Base64.getDecoder().decode(it), Charsets.UTF_8) }
        ?.associate { it.substringBefore("=") to it.substringAfter("=", "") }
        ?: emptyMap()

val checkReleaseFirebase = tasks.register("checkReleaseFirebase") {
    val defines = dartDefines
    doLast {
        if (defines[optOutDefine] == "true") return@doLast
        val missing = firebaseDefines.filter { defines[it].isNullOrEmpty() }
        if (missing.isNotEmpty()) {
            throw GradleException(
                "Release build without Firebase: missing ${missing.joinToString(", ")}. " +
                    "Pass all of ${firebaseDefines.joinToString(" ")} as --dart-define, " +
                    "or --dart-define=$optOutDefine=true for an offline test build " +
                    "that will never receive push notes.",
            )
        }
    }
}

tasks.matching { it.name == "preReleaseBuild" }.configureEach {
    dependsOn(checkReleaseFirebase)
}
