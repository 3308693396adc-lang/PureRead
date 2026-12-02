# PureRead Android R8 / ProGuard rules
# Keep Flutter engine, app channels, and native/JNI plugin entry points intact.

-keep class app.pureread.pureread.** { *; }
-keep class io.flutter.** { *; }
-keep class com.github.dart_lang.** { *; }
-keep class com.llfbandit.record.** { *; }
-keep class com.mr.flutter.plugin.filepicker.** { *; }
-keep class eu.simonbinder.sqlite3_flutter_libs.** { *; }
-keep class jp.espresso3389.pdfrx.** { *; }
-keep class com.k2fsa.sherpa.onnx.** { *; }

-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod
-keepclasseswithmembernames class * {
    native <methods>;
}

-dontwarn io.flutter.embedding.**
-dontwarn com.google.errorprone.annotations.**
-dontwarn javax.annotation.**
-dontwarn org.codehaus.mojo.animal_sniffer.**
