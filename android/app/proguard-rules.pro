## Gson rules required by flutter_local_notifications scheduled reminders.
# Gson uses generic type information stored in class files. R8 removes it by
# default, which can make TypeToken fail with "Missing type parameter".
-keepattributes Signature
-keepattributes *Annotation*

-dontwarn sun.misc.**

-keep class * extends com.google.gson.TypeAdapter
-keep class * implements com.google.gson.TypeAdapterFactory
-keep class * implements com.google.gson.JsonSerializer
-keep class * implements com.google.gson.JsonDeserializer

-keepclassmembers,allowobfuscation class * {
  @com.google.gson.annotations.SerializedName <fields>;
}

-keep,allowobfuscation,allowshrinking class com.google.gson.reflect.TypeToken
-keep,allowobfuscation,allowshrinking class * extends com.google.gson.reflect.TypeToken

# flutter_local_notifications 通过 Gson 反序列化已调度的提醒，类名与字段名必须保留。
-keep class com.dexterous.** { *; }
