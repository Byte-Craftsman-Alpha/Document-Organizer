# Keep Vaulty app classes and reflection entry points
-keep class app.vaulty.vaulty.** { *; }

# Keep Flutter embedding & plugin registrants
-keep class io.flutter.** { *; }
-keep class androidx.lifecycle.** { *; }

# Keep Google Sign-In & Play Services / Credentials
-keep class com.google.android.gms.** { *; }
-keep class androidx.credentials.** { *; }
-dontwarn com.google.android.gms.**
-dontwarn androidx.credentials.**

# Keep WorkManager & BroadcastReceivers
-keep class * extends androidx.work.Worker
-keep class * extends androidx.work.CoroutineWorker
-keep class * extends android.content.BroadcastReceiver

# Keep flutter_local_notifications / Gson
-keep class com.dexterous.** { *; }
-keepattributes *Annotation*
-keepattributes Signature
-keep class com.google.gson.** { *; }
-dontwarn java.lang.invoke.StringConcatFactory

# Flutter embedding optional Play Core deferred components
-dontwarn com.google.android.play.core.splitcompat.**
-dontwarn com.google.android.play.core.splitinstall.**
-dontwarn com.google.android.play.core.tasks.**
