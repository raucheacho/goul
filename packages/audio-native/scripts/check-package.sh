#!/bin/sh
# Refuse de publier un paquet sans son cœur : une app compilerait, puis
# planterait au premier chargement de la bibliothèque.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
test -s "$here/android/src/main/jniLibs/arm64-v8a/libgoul-audio.so" || { echo "libgoul-audio.so absent"; exit 1; }
test -f "$here/ios/GoulAudioCore.xcframework/Info.plist" || { echo "GoulAudioCore.xcframework absent"; exit 1; }
echo "paquet complet"
