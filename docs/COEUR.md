# Le cœur (`core/`)

> Zig 0.17.1 exactement, libopus 1.5.2. Une source, trois cibles : Android, iOS,
> WebAssembly. **C'est le composant le plus important de goul.**

## 1. Pourquoi il existe

Un téléphone et un navigateur, un appelant et un appelé, un livreur et un
dispatcher ne peuvent pas être en désaccord sur la façon de décoder un flux
**s'il n'existe qu'une implémentation**. Trois implémentations (Kotlin, Swift,
JavaScript) auraient trois comportements sur les cas limites, un trou réseau,
une rafale, une transmission qui en coupe une autre, et le bug ne se verrait que
chez une fraction des utilisateurs.

Le bénéfice secondaire, peut-être le principal : le cœur ne touche **ni
périphérique audio, ni socket, ni horloge**. Octets en entrée, octets en sortie.
Une coupure, une rafale, quelqu'un coupé en plein mot sont reproductibles en
quelques millisecondes avec `zig build test`, sans téléphone ni réseau. C'est là
que vivent les bugs qui comptent.

## Structure

```
core/
├── build.zig            les cibles, les options de libopus, la liste des exports (abi_exports)
├── build.zig.zon        version du cœur, Zig 0.17.1, libopus 1.5.2 (par URL + hash)
├── Makefile             test · wasm · android · ios · all · clean
├── opus_sources.zig     les .c de libopus à compiler (généré : tools/regen-opus-sources.sh)
├── opus-config/config.h normalement produit par autotools, ici commité
├── include/
│   ├── goul_audio.h     l'en-tête C, pour Swift et l'XCFramework
│   └── module.modulemap
├── src/
│   ├── core.zig         agrège les modules — la racine des tests
│   ├── frame.zig        LE FORMAT DE TRAME
│   ├── jitter.zig       LE TAMPON DE LECTURE
│   ├── codec.zig        Opus, enveloppé mince
│   ├── mixer.zig        plusieurs voix à la fois
│   ├── abi.zig          l'ABI C : 23 fonctions exportées
│   ├── android.zig      le pont JNI — écrit en Zig, pas en C
│   └── opus_c.h, jni_c.h  les en-têtes C que le build traduit en Zig (Zig 0.17 n'a plus @cImport)
├── js/
│   ├── wasm.test.mjs    le module tel que le navigateur le charge
│   └── compat.test.mjs  le module face au binaire 0.1.0 en service avant ce dépôt
├── testdata/            goul-audio-0.1.0.wasm, la référence de compatibilité
└── tools/
    ├── require-zig.sh        refuse toute autre version de Zig
    ├── install-wasm.sh       build + copie vers packages/audio-web/assets/
    ├── install-android.sh    build + copie vers dist/android/ (NDK auto-détecté)
    ├── make-xcframework.sh   device + simulateur → dist/ios/GoulAudioCore.xcframework
    └── regen-opus-sources.sh
```

`frame.zig` et `jitter.zig` ne dépendent même pas de libopus : c'est du calcul
sur des octets, d'où des tests instantanés.

## 2. `frame.zig` — le format de trame

```
┌───────────────┬──────────┬──────────────────┐
│ stream_id u32 │ seq u16  │  paquet Opus ... │
└───────────────┴──────────┴──────────────────┘
        4            2              n          petit-boutiste
```

C'est **le contrat** entre téléphones, navigateurs, serveurs et SDK (le SDK Go de
Phono le réimplémente à l'octet près). Il ne change jamais de sens. 6 octets par
trame de 20 ms, soit 300 o/s à côté d'environ 3 ko/s d'audio.

- **`stream_id`** : une *transmission* (un appel, ou une pression du bouton).
  C'est ce qui permet de distinguer « la même personne continue » de « quelqu'un
  d'autre commence ». Le tampon doit le savoir : hériter du retard du précédent
  rejouerait son dernier mot par-dessus le nouveau. L'app le tire au hasard et
  l'annonce sur son canal de contrôle.
