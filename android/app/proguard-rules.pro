# FlutterPlugin implementations, @androidx.annotation.Keep entry points,
# androidx.media3, and androidx.media Parcelables all ship consumer ProGuard
# rules that R8 applies automatically.

# Invoked reflectively by FlutterEngine's GeneratedPluginRegister.
-keep class io.flutter.plugins.GeneratedPluginRegistrant {
    public static void registerWith(io.flutter.embedding.engine.FlutterEngine);
}

# audio_service -> MainActivity.releaseMediaService reflects on AudioService
# (Class.forName, instance field, releaseWakeLock method).
-keep class com.ryanheise.audioservice.** { *; }

# Generic JNI native methods.
-keepclasseswithmembernames class * {
    native <methods>;
}

# Optional Media3 / Flutter Play Core split-install references.
-dontwarn androidx.media3.**
-dontwarn com.google.android.play.core.**
-dontwarn io.flutter.embedding.engine.deferredcomponents.**
