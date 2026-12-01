# AndroidBridge — R8 keep rules.
# Gson uses reflection over the packet data classes, so their field names must survive.
-keepclassmembers class com.androidbridge.shared.** { *; }
-keep class com.androidbridge.shared.** { *; }
