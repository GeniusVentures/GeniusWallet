# app_links logs the whole link with Log.d, and a geniuswallet://wc link
# carries a pairing symKey. Stripped from release, like every other debug log.
-assumenosideeffects class android.util.Log {
    public static int d(...);
}

# uniffi and JNA resolve classes by name via JNI/reflection, so R8 must not strip or rename them.
-keep class com.sun.jna.** { *; }
-keep class * implements com.sun.jna.** { *; }
-keep class uniffi.** { *; }
-dontwarn java.awt.**
