# UniFFI registers named Kotlin methods and JNA reads nested callback
# signatures, native types, structure fields and annotations reflectively.
# Keep the complete bridge including synthetic and companion classes.
-keep class local.nearview.core.** { *; }
-keep interface local.nearview.core.** { *; }
-keep class com.sun.jna.** { *; }
-keep interface com.sun.jna.** { *; }
-keepattributes Signature,InnerClasses,EnclosingMethod,*Annotation*
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}

# JNA also bundles desktop window helpers. Android never calls Native.AWT.
# Exempt only their four absent desktop types. All bridge warnings stay fatal.
-dontwarn java.awt.Component
-dontwarn java.awt.GraphicsEnvironment
-dontwarn java.awt.HeadlessException
-dontwarn java.awt.Window
