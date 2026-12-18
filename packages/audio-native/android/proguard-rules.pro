# Le pont JNI (core/src/android.zig) appelle ces méthodes par leur nom complet,
# Java_expo_modules_goulaudio_GoulAudioNative_* : ni la classe ni ses méthodes
# natives ne doivent être renommées, quelles que soient les règles de l'app.
-keepclasseswithmembernames class expo.modules.goulaudio.GoulAudioNative {
    native <methods>;
}
