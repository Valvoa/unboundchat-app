# Flutter specific rules
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
# Optional Play delivery hooks reference an SDK absent from FOSS. Let R8 drop
# those unused roots there; proguard-play.pro retains the original Play roots.
-keep class !io.flutter.embedding.android.FlutterPlayStoreSplitApplication,!io.flutter.embedding.engine.deferredcomponents.**,io.flutter.** { *; }
# Preserve the SDK-free embedding contract and its public JNI-facing types.
-keep interface io.flutter.embedding.engine.deferredcomponents.DeferredComponentManager { *; }
-keep class io.flutter.plugins.** { *; }

# Keep Dart classes used via platform channels
-keepattributes *Annotation*
-keepattributes SourceFile,LineNumberTable

# Prevent stripping of native methods
-keepclasseswithmembernames class * {
    native <methods>;
}

# Keep serialization classes
-keepclassmembers class * implements java.io.Serializable {
    static final long serialVersionUID;
    private static final java.io.ObjectStreamField[] serialPersistentFields;
    private void writeObject(java.io.ObjectOutputStream);
    private void readObject(java.io.ObjectInputStream);
    java.lang.Object writeReplace();
    java.lang.Object readResolve();
}

# SQLite/Drift rules
-keep class org.sqlite.** { *; }
-keep class org.sqlite.database.** { *; }

# Gson (if used by any dependencies)
-keepattributes Signature
-keepattributes *Annotation*
-keep class sun.misc.Unsafe { *; }
-keep class com.google.gson.stream.** { *; }

# OkHttp/Dio rules
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn javax.annotation.**
-keepnames class okhttp3.internal.publicsuffix.PublicSuffixDatabase

# Crypto
-keep class javax.crypto.** { *; }

# Prevent R8 from removing flutter_secure_storage classes
-keep class com.it_nomads.fluttersecurestorage.** { *; }

# Audio session
-keep class com.ryanheise.** { *; }

# Google Play Core (deferred components)
-dontwarn com.google.android.play.core.splitcompat.SplitCompatApplication
-dontwarn com.google.android.play.core.splitinstall.**
-dontwarn com.google.android.play.core.tasks.**

# Google Sign-In
-keep class com.google.android.gms.** { *; }
-keep class com.google.android.gms.auth.** { *; }
-keep class com.google.android.gms.common.** { *; }
-keep class com.google.api.client.** { *; }
-dontwarn com.google.android.gms.**

# Google APIs
-keep class com.google.api.services.drive.** { *; }
-keepclassmembers class * {
    @com.google.api.client.util.Key <fields>;
}
