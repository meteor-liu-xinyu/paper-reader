import java.io.File
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 签名配置：本地签名脚本放在仓库外的 keystore 目录（不入库）。
//
// 工具会把本次构建的签名参数写进 `android/signing.properties`（git 忽略，
// 构建结束立即删除），密码由 Windows 凭据管理器提供；CI 则继续用
// `RELEASE_*` 环境变量。默认**不读取宿主机常驻环境变量**，也不再硬编码
// 任何机器上的 keystore 绝对路径。
//
// 显式要求签名（`PAPER_READER_REQUIRE_SIGNING=1`）时，配置缺失直接失败，
// 不再静默回退 debug 签名——避免产出"看起来是 release、实际 debug 签名"的包。
val signingPropsPath =
    System.getenv("PAPER_READER_SIGNING_PROPS")?.takeIf { it.isNotBlank() }
val signingPropsFile: File? = when {
    // 本地优先用 android/signing.properties（工具生成的临时文件）：
    // 它每次构建都会被重新读取，不受 Gradle daemon 缓存环境变量的影响。
    rootProject.file("signing.properties").exists() -> rootProject.file("signing.properties")
    !signingPropsPath.isNullOrBlank() -> File(signingPropsPath)
    else -> null
}
val signingProps = Properties().apply {
    if (signingPropsFile != null && signingPropsFile.exists()) {
        signingPropsFile.inputStream().use { load(it) }
    }
}
val requireReleaseSigning = System.getenv("PAPER_READER_REQUIRE_SIGNING") == "1"

fun signingValue(envName: String, propName: String): String? =
    signingProps.getProperty(propName)?.takeIf { it.isNotBlank() }
        ?: System.getenv(envName)?.takeIf { it.isNotBlank() }

val releaseStoreFile = signingValue("RELEASE_STORE_FILE", "storeFile")
val releaseStorePassword = signingValue("RELEASE_STORE_PASSWORD", "storePassword")
val releaseKeyAlias = signingValue("RELEASE_KEY_ALIAS", "keyAlias")
val releaseKeyPassword = signingValue("RELEASE_KEY_PASSWORD", "keyPassword")

// properties 里允许写相对路径：相对于 properties 文件所在目录解析。
val releaseKeystore: File? = releaseStoreFile?.let {
    val candidate = File(it)
    when {
        candidate.isAbsolute -> candidate
        signingPropsFile != null -> signingPropsFile.parentFile.resolve(it)
        else -> candidate
    }
}

val missingSigning = buildList {
    if (releaseStoreFile == null) add("storeFile")
    if (releaseStorePassword == null) add("storePassword")
    if (releaseKeyAlias == null) add("keyAlias")
    if (releaseKeyPassword == null) add("keyPassword")
}
val hasReleaseSigning =
    missingSigning.isEmpty() && releaseKeystore?.exists() == true

if (requireReleaseSigning && !hasReleaseSigning) {
    val reason = when {
        missingSigning.isNotEmpty() -> "缺少 ${missingSigning.joinToString("、")}"
        else -> "keystore 文件不存在：$releaseStoreFile"
    }
    throw GradleException(
        "release 签名配置不完整（$reason）。\n" +
            "本地构建请用 keystore 目录下的签名脚本（密码存 Windows 凭据管理器），" +
            "或提供 android/signing.properties / RELEASE_* 环境变量。"
    )
}

android {
    namespace = "com.example.paper_reader"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.paper_reader"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = releaseKeystore
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                // 无凭证环境（如助教机器）仍可构建
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    packaging {
        jniLibs {
            // AGP 的 StripDebugSymbolsTask 处理 Flutter 的 libdartjni.so 时会挂死
            // （llvm-strip 进程 CPU 归零、永不返回），而它本身没有可剥离的调试符号，
            // 体积影响约 245 KB。直接保留，避免 release 构建卡住。
            keepDebugSymbols += "**/libdartjni.so"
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
