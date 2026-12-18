# Runbooks

Quand quelque chose casse : le symptôme, la cause, le geste.

## Construire

### « Zig 0.17.1 attendu, trouvé … »

Un autre Zig passe devant sur le `PATH`. `brew unlink zig@<ancienne>` ou
`ZIG=/chemin/vers/zig make -C core …`. La version est exacte, pas « au moins » :
les binaires doivent être reproductibles à l'octet près.

### « Le SDK android est introuvable »

Le NDK n'est pas trouvé. `ANDROID_NDK=~/Library/Android/sdk/ndk/28.2.13676358 make -C core android`.

### Erreurs de cible avec le NDK 30

Le NDK 30 refuse les triplets Android sans version que Zig produit. Installer et
utiliser le **28.2** (`sdkmanager "ndk;28.2.13676358"`).

### `ld: 64-bit mach-o member 'libgoul-audio_zcu.o' not 8-byte aligned`

L'XCFramework a été assemblé à la main. Toujours `make -C core ios`
(`tools/make-xcframework.sh` repaquette avec le `libtool` de Xcode).

### CocoaPods refuse `GoulAudioCore.xcframework`

« slices have different names » : les deux tranches doivent porter le même nom
de binaire (`goul-audio`). Reconstruire avec le script.

## Dans une app

### `UnsatisfiedLinkError: libgoul-audio.so`

1. Le paquet natif installé n'a pas son cœur : version publiée cassée (la
   publication le refuse pourtant, `check-package.sh`) ou paquet local sans
   `copy-binaries.sh`. Vérifier :
   `ls node_modules/@raucheacho/goul-audio-native/android/src/main/jniLibs/arm64-v8a/`.
2. Émulateur Intel (x86_64) : seul `arm64-v8a` est livré. Prendre un téléphone
   ou un émulateur arm64.
3. Build de release : une règle ProGuard de l'app a renommé `GoulAudioNative`
   (celle du paquet doit le garder ; vérifier qu'elle est appliquée).

### `ERR_ENGINE_RESERVED`

Le moteur est tenu par le code natif de l'app (un appel Phono en cours). Ce n'est
pas une panne : attendre la fin de l'appel. Si l'appel est fini et l'erreur
reste, le code natif de l'app n'a pas remis `reserved = false`.

### `ERR_AUDIO_BUSY`

On a voulu émettre pendant l'appel d'une autre app (téléphone, WhatsApp…). Le
moteur reprend seul à la fin de l'appel (`onAudioState(false)`). Si ça reste
bloqué sans appel : `adb shell dumpsys audio`, chercher un enregistrement
`VOICE_COMMUNICATION` d'une autre app.

### Un vocal ou une voix trop faible, ou muette

- **Appareil sans AGC** (`AutomaticGainControl.isAvailable()` faux, ex. Samsung
  SCV43) : sans sortie ouverte le moteur prend le micro brut et son gain logiciel.
  Si c'est encore faible, regarder `SoftGain.kt` (cible, plafond, seuil).
- Avec une sortie ouverte, c'est la voie « appel » du système ; son niveau dépend
  de l'appareil.
- Mesurer plutôt que deviner : [TESTING.md §3](TESTING.md#3-le-test-de-bout-en-bout-sur-un-vrai-téléphone).

### Un enregistrement vide avec un casque Bluetooth

Le micro du casque n'existe qu'en SCO, ouvert avec la sortie. Sans sortie, le
moteur demande le micro du téléphone ; si l'enregistrement reste vide, vérifier
dans `adb logcat | grep GoulAudio` que le micro intégré a bien été choisi.

### La voix ne sort pas dans le casque

- Bluetooth sur Android 12+ : l'app doit déclarer et obtenir `BLUETOOTH_CONNECT`
  (`requestBluetoothRouting()`), sinon la sélection échoue en silence et le son
  part au haut-parleur.
- `adb shell dumpsys audio | grep -A2 "Active communication device"` dit où va
  la voix.
- iOS, talkie en mode musique : c'est voulu, le casque reste sur son canal
  musique (`setBluetoothCallChannel(false)`).

### Le début d'un son est coupé (bip, vocal) avec un casque Bluetooth

Le canal d'appel du casque s'établit en ~1 s. Attendre `awaitOutputReady()` avant
de jouer.

### La musique d'un casque s'arrête pendant tout le talkie

C'est le comportement par défaut (la route d'appel est tenue toute la session).
Le mode musique (`setMusicMode(true)` du talkie, ou `setReleaseWhenIdle(ms)`) ne
la tient que pendant les échanges.

### La voix hachée sur iPhone

Le rendu doit garder le reste d'une trame entre deux appels (tampon d'E/S de 512
ou 1024 échantillons). Voir `AudioEngine.swift`, réservoir de lecture.

### Navigateur : `{ type: "error", message }` au démarrage des worklets

- `AudioContext` pas à 48 kHz : `new AudioContext({ sampleRate: 48000 })`.
- `goul-audio.wasm` ou `goul-ptt-worklets.js` non servis (404) : l'app doit les
  copier de `node_modules/@raucheacho/goul-audio-web/assets/` vers son dossier
  public avant `dev` et `build`.

### Beaucoup de `underruns`, `droppedLate` ou `concealed`

Lire le tableau des compteurs : [COEUR.md §3](COEUR.md#compteurs).

### `ERR_MEMORY` (-4)

Un tas fixe du cœur est trop petit pour ce qu'on y ouvre (voir
[COEUR.md §6](COEUR.md#les-tas-fixes)). Un `ERR_MEMORY` après de nombreuses
ouvertures serait une fuite : écrire un test qui ouvre et ferme en boucle.

## La publication échoue

```bash
gh run list --workflow release.yml --limit 3
gh run view <id> --log-failed
```

| Symptôme | Cause | Geste |
|---|---|---|
| Les jobs ne démarrent pas (« recent account payments have failed or your spending limit needs to be increased ») | Facturation GitHub | Régler la facturation sur github.com, puis relancer : `gh run rerun <id>` |
| `npm publish` : 401 / 403 | `NPM_TOKEN` expiré ou sans droit | Nouveau jeton « Automation » sur npmjs.com, puis `gh secret set NPM_TOKEN` |
| `npm publish` : « cannot publish over the previously published version » | La version existe déjà | Monter la version et poser une nouvelle étiquette (une version npm ne se republie pas) |
| `paquet complet` absent, « libgoul-audio.so absent » | Un job binaire a échoué | Regarder le job Android ou iOS |
| Le talkie publié pointe vers une mauvaise version du natif | — | Le workflow pose `^X.Y.Z` lui-même ; vérifier `npm view @raucheacho/goul-talkie peerDependencies` |

Une étiquette posée sur le mauvais commit : la supprimer (`git push --delete origin vX.Y.Z`,
`git tag -d vX.Y.Z`) **seulement si rien n'a été publié**, sinon passer à la
version suivante.
