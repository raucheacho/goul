# Guide du développeur

Les gestes du quotidien, étape par étape. Chaque étape renvoie au document qui
l'explique : ce guide ne répète rien. Quand quelque chose casse, voir
[RUNBOOKS.md](RUNBOOKS.md).

## 1. Installer sa machine

| Outil | Pour | Note |
|---|---|---|
| Zig **0.17.1** exactement | Le cœur | `tools/require-zig.sh` refuse toute autre version. Deux Zig installés : `brew unlink` l'ancien |
| Node ≥ 20 | Les tests du module wasm, le paquet web | La CI utilise Node 20 |
| Android NDK **28.2** (`28.2.13676358`) | Le binaire Android | Pas le 30. Par Android Studio → SDK Manager, ou `sdkmanager "ndk;28.2.13676358"`. Auto-détecté, sinon `ANDROID_NDK=…` |
| Xcode | Le binaire iOS | macOS seulement |
| `adb` | Tester sur un téléphone Android | `~/Library/Android/sdk/platform-tools` |
| `gh` | Suivre la CI et les versions | |
| `ffmpeg` | Mesurer le niveau d'un enregistrement de test | `brew install ffmpeg` |

Les apps qui consomment goul sont des dépôts voisins :
`../goul_plateform`, `../livro-plateform`, `../phono`.

## 2. Tester

```bash
make -C core test                         # 74 tests du cœur, puis 11 sur le module wasm
cd packages/audio-web && npm ci && npm test   # 6 sur le paquet et ses worklets
```

Rien à brancher : ni téléphone, ni réseau. Ce que couvre chaque suite :
[TESTING.md](TESTING.md).

## 3. Construire

```bash
make -C core wasm      # → packages/audio-web/assets/goul-audio.wasm
make -C core android   # → dist/android/arm64-v8a/libgoul-audio.so
make -C core ios       # → dist/ios/GoulAudioCore.xcframework
```

