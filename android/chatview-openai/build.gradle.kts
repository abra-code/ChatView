// The transport for OpenAI-compatible servers: the Kotlin twin of the Swift ChatViewOpenAI product's `openai-sse`. It
// registers itself with ChatTransportRegistry under that name.
//
// A module of its own, as in Swift, so that only a host that wants it links it. It adds no library: the requests go
// through the system's HttpURLConnection.

plugins {
    // AGP 9.x ships built-in Kotlin support. No Compose plugin, as this module has no UI, and no serialization plugin, as
    // it declares no @Serializable types.
    alias(libs.plugins.android.library)
}

// Coordinate for consumption as a Gradle composite build, matching :chatview's.
group = "com.abracode"
version = "0.1.0"

android {
    namespace = "com.abracode.chatview.openai"
    compileSdk = 36

    defaultConfig {
        minSdk = 31
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        // Java 17, matching :chatview and the sibling libraries.
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    testOptions {
        unitTests.isReturnDefaultValues = false
    }

    // HttpURLConnection is one library on Android and another on the computer that runs the unit tests, so the tests of the
    // requests run on both.
    sourceSets {
        getByName("test").kotlin.directories += "src/sharedTest/kotlin"
        getByName("androidTest").kotlin.directories += "src/sharedTest/kotlin"
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(project(":chatview"))
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.kotlinx.serialization.json)

    testImplementation(libs.junit)

    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.test.runner)
}