- **`seq`** : pas pour réordonner (WebSocket sur TCP : dans l'ordre ou pas du
  tout), mais pour **détecter le trou** quand le serveur jette des trames sous sa
  limite de débit. `distance()` soustrait avec bouclage (`-%`) : à 50 trames/s,
  un flux dépasse 65535 au bout de 22 minutes.
- `max_payload` = 1024 octets : une trame vocale fait moins de 200 octets ; la
  marge n'autorise aucune longueur absurde. Une trame peut être vide.

## 3. `jitter.zig` — le tampon de lecture

### La règle unique

> **Quand on est en retard, on jette. On ne joue jamais plus vite.**

Rejouer un retard en accéléré donne la voix de dessin animé et ne rattrape rien :
les mots prennent le même temps à être dits. Jeter perd une fraction de seconde
et reste en direct.

Ce n'est pas un jitter buffer classique : sur TCP il n'y a ni désordre ni perte à
réparer. Ce que TCP fait, c'est **caler** (une retransmission sur un mauvais lien
4G bloque tout, puis le retard arrive d'un coup). Le tampon a un seul travail :
absorber la rafale et alimenter la lecture à débit constant. Il garde les trames
**encodées** : c'est ce qui permet au codec de reconstruire un trou au moment de
la lecture.

### Configuration

| Champ | Défaut | Rôle |
|---|---|---|
| `target_ms` | 120 (6 trames) | Ce qu'on accumule avant de jouer. Trop bas : le premier hoquet vide le tampon. Trop haut : la conversation paraît en retard. |
| `max_ms` | 400 | Au-delà on n'est plus en train de bufferiser, on est en retard : on jette **les plus anciennes** jusqu'à revenir sous la limite. |
| `capacity` | 64 trames | Plafond dur, indépendant des millisecondes. |

### Comportements

