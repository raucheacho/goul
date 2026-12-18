# Journal des changements

## 2.0.0

goul devient un moteur audio **bas niveau, sans métier**, que chaque app
utilise tel quel et complète : Phono ses appels, Goul et Livro leur talkie.
Plus aucune app ne garde de copie du moteur : Phono abandonne la sienne.
Le cœur sert aussi bien aux **appels** qu'au **talkie** ; la doc le dit
partout.

Plusieurs voix à la fois (appel de groupe, salon audio type Spaces) :

- cœur : un mélangeur de 1 à 16 voix, routées par identifiant de flux, chacune
  avec son tampon et son décodeur, additionnées et écrêtées, avec la liste des
  voix entendues (`goul_mix_open`, `_push`, `_pull`, `_end_stream`,
  `_end_all`, `_speakers`, `_stats`, `_close`). L'ABI existante ne change pas ;
- web : `openMix` et suivantes, et le worklet de lecture ouvert avec `voices`
  (événement `speakers`) ;
- natif : `startListening({ voices })`, `endStream(streamId)`, `speakers()`.

**`@raucheacho/goul-audio-native` 2.0.0** (rupture) : le moteur bas niveau.

- un seul moteur par app (`AudioEngine.shared`), utilisable du JavaScript et
  du code natif d'une app ; `reserved` quand un moteur d'appel natif le tient
  (le module JavaScript refuse alors avec `ERR_ENGINE_RESERVED`) ;
- la sortie au choix (`setRoute` : `speaker`, `earpiece`, `loudspeaker`) et un
  événement quand elle change (`onRoute`) ;
- les réglages qui étaient le talkie deviennent des capacités brutes :
  `setPauseOnInterruption`, `setReleaseWhenIdle`, `setBluetoothCallChannel`,
  `awaitOutputReady`, `playTone` ;
- iOS : la session audio gérée par l'app (CallKit : `managedSession`,
  `prepareSession`), le micro par `AVAudioSinkNode` (un tap livrait par
  rafales de 100 ms et hachait la voix), le moteur rebranché après un
  changement de configuration, la sortie forcée réappliquée à chaque
  changement de route — repris de la copie de Phono ;
- le projet gradle s'appelle `goul-audio`, le pod `GoulAudio`.
- Android : un casque branché passe toujours devant, `loudspeaker` compris
  (comme sur iOS) ; avant, le haut-parleur demandé l'écrasait et un vocal
  Phono ne sortait pas dans le casque ;
- Android, enregistrer sans sortie ouverte (un vocal) : le micro du téléphone
  explicitement ; avec un casque Bluetooth connecté, Android visait son micro
  sans canal ouvert (enregistrement vide). Sur un appareil sans AGC, en source
  brute (`MIC`) : la voie « appel » des Samsung coupait la voix captée à
  distance. Avec AGC, la voie d'avant ;
- Android, appareils sans `AutomaticGainControl` : un gain logiciel (crêtes
  vers −12 dBFS, +24 dB au plus, figé dans les silences, limiteur doux). Un
  vocal enregistré à distance passe de −38 à −12 dB en crête.

**`@raucheacho/goul-talkie`** (nouveau) : le talkie, avec exactement l'API de
`goul-audio-native` 1.x (haut-parleur, pause pendant un appel, mode musique,
bip). Goul et Livro changent seulement le nom du paquet.

Cœur (l'ABI ne change pas, les trames et le son d'un flux sans perte restent
identiques au bit près à `0.1.0`) :

- la fin d'une transmission est toujours jouée après `goul_recv_end_stream`,
  même sous la cible de démarrage : un « oui » court ou le dernier mot après
  un trou réseau restaient bloqués dans le tampon ; une trame arrivée après
  l'annonce de fin est jouée aussi ; la fin n'est plus comptée en sous-régime ;
- un trou de N trames est comblé par N trames, une par appel, à sa place dans
  le flux (après les trames déjà en attente, et non avant) ; avant, une seule
  trame était inventée, et la statistique `concealed` disait N ;
- la dernière trame d'un trou est rebâtie depuis le FEC du paquet suivant
  (`opus_decode` avec `decode_fec`) : l'encodeur payait ces octets sans
  qu'ils servent ;
- `goul_recv_open` rend le décodeur si le tampon ne peut pas être alloué.

Paquet natif :

- iOS : le rendu garde le reste d'une trame pour l'appel suivant au lieu de
  le jeter ; avec un tampon d'E/S de 1024 ou 512 échantillons (et non 960),
  la voix était hachée et le tampon se vidait deux fois trop vite. Le PCM est
  aussi copié sous le verrou, plus après ;
- Android : `startTransmitting` envoie l'identifiant de flux signé
  (`| 0`) ; en non signé, Expo plafonnait tout identifiant au-delà de 2³¹ − 1
  à 2147483647 ;
- règle ProGuard qui garde les méthodes natives du pont JNI.

Paquet web :

- les worklets refusent un `AudioContext` qui n'est pas à 48 kHz, avec un
  message, au lieu d'émettre une voix déformée ;
- le reste de la dernière trame ne rejoue plus à la réouverture de la lecture ;
- le protocole de messages des deux worklets est documenté en tête du fichier.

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

Le cœur ne change pas. Phono garde alors son propre moteur d'appel (écouteur,
CallKit) ; il passe sur goul en 2.0.0.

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