Rien de construit n'est commité. Les détails (SDK, alignement, NDK) :
[COEUR.md §7](COEUR.md#7-compiler).

## 4. Ajouter une fonction au cœur

Une fonction de l'ABI se câble à **sept** endroits. L'oubli d'un seul ne casse
pas forcément la compilation ; c'est pour ça que la liste est ici.

| # | Fichier | Quoi |
|---|---|---|
| 1 | `core/src/<module>.zig` | La logique, **avec ses tests** (le seul endroit où un cas limite se reproduit en millisecondes) |
| 2 | `core/src/abi.zig` | `pub export fn goul_…` : entiers, pointeurs, longueurs ; codes de retour négatifs |
| 3 | `core/build.zig` | Le nom dans `abi_exports` (sinon le wasm ne l'exporte pas — voulu) |
| 4 | `core/include/goul_audio.h` | La déclaration C (pour Swift) |
| 5 | `core/src/android.zig` + `GoulAudioNative.kt` | `Java_expo_modules_goulaudio_GoulAudioNative_<nom>` et son `external fun` |
| 6 | `AudioEngine.kt` / `.swift`, `GoulAudioModule.kt` / `.swift`, `packages/audio-native/index.ts` | Le moteur, puis l'exposition à JavaScript si l'app doit s'en servir |
| 7 | `packages/audio-web/src/index.ts` **et** `assets/goul-ptt-worklets.js` | Le web : les deux, la discipline de pointeurs y est dupliquée |

Puis : le test de l'export (`js/wasm.test.mjs` vérifie qu'il n'y a rien de plus
que l'ABI), les READMEs des paquets concernés (anglais, publics), le CHANGELOG.

Si la fonction relève d'un usage (un talkie, un appel), elle n'a pas sa place
dans le moteur : elle va dans le talkie ou dans l'app. Voir la règle 2 du
[README](README.md#les-deux-règles).

## 5. Changer le moteur natif seulement

Kotlin dans `packages/audio-native/android/…`, Swift dans
`packages/audio-native/ios/…`. Toujours les deux plateformes dans le même
changement, avec le même comportement (ou une différence écrite dans
`index.ts` et [NATIF.md](NATIF.md)).

## 6. Essayer un changement dans une vraie app, avant de publier

Le paquet natif attend le cœur dans ses dossiers :

```bash
make -C core android ios
packages/audio-native/scripts/copy-binaries.sh
cd packages/audio-native && npm pack       # → raucheacho-goul-audio-native-X.Y.Z.tgz
```

Dans l'app (exemple : Phono) :

```bash
cd ../phono/packages/phono-react-native
bun add /chemin/vers/goul/packages/audio-native/raucheacho-goul-audio-native-X.Y.Z.tgz
cd ../../apps/mobile
bunx expo prebuild --clean && bunx expo run:android      # téléphone en USB
```

Pour Goul et Livro, faire de même avec le talkie (`cd packages/talkie && npm pack`),
qui dépend du natif. Pour le web, `npm run build && npm pack` dans
`packages/audio-web`, puis `bun add` du `.tgz` dans l'app web.

Ensuite : le test de bout en bout sur un téléphone ([TESTING.md §3](TESTING.md#3-le-test-de-bout-en-bout-sur-un-vrai-téléphone)).
**Avant de commiter l'app, remettre la dépendance publiée** (`^X.Y.Z`) : un
chemin local dans un `package.json` ne marche que sur ta machine.

## 7. Sortir une version

Les trois paquets sortent ensemble, à la même version. Semver : rupture d'API
→ majeure ; fonction nouvelle → mineure ; correctif → correctif.

1. **Monter la version partout** (la CI force la version npm depuis l'étiquette,
   mais le dépôt doit dire la vérité) :
   - `core/build.zig.zon` (`.version`)
   - `packages/audio-web/package.json`
   - `packages/audio-native/package.json`, `android/build.gradle` (`version`),
     `ios/GoulAudio.podspec` (`s.version`)
   - `packages/talkie/package.json` (et son `peerDependencies` vers le natif)
2. **Écrire** la section de la version dans `CHANGELOG.md` (français) et
   `.github/RELEASE_NOTES.md` (anglais, c'est la page de la version GitHub).
3. Mettre à jour les chiffres de tests dans les READMEs s'ils ont bougé.
4. Commiter, étiqueter, pousser :

   ```bash
   git commit -am "version X.Y.Z"
   git tag vX.Y.Z
   git push && git push origin vX.Y.Z
   ```

5. **Suivre** : `gh run watch` (ou `gh run list --workflow release.yml`). Le
   workflow `release.yml` : tests → paquet web et binaires Android et iOS →
   paquet natif (avec les binaires de cette version dedans, refusé s'il manque
   un binaire) → talkie (dépendance `^X.Y.Z` posée) → version GitHub avec les
   zips et `SHA256SUMS`.
6. **Vérifier** sur npm :

   ```bash
   npm view @raucheacho/goul-audio-web version
   npm view @raucheacho/goul-audio-native version
   npm view @raucheacho/goul-talkie version peerDependencies
   ```

Le secret `NPM_TOKEN` du dépôt GitHub doit être valide. Si un job échoue :
[RUNBOOKS.md](RUNBOOKS.md#la-publication-échoue).

## 8. Mettre les apps à jour après une version

Règle : **aucun client laissé en retard**. Dans le même mouvement :

| App | Fichier | Paquets |
|---|---|---|
| Goul | `goul_plateform/apps/mobile/package.json` | `goul-talkie`, `goul-audio-native` |
| Goul | `goul_plateform/apps/web/package.json` | `goul-audio-web` |
| Livro | `livro-plateform/apps/livro-driver/package.json` | `goul-talkie`, `goul-audio-native` |
| Livro | `livro-plateform/apps/dispatch/package.json` | `goul-audio-web` |
| Phono | `phono/packages/phono-react-native/package.json` | `goul-audio-native` |
| Phono | `phono/packages/phono-web/package.json`, `phono/apps/dashboard-user/package.json` | `goul-audio-web` |

Puis dans chaque dépôt : `bun install`, typecheck, build web, `expo prebuild`
et build Android, test sur téléphone. Pour Phono, publier ensuite ses SDK
(`phono-web`, `phono-react-native`) : c'est par eux que les intégrateurs
reçoivent goul.

Si l'API a changé : mettre à jour aussi la doc de chaque app qui en parle (les
pages qui citent goul sont listées dans [FEUILLE-DE-ROUTE.md](FEUILLE-DE-ROUTE.md#les-docs-des-apps-qui-parlent-de-goul)).

## 9. Où écrire quoi

| Information | Endroit | Langue |
|---|---|---|
| Ce qu'un utilisateur du paquet doit savoir | `README.md` du dépôt et de chaque paquet (pages npm) | anglais |
| Ce qui a changé | `CHANGELOG.md` | français |
| Notes de la version GitHub | `.github/RELEASE_NOTES.md` | anglais |
| Comment ça marche, comment le faire évoluer | `docs/` | français |
| Pourquoi une ligne est écrite ainsi | un commentaire à côté de la ligne | français ou anglais, comme le fichier |
