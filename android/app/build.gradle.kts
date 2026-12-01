plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.androidbridge"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.androidbridge"
        // Spec: minimum Android 8.0 (API 26).
        minSdk = 26
        // Spec: latest stable target.
        targetSdk = 35
        versionCode = 1
        versionName = "1.0.0"
    }

    buildTypes {
        release {
            // No shrink step: the app ships without reflection-based frameworks,
            // so R8 keeping rules would only add risk.
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    packaging {
        resources.excludes += "/META-INF/{AL2.0,LGPL2.1}"
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

dependencies {
    // --- Tech stack: exactly these four, nothing else. ---
    implementation("org.java-websocket:Java-WebSocket:1.5.4")   // WebSocket server on port 8765
    implementation("com.google.code.gson:gson:2.10.1")          // JSON packet encode/decode
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.7.3") // async work
    implementation("io.getstream:stream-webrtc-android:1.1.0") // WebRTC data channel (P2P lane)
}