| Situation | Ce qui se passe |
|---|---|
| Nouveau `stream_id` | Le tampon est vidé et repart pour la nouvelle transmission. |
| Doublon (`distance == 0`) | Ignoré. |
| Trou de N trames (N ≤ 10) | Noté **sur la trame qui suit le trou**. À la lecture, N appels comblent le trou, un par 20 ms : N−1 par *concealment* Opus, le dernier depuis le **FEC** porté par le paquet suivant (`recover`). |
| Trou de plus de 10 trames (200 ms) | Pas un trou, une resynchronisation : rien n'est inventé. |
| Tampon vide pendant la lecture | Retour en remplissage (un seul rebuffering plutôt qu'un crépitement), compté en `underruns`. |
| `endStream` | La fin se joue **même sous `target_ms`** : le dernier mot n'est jamais laissé dans le tampon. Une trame arrivée après l'annonce de fin est jouée aussi. Se vider après la fin n'est pas un sous-régime. |

### Compteurs

`received, played, droppedLate, droppedFull, underruns, concealed`. Ils comptent
**toute la session** (pas remis à zéro par transmission : ça cacherait le motif
qui compte, un réseau qui perd une transmission sur trois).

| Compteur élevé | Signification | Action |
|---|---|---|
| `droppedLate` | Le lien prend du retard, le tampon jette pour rester en direct | Normal sous stress ; constant → le réseau ne suit pas |
| `underruns` | Le tampon se vide avant l'arrivée des trames | `targetMs` trop bas pour ce réseau : 160 à 200 ms |
| `concealed` | Le serveur jette des trames (limite de débit) ou le réseau en perd | Voir la limite de débit de Konet |
| `droppedFull` | Plafond dur atteint (ou, en mélange, voix refusée faute de place) | Anormal : un émetteur envoie plus vite que le temps réel |

`targetMs` se choisit à partir de ce qu'un vrai réseau a fait, pas au jugé.

## 4. `mixer.zig` — plusieurs voix

Le tampon suit **une** transmission : une deuxième veut dire un nouvel orateur,
et la première est coupée. C'est juste pour un talkie ou un appel à deux, faux
partout où plusieurs personnes parlent en même temps (appel de groupe, salon
audio type Spaces).

Le mélangeur est la capacité brute pour ces cas, rien de plus : des trames
entrent, étiquetées par `stream_id` ; 20 ms de son mélangé sortent, avec la liste
des flux entendus. *Qui* a le droit de parler, lever la main, les rôles :
l'affaire de l'app.

- 1 à 16 voix (`max_voices`), chacune un récepteur complet : son tampon et son
  décodeur. La règle « on jette » vaut pour chacune : une voix sur un mauvais
  réseau ne traîne pas les autres.
- Un flux qui arrive quand toutes les voix sont prises est **refusé**, jamais
  autorisé à couper quelqu'un (compté en `droppedFull`).
- Une voix qui ne reçoit rien pendant `idle_ms` (2 s) est terminée (ce qu'elle
  tient se joue) puis libérée : ça récupère la voix de quelqu'un dont la fin de
  transmission n'est jamais arrivée.
- Le mélange est une **somme écrêtée**, pas une moyenne : diviser par le nombre
  de voix rendrait tout le monde plus faible dès qu'un deuxième rit.
- Le décodeur d'une voix réattribuée est remis à zéro.

## 5. `codec.zig` — Opus, enveloppé mince

libopus est la partie déjà correcte ; chaque ligne autour peut être fausse. Le
fichier n'ajoute que nos décisions :

| Décision | Valeur | Pourquoi |
|---|---|---|
| Fréquence | 48 000 Hz, mono | Opus est à son meilleur à 48 k ; rien ne rééchantillonne. |
| Trame | 960 échantillons = 20 ms | En-tête négligeable, perte d'une trame = un clignement. |
| Profil | `OPUS_APPLICATION_VOIP` | La voix. |
| Débit | 24 000 bit/s par défaut | Choisi par l'appelant à l'ouverture. |
| VBR | contraint | Mesuré : la parole coûte pareil (57 contre 60 o/trame), le silence moitié moins (9 contre 18). La contrainte borne les pics, gratuitement. |
| FEC | activé, 5 % de perte attendue | Le paquet suivant porte de quoi reconstruire la trame perdue (utilisé par `recover`). |
| DTX | activé | Un silence prolongé tombe à un octet. |

Options de compilation de libopus (`build.zig`) :

| Define | Pourquoi |
|---|---|
| `FIXED_POINT=1` | Pas pour la vitesse : pour une **sortie identique partout**. L'arrondi flottant ne la promet pas entre ARM et WebAssembly. |
| `DISABLE_FLOAT_API` | On ne donne que de l'int16. |
| `DISABLE_DEBUG_FLOAT` | Le PLC neuronal d'Opus 1.5 n'est pas compilé (des mégaoctets pour rien). |
| `VAR_ARRAYS` | L'alternative (pseudo-pile globale) n'est pas sûre entre fils, or encodeur et décodeur tournent sur deux fils. |
| `OPUS_HAVE_RTCD=0` | Pas de détection de CPU à l'exécution. |

libopus refuse de compiler sans optimisation, et il a raison : le cœur est
toujours compilé en optimisé. Déboguer le Zig autour se fait avec
`zig build test`.

## 6. `abi.zig` — l'ABI C

Petite et ennuyeuse exprès : **23 fonctions, aucune struct**, aucun callback.
Des entiers, des pointeurs et des longueurs, ce que tous les FFI savent faire.
La liste n'est écrite qu'à un endroit : `abi_exports` dans `build.zig`.

L'asymétrie est le design : **l'encodage est synchrone** (le micro sait quand il
a 20 ms), **le décodage est push/pull** (le réseau livre quand il veut, la lecture
demande toutes les 20 ms). C'est le tampon qui décide quand le son sort.

| Groupe | Fonctions |
|---|---|
| Émission | `goul_send_open(stream_id, bitrate)`, `goul_send_push(pcm, len, out, cap)` → une trame complète, en-tête compris, `goul_send_close()` |
| Réception (une voix) | `goul_recv_open(target_ms, max_ms)`, `goul_recv_push(bytes, len)` (bon marché, n'importe quel fil), `goul_recv_pull(pcm, cap)` (ne bloque jamais ; 960 ou 0 = silence), `goul_recv_end_stream()`, `goul_recv_close()`, `goul_recv_stats(out, cap)` |
| Mélange | `goul_mix_open(voices, target_ms, max_ms)`, `goul_mix_push`, `goul_mix_pull`, `goul_mix_end_stream(stream_id)`, `goul_mix_end_all()`, `goul_mix_speakers(out, cap)`, `goul_mix_stats(out, cap)`, `goul_mix_close()` |
| Tampons d'échange | `goul_pcm_buffer()`, `goul_frame_buffer()`, `goul_frame_buffer_cap()`, `goul_stats_buffer()` |
| Constantes | `goul_frame_samples()` = 960, `goul_sample_rate()` = 48000 |

Codes de retour : négatif = échec, zéro ou plus = une longueur ou un compte.

| Code | Sens |
|---|---|
| `0` OK | |
| `-1` ERR_ARG | argument invalide, tampon trop petit, `voices` hors de 1 à 16 |
| `-2` ERR_STATE | appel hors séquence (pousser avant d'ouvrir) |
| `-3` ERR_CODEC | erreur d'Opus |
| `-4` ERR_MEMORY | tas épuisé |

### Les tas fixes

Pas de `malloc` sur lequel compter partout, et un chemin audio ne doit pas
allouer à la volée. Trois tas statiques, **un par sens**, chacun rendu d'un bloc
à la fermeture :

| Tas | Taille | Contient |
|---|---|---|
| émission | 192 Ko | un encodeur (~18 Ko) |
| réception | 320 Ko | un décodeur et 64 emplacements de 1 Ko |
| mélange | 1,5 Mo | 16 décodeurs et leurs tampons |

Il n'y en avait qu'un, partagé : un `FixedBufferAllocator` est une pile, et
fermer dans le mauvais ordre fuyait. Une vingtaine d'ouvertures/fermetures
épuisaient 512 Ko, et le téléphone affichait « Canal indisponible » pour de bon.
Les séparer supprime aussi le couplage entre sens. Réception et mélange peuvent
être ouverts ensemble.

### Les tampons d'échange, et le contrat qui va avec

WebAssembly ne partage pas de pointeurs avec son hôte : JavaScript n'atteint que
la mémoire du module, il lui faut un endroit **dedans** pour poser une trame. Ce
sont les tampons statiques (`pcm`, `frame`, `stats`, ce dernier aligné à part
pour un `Uint32Array`). Kotlin s'en sert aussi : `sendPush()` et `recvPull()` n'y
prennent aucun argument, le micro est écrit directement dans l'entrée de
l'encodeur (buffers directs, zéro copie).

> 🔴 **Un appel à la fois.** Ces tampons sont à occupant unique. Deux fils dans le
> cœur en même temps corrompent l'audio sans bruit. C'est un contrat, pas un
> accident : voir [ARCHITECTURE.md §4](ARCHITECTURE.md#4-les-fils).

`goul_recv_pull` rend **une trame par appel**, même pendant la reconstruction
d'un trou : la règle « jamais plus vite » appliquée jusque dans l'ABI.

## 7. Compiler

| Cible | Commande | Sortie | SDK |
|---|---|---|---|
| tests | `zig build test` | — | aucun |
| wasm | `zig build wasm` | `zig-out/wasm/goul-audio.wasm` | aucun (Zig livre les en-têtes WASI) |
| android | `zig build android -Dandroid-sysroot=…` | `.so` partagée, pont JNI inclus | NDK **28.2** |
| ios / ios-sim | `zig build ios`, `zig build ios-sim` | archives statiques | Xcode (via `xcrun`) |

Le `Makefile` va jusqu'au bout (construire **et** poser au bon endroit) :

| Commande | Effet |
|---|---|
| `make test` | les tests Zig, puis le wasm, puis `node --test js/` |
| `make wasm` | → `packages/audio-web/assets/goul-audio.wasm` |
| `make android` | → `dist/android/arm64-v8a/libgoul-audio.so` (NDK auto-détecté, ou `ANDROID_NDK=…`) |
| `make ios` | → `dist/ios/GoulAudioCore.xcframework` |
| `make all` | les trois, en sautant proprement ce dont le SDK manque |
| `make clean` | `zig-out`, `.zig-cache`, `dist/` |

Ce qu'il faut savoir :

- **Zig exactement 0.17.1.** `tools/require-zig.sh` refuse toute autre version et
  nomme les Zig trouvés (deux Zig installés : le vieux passe souvent devant).
- **Zig remplace le système de build, pas les SDK.** Les en-têtes de Bionic et
  d'Apple ne sont pas redistribuables : Android et iOS pointent vers un SDK déjà
  sur la machine.
- **Android : NDK 28.2, pas 30.** Le niveau d'API (24) est passé en
  `__ANDROID_API__` et non dans le triplet (un triplet versionné fait chercher à
  Zig sa propre libc Android) ; le NDK 30 refuse les triplets sans version.
  Seul `arm64-v8a` est produit : pas d'émulateur Intel.
- **iOS : seul un XCFramework** peut tenir device et simulateur (même
  architecture, plateformes différentes). Le script repaquette les archives avec
  le `libtool` de Xcode, car l'archiveur de Zig n'aligne pas les membres sur
  8 octets (`ld: 64-bit mach-o member … not 8-byte aligned`). Le binaire porte le
  même nom (`goul-audio`) dans les deux tranches, sinon CocoaPods refuse.
  N'assemblez pas à la main.
- **wasm : `wasi` et non `freestanding`** (libopus a besoin de `string.h` et
  `math.h`). Le module n'importe rien : ~215 Ko, zéro import. Les exports sont
  listés (et non `rdynamic`, qui publierait 75 fonctions de libopus) ; un test
  vérifie qu'il n'y a rien d'autre.

## 8. `android.zig` — le pont JNI, en Zig

Pas de C, pas de CMake, pas de plugin NDK dans Gradle : `build.gradle` déclare
seulement `jniLibs`. Chaque fonction s'appelle
`Java_expo_modules_goulaudio_GoulAudioNative_<nom>` et correspond à une
`external fun` de `GoulAudioNative.kt`. La règle ProGuard du paquet garde ces
méthodes : ni la classe ni ses méthodes natives ne doivent être renommées.

## 9. Les pièges

| Piège | Détail |
|---|---|
| Deux fils dans le cœur | Corruption silencieuse. Un verrou par moteur. |
| Un `export fn` absent de `abi_exports` | JavaScript ne le voit pas. C'est **voulu** : le rappel que 3 liaisons sont à câbler (voir [GUIDE-DEVELOPPEUR.md §4](GUIDE-DEVELOPPEUR.md#4-ajouter-une-fonction-au-cœur)). |
| Le worklet ne passe pas par l'API JS | `assets/goul-ptt-worklets.js` refait la discipline de pointeurs en JavaScript brut (un worklet ne charge pas de module bundlé). À changer avec `src/index.ts` quand l'ABI change. |
| Changer le son d'un flux | `js/compat.test.mjs` compare au binaire 0.1.0 au bit près. S'il casse, c'est une rupture pour les apps déjà en service : décider exprès, et le noter dans le CHANGELOG. |
| `opus-config/config.h` commité | À revérifier si la version d'Opus change. |
| Un `ERR_MEMORY` | Un tas est trop petit pour ce qu'on y ouvre. |
