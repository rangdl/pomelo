allprojects {
    repositories {
        // 国内镜像优先（maven.google.com 在当前网络不可达）
        maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// audiotags 1.4.5 的 android/build.gradle 写死 compileSdkVersion 31，而它的
// AndroidX 依赖（fragment 1.7.1 等）要求 compileSdk ≥ 34，CI 上
// :audiotags:checkReleaseAarMetadata 会直接失败。在宿主工程统一抬到与 app
// 一致的 36，不改第三方包本身（升级 audiotags 后若上游已修复可删掉这段）。
// 用 afterEvaluate 保证覆盖发生在插件自己的 android {} 块之后。
subprojects {
    if (name == "audiotags") {
        afterEvaluate {
            val androidExt = extensions.findByName("android") ?: return@afterEvaluate
            // 根脚本不直接依赖 AGP 类型，用反射调用 compileSdk 的 setter。
            val setter = androidExt.javaClass.methods.firstOrNull {
                it.name == "setCompileSdk" && it.parameterCount == 1
            }
            if (setter != null) {
                setter.isAccessible = true
                setter.invoke(androidExt, 36)
            } else {
                androidExt.javaClass.methods.firstOrNull {
                    it.name == "compileSdkVersion" &&
                        it.parameterCount == 1 &&
                        it.parameterTypes[0] == Int::class.javaPrimitiveType
                }?.apply {
                    isAccessible = true
                    invoke(androidExt, 36)
                }
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
