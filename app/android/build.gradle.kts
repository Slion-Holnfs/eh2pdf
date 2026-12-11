allprojects {
    repositories {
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

// The upstream QuickJS plugin pins an older build toolchain. Use the app's
// AGP, Kotlin and NDK for its native library as well.
project(":flutter_qjs") {
    buildscript.configurations.matching { it.name == "classpath" }.configureEach {
        resolutionStrategy.eachDependency {
            if (requested.group == "com.android.tools.build" && requested.name == "gradle") useVersion("9.3.3")
            if (requested.group == "org.jetbrains.kotlin" && requested.name == "kotlin-gradle-plugin") useVersion("2.4.21")
        }
    }
    plugins.withId("com.android.library") {
        extensions.getByType<com.android.build.api.variant.LibraryAndroidComponentsExtension>().finalizeDsl {
            val app = project(":app").extensions.getByType<com.android.build.api.dsl.ApplicationExtension>()
            it.compileSdk = app.compileSdk
            it.ndkVersion = app.ndkVersion
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
