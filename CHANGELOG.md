# Journal des changements

## 1.1.0

Nouveau paquet **`@raucheacho/goul-audio-native`** (`packages/audio-native`) :
le moteur talkie natif d'Expo (Kotlin, Swift) que Goul et Livro copiaient
chacun dans `modules/goul-audio`. Il embarque le cœur de la même version ; plus
de fichier `goul-audio.lock` ni de script de téléchargement dans les apps.

Le moteur est celui de Livro au 2026-11-28 :

- le mode appel est toujours rendu (`MODE_NORMAL`) à l'arrêt et pendant
  l'appel d'une autre app, au lieu de « remettre le mode d'avant » ;
- pause pendant l'appel d'une autre app, reprise seule (`onAudioState`,
  `ERR_AUDIO_BUSY`) ;
- mode « musique pendant le talkie » (`setMusicMode`, `prepare`) : la sortie
  n'est tenue que pendant un échange ;
- le bip part dès que le canal d'appel du casque est prêt, au volume maximum.

Le cœur ne change pas. Phono garde son propre moteur d'appel (écouteur,
CallKit) : l'usage diffère trop.

## 1.0.1

Documentation publique en anglais (page npm, README du dépôt, notes de
version), comme konet. Aucun changement de code.

## 1.0.0

Première version publiée depuis ce dépôt. Le cœur est celui que Goul, Livro et
Phono embarquaient chacun en copie (`0.1.0`), sans changement de comportement :

- les trames émises et le son joué sont identiques au bit près à ceux du
  binaire `0.1.0` (`core/js/compat.test.mjs`) ;
- porté sur Zig 0.17.1 (`@cImport` remplacé par une traduction dans le build) ;
- les binaires ne sont plus commités chez les apps : la CI les construit et les
  publie à chaque version.
