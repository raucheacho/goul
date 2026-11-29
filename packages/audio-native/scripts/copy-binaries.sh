#!/bin/sh
# Copie dans le paquet le cœur construit par ce dépôt (make -C core android ios),
# là où le module natif l'attend. La CI de publication fait la même chose à partir
# des archives de la version ; rien de tout ça n'est commité.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
dist=$(cd "$here/../../dist" && pwd)

test -f "$dist/android/arm64-v8a/libgoul-audio.so" || { echo "manque dist/android : make -C core android"; exit 1; }
test -d "$dist/ios/GoulAudioCore.xcframework" || { echo "manque dist/ios : make -C core ios"; exit 1; }

mkdir -p "$here/android/src/main/jniLibs/arm64-v8a"
cp "$dist/android/arm64-v8a/libgoul-audio.so" "$here/android/src/main/jniLibs/arm64-v8a/"
rm -rf "$here/ios/GoulAudioCore.xcframework"
cp -R "$dist/ios/GoulAudioCore.xcframework" "$here/ios/"
echo "binaires copiés dans packages/audio-native"
