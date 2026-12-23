import java.net.URI
import java.security.MessageDigest

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

android {
    namespace = "com.yapdictate.android"
    compileSdk {
        version = release(37) {
            minorApiLevel = 2
        }
    }

    defaultConfig {
        applicationId = "com.yapdictate.android"
        minSdk = 29
        targetSdk = 37
        versionCode = 1
        versionName = "0.1.81"

        ndk {
            // Pixel-only for now; keeps the on-device speaker model's native libs small.
            abiFilters += "arm64-v8a"
        }
    }

    androidResources {
        noCompress += "onnx"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }
}

kotlin {
    jvmToolchain(17)
}

/** Fetches a file that is too big for git, once, and refuses anything but the exact bytes expected. */
abstract class FetchFile : DefaultTask() {
    @get:Input abstract val url: Property<String>
    @get:Input abstract val sha256: Property<String>
    @get:OutputFile abstract val file: RegularFileProperty

    @TaskAction
    fun fetch() {
        val target = file.get().asFile
        if (target.exists() && digest(target) == sha256.get()) return
        target.parentFile.mkdirs()
        val part = File(target.parentFile, target.name + ".part")
        logger.lifecycle("Downloading ${target.name}")
        URI(url.get()).toURL().openStream().use { input -> part.outputStream().use { input.copyTo(it) } }
        val got = digest(part)
        if (got != sha256.get()) {
            part.delete()
            throw GradleException("${target.name} doesn't match its checksum (got $got)")
        }
        target.delete()
        check(part.renameTo(target)) { "Couldn't save ${target.name}" }
    }

    private fun digest(f: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        f.inputStream().use { input ->
            val buffer = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                md.update(buffer, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }
}

val sherpaReleases = "https://github.com/k2-fsa/sherpa-onnx/releases/download"
val fetchSherpa = tasks.register<FetchFile>("fetchSherpa") {
    url = "$sherpaReleases/v2.0.4/sherpa-onnx-static-link-onnxruntime-2.0.4.aar"
    sha256 = "0a8a733aeec4da28f0a22375606ee1c7d8b9c7125babd707a9a0d4e3a3975087"
    file = layout.projectDirectory.file("libs/sherpa-onnx-static-link-onnxruntime-2.0.4.aar")
}
val fetchSpeakerModel = tasks.register<FetchFile>("fetchSpeakerModel") {
    // "recongition" is how the release is spelled.
    url = "$sherpaReleases/speaker-recongition-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"
    sha256 = "98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5"
    file = layout.projectDirectory.file("src/main/assets/models/campplus_en_voxceleb_16k.onnx")
}
tasks.named("preBuild") { dependsOn(fetchSherpa, fetchSpeakerModel) }

/** Puts the repository's own NOTICE and LICENSE in the app, where Settings → About & Licenses shows them. */
abstract class CopyNotices : DefaultTask() {
    @get:InputFiles @get:PathSensitive(PathSensitivity.NAME_ONLY) abstract val notices: ConfigurableFileCollection
    @get:OutputDirectory abstract val assets: DirectoryProperty

    @TaskAction
    fun copy() {
        val licenses = assets.get().dir("licenses").asFile.apply { mkdirs() }
        notices.forEach { it.copyTo(File(licenses, it.name), overwrite = true) }
    }
}
androidComponents {
    onVariants { variant ->
        val copy = tasks.register<CopyNotices>("copy${variant.name.replaceFirstChar { it.uppercase() }}Notices") {
            notices.from(rootDir.resolve("../NOTICE"), rootDir.resolve("../LICENSE"))
        }
        variant.sources.assets?.addGeneratedSourceDirectory(copy, CopyNotices::assets)
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2026.12.00")
    implementation(composeBom)

    implementation("androidx.core:core-ktx:1.19.1")
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.1")
    implementation("androidx.lifecycle:lifecycle-service:2.11.1")

    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.animation:animation")
    implementation("androidx.compose.material3:material3:1.5.0")
    implementation("androidx.compose.material:material-icons-extended:1.7.8")
    implementation("androidx.graphics:graphics-shapes:1.1.0")

    implementation("androidx.glance:glance-appwidget:1.2.0")
    implementation("androidx.glance:glance-material3:1.2.0")

    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-guava:1.11.0")

    // On-device speaker recognition (sherpa-onnx + CAM++)
    implementation(files(fetchSherpa.flatMap { it.file }))

    // Shared meetings: finds and securely links a second phone
    implementation("com.google.android.gms:play-services-nearby:19.5.1")

    // Gemini Nano on-device via ML Kit GenAI (AICore)
    implementation("com.google.mlkit:genai-prompt:1.0.0")
    implementation("com.google.mlkit:genai-proofreading:1.0.0-beta1")
    implementation("com.google.mlkit:genai-rewriting:1.0.0-beta1")
    implementation("com.google.mlkit:genai-summarization:1.0.0-beta1")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.13.0")

    testImplementation("junit:junit:4.13.2")
}
