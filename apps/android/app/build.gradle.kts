plugins {
    id("com.android.application") version "8.9.2"
    id("org.jetbrains.kotlin.android") version "2.1.10"
    id("org.jetbrains.kotlin.plugin.compose") version "2.1.10"
}

android {
    namespace = "com.termrelay.android"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.termrelay.android"
        minSdk = 29
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    sourceSets["main"].assets.srcDir(layout.buildDirectory.dir("generated/terminalAssets"))
}

val xterm = rootProject.layout.projectDirectory.dir("../web/node_modules/@xterm/xterm")
val syncTerminalAssets by tasks.registering(Sync::class) {
    from(xterm) { include("lib/xterm.js", "css/xterm.css", "LICENSE") }
    into(layout.buildDirectory.dir("generated/terminalAssets/terminal"))
}
tasks.named("preBuild") {
    dependsOn(syncTerminalAssets)
    doFirst {
        check(xterm.file("lib/xterm.js").asFile.isFile && xterm.file("css/xterm.css").asFile.isFile) {
            "Missing bundled terminal assets; run pnpm install from the repository root."
        }
    }
}

kotlin {
    jvmToolchain(17)
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.02.00"))
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.datastore:datastore-preferences:1.1.3")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.crypto.tink:tink-android:1.15.0")
    implementation("io.github.webrtc-sdk:android:144.7559.15")
    testImplementation("junit:junit:4.13.2")
    androidTestImplementation(platform("androidx.compose:compose-bom:2025.02.00"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    androidTestImplementation("androidx.test:runner:1.6.2")
}
