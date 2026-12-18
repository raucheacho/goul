# Le moteur natif et le talkie

`packages/audio-native` (`@raucheacho/goul-audio-native`) : le moteur audio
d'Expo, en Kotlin et en Swift, autour du cœur de la même version.
`packages/talkie` (`@raucheacho/goul-talkie`) : un talkie en TypeScript posé
dessus.

## 1. Les fichiers

```
packages/audio-native/
├── index.ts                      la face JavaScript (types, permissions, erreurs)
├── expo-module.config.json       projet gradle « goul-audio », module GoulAudioModule
├── android/
│   ├── build.gradle              jniLibs seulement, pas de CMake
│   ├── proguard-rules.pro        garde les méthodes natives du pont JNI
│   └── src/main/
│       ├── AndroidManifest.xml   RECORD_AUDIO, MODIFY_AUDIO_SETTINGS
│       ├── jniLibs/arm64-v8a/    libgoul-audio.so (copié, jamais commité)
│       └── java/expo/modules/goulaudio/
│           ├── AudioEngine.kt    LE MOTEUR : capture, lecture, routage, appels
│           ├── GoulAudioModule.kt  la définition Expo (fonctions, événements)
│           ├── GoulAudioNative.kt  les déclarations JNI (external fun)
│           └── SoftGain.kt       le gain logiciel des appareils sans AGC
├── ios/
│   ├── AudioEngine.swift         LE MOTEUR, côté iPhone
│   ├── GoulAudioModule.swift     la définition Expo
│   ├── GoulAudio.podspec         le pod GoulAudio
│   └── GoulAudioCore.xcframework (copié, jamais commité)
└── scripts/
    ├── copy-binaries.sh          dist/ → le paquet (développement local)
    └── check-package.sh          refuse de publier un paquet sans cœur
packages/talkie/
└── index.ts                      le talkie, rien d'autre
```

## 2. Le principe : bas niveau, sans métier

Le moteur sait capter le micro en trames, jouer une voix ou en mélanger
plusieurs, choisir une sortie, tenir la sortie seulement pendant l'activité, et
signaler ce qui arrive (l'appel d'une autre app, un changement de sortie).
*Quand* s'en servir est l'affaire de l'app :

| App | Ce qu'elle met dessus |
|---|---|
| Goul, Livro | `@raucheacho/goul-talkie` |
| Phono | ses propres modules natifs : `CallSession` / CallKit / Telecom, `PhonoEar` (l'écran éteint contre la joue), les vocaux, son talkie (qui n'utilise **pas** goul-talkie) |

Ce qui était le talkie en 1.x (mode musique, bip, pause pendant un appel) est
devenu des **capacités brutes** du moteur (`setReleaseWhenIdle`,
`setBluetoothCallChannel`, `playTone`, `awaitOutputReady`,
`setPauseOnInterruption`), que le talkie assemble.

## 3. Un seul moteur par app, et `reserved`

Le cœur n'a qu'un état par sens : il n'y a qu'**un** moteur,
`AudioEngine.shared(context)` en Kotlin, `AudioEngine.shared` en Swift, que le
module JavaScript et le code natif de l'app se partagent.

Un moteur d'appel qui doit tourner sans JavaScript (écran verrouillé, CallKit,
Telecom) le pilote directement :

- `reserved = true` pendant qu'il le tient. Le module JavaScript refuse alors de
  démarrer (`ERR_ENGINE_RESERVED`, testé par `isEngineReserved`) et ignore le
  reste ; les appels des autres apps ne le mettent plus en pause (c'est l'app qui
  gère) ;
- iOS : `prepareSession()` puis `startListening(…, managedSession: true)` quand
  CallKit active la session (le moteur n'active ni ne désactive alors la session
  lui-même) ;
- `addRouteListener` pour suivre la sortie (par exemple éteindre l'écran contre
  la joue : l'affaire de l'app).

Quand JavaScript se recharge, le module relâche le moteur **sauf** s'il est
réservé.

## 4. L'API JavaScript

| Fonction | Rôle |
|---|---|
| `startListening({ targetMs, maxMs, voices })` | Ouvre la lecture. Sans `voices` : une transmission à la fois, la nouvelle remplaçant l'ancienne. Avec `voices` (1 à 16) : le mélangeur. Rend `true` si elle démarre en pause (un appel d'une autre app tient l'audio). Aucune permission requise. |
| `receive(frame)`, `endStream(streamId?)` | Une trame de la socket ; la fin d'une transmission (avec `voices` : celle-là, ou toutes sans id). |
| `speakers()` | Avec `voices` : les flux entendus dans la dernière trame jouée. |
| `startTransmitting(streamId, bitrate = 24000)`, `stopTransmitting()` | Le micro. `streamId` sur 32 bits, signé ou non (envoyé signé à Expo, qui plafonnait les non-signés). Rend `true` si la sortie a dû s'ouvrir pour lui. `ERR_AUDIO_BUSY` pendant l'appel d'une autre app. |
| `onFrame`, `onAudioState`, `onRoute` | Les trames à envoyer ; pause/reprise ; la sortie effective (`speaker`, `earpiece`, `headset`, `bluetooth`, `none`). |
| `setRoute(route)`, `output()` | `speaker`, `earpiece`, `loudspeaker` (voir §6). |
| `setPauseOnInterruption(on)` | Pause pendant l'appel d'une autre app, reprise seule (vrai par défaut). |
| `setReleaseWhenIdle(ms)` | Android : tenir la route d'appel seulement pendant l'activité, rendue après `ms` de silence (0, défaut : toute la session). |
| `setBluetoothCallChannel(on)` | iOS, route `speaker` : prendre le canal d'appel d'un casque Bluetooth (défaut) ou le laisser sur son canal musique. |
| `prepare()` | Ouvrir la sortie maintenant, avant qu'une voix n'arrive. |
| `awaitOutputReady(ms)` | Résout quand la sortie peut porter un son sans le perdre (attend le canal d'appel d'un casque Bluetooth, au plus `ms`). |
| `playTone(ms)` | Android : un bip court sur le canal de la voix. |
| `requestMicrophone()`, `requestBluetoothRouting()` | Les permissions, explicitement : aucune plateforme ne les demande seule ici. |
| `stats()`, `stop()` | Les compteurs du tampon ; tout relâcher. |

Ce qui est sans effet d'un côté est accepté sans erreur (`setReleaseWhenIdle`
sur iOS, `setBluetoothCallChannel` et `playTone` sur Android), pour que l'app
n'ait pas de `Platform.OS` à écrire.

## 5. Android (`AudioEngine.kt`)

### Les fils

Un `Thread` pour la capture (`AudioRecord`), un pour la lecture (`AudioTrack`),
4 trames de marge. Ils n'entrent jamais ensemble dans le cœur :
`synchronized(GoulAudioNative)`. Les buffers `pcm` et `frame` sont des buffers
directs sur la mémoire du cœur : zéro copie à travers JNI.

### Le micro

| Situation | Source | Pourquoi |
|---|---|---|
| Une sortie est ouverte (appel, talkie) | `VOICE_COMMUNICATION` | La voie « appel » de la plateforme : annulation d'écho, réduction de bruit, AGC. |
| Pas de sortie (un vocal), appareil **avec** AGC | `VOICE_COMMUNICATION` | Ce qui marchait. |
| Pas de sortie, appareil **sans** AGC | `MIC` (brut) + `SoftGain` | Sur ces appareils (ex. Samsung SCV43, Android 10 : AEC seul), la voie « appel » réduit au silence la voix captée à distance. Sans écoute, pas d'écho à annuler. |

Et sans sortie ouverte, le **micro du téléphone** est demandé explicitement
(`setPreferredDevice(TYPE_BUILTIN_MIC)`) : avec un casque Bluetooth connecté,
Android visait son micro, muet tant que le canal d'appel (SCO) n'est pas ouvert.
Avec une sortie, le micro suit la route (casque SCO → micro du casque).

Les effets `AcousticEchoCanceler`, `NoiseSuppressor`, `AutomaticGainControl`
sont attachés là où l'appareil les offre. **`SoftGain`** ne s'applique que si
aucun AGC n'a été attaché : crêtes visées vers −12 dBFS, gain de départ +12 dB,
plafond +24 dB, baisse immédiate, remontée douce (~0,4 dB par trame), figé sous
−56 dBFS (on ne fait pas monter le bruit de fond), limiteur doux au-delà de
24000. Mesuré : un vocal à distance passe de −38 à −10 dB en crête.

### La sortie

`applyRouting()` passe en `MODE_IN_COMMUNICATION` (la voix Bluetooth n'existe
qu'en SCO/HFP, pas en A2DP), puis essaie une **liste de préférence**, en
vérifiant le retour de chaque sélection :

1. Bluetooth SCO, BLE, aide auditive ;
2. casque USB, filaire, écouteurs filaires ;
3. route `earpiece` seulement : l'écouteur ;
4. le haut-parleur.

**Un casque passe toujours devant, `loudspeaker` compris.** `loudspeaker` et
`speaker` ne prennent jamais l'écouteur ; `earpiece` le prend avant le
haut-parleur. Android 12+ : `setCommunicationDevice` ; avant : l'ancienne API
(`startBluetoothSco`, `isSpeakerphoneOn`). Un `AudioDeviceCallback` rejoue le
routage à chaud (casque branché après coup).

Permissions : `RECORD_AUDIO` et `MODIFY_AUDIO_SETTINGS` viennent avec le module ;
l'app déclare `BLUETOOTH_CONNECT` (Android 12+), sans quoi la sélection Bluetooth
échoue en silence et le son part au haut-parleur.

### L'appel d'une autre app

`callActive()` : mode `IN_CALL` ou `CALL_SCREENING`, ou un autre enregistrement en
`VOICE_COMMUNICATION` / `VOICE_CALL` (WhatsApp, Teams…). `captureSilenced()` :
Android 10+ coupe le micro d'une app pendant l'appel d'une autre. Revu à chaque
changement d'enregistrement (`AudioRecordingCallback`) et toutes les 2 s (l'appel
téléphonique ne prévient pas).

Pendant un appel : capture et sortie arrêtées, `MODE_NORMAL` rendu, `onAudioState(true)`.
À la fin : reprise seule (`onAudioState(false)`). Si on émet à ce moment-là :
`ERR_AUDIO_BUSY`. Rien de tout ça quand `setPauseOnInterruption(false)` ou
`reserved`.

### Tenir la sortie seulement pendant l'activité

Avec `setReleaseWhenIdle(ms)`, la sortie (mode communication, casque en SCO)
s'ouvre à la première trame reçue ou à l'émission, et se rend après `ms` de
silence : la musique d'un casque Bluetooth revient entre deux échanges.
`awaitOutputReady` attend alors que le SCO soit établi (relu toutes les 50 ms,
plus 150 ms de stabilisation) : sans ça, le début d'un son est perdu.

### Journal

```bash
adb logcat -d | grep GoulAudio        # sortie choisie, erreurs de routage
adb shell dumpsys audio | grep -A2 "Active communication device"
```

## 6. iOS (`AudioEngine.swift`)

- `AVAudioEngine` : la lecture par un `AVAudioSourceNode` (le pendant exact du
  worklet de lecture, tiré sur le fil de rendu), le micro par un
  `AVAudioSinkNode` (un *tap* livrait par rafales de 100 ms et hachait la voix),
  converti à 48 kHz sur une file `goul.capture`. Le rendu garde le reste d'une
  trame pour l'appel suivant : avec un tampon d'E/S de 512 ou 1024 échantillons
  (et non 960), jeter ce reste hachait la voix.
- Le traitement de la voix est celui d'Apple : `setVoiceProcessingEnabled`.
- Session `playAndRecord` :

| Route | Mode | Options |
|---|---|---|
| `speaker` | `.videoChat` (et non `.voiceChat`, qui colle à l'écouteur et ignore `.defaultToSpeaker`) | `.defaultToSpeaker`, `.allowBluetoothA2DP`, `.mixWithOthers` (la musique des autres apps continue), `.allowBluetooth` sauf `setBluetoothCallChannel(false)` |
| `earpiece` | `.voiceChat` | `.allowBluetooth` |
| `loudspeaker` | `.voiceChat` + sortie forcée (`overrideOutputAudioPort(.speaker)`) sauf casque | `.allowBluetooth` |

- La session est configurée une fois, jamais sur le chemin d'une pression :
  reconfigurer pendant la capture cale le micro.
- iOS remet la sortie forcée à zéro à chaque changement de route : elle est
  réappliquée par l'observateur de route. Le moteur est rebranché après un
  changement de configuration (`AVAudioEngineConfigurationChange`).
- Interruptions (appel, Siri) : pause, puis reprise (programmée, car la fin
  d'interruption n'arrive pas toujours). Pendant un appel, iOS refuse la session
  (`cannotInterruptOthers`) : ce n'est pas une panne, `startListening` rend
  `true` (en pause).

## 7. Le talkie (`packages/talkie/index.ts`)

Exactement l'API de `goul-audio-native` 1.x : une app venue de la 1.x change le
nom du paquet et rien d'autre. Ce qu'il décide :

| Choix | Comment |
|---|---|
| Haut-parleur, jamais l'écouteur | `setRoute("speaker")` à chaque `startListening` |
| Une transmission à la fois | `startListening` sans `voices` |
| Pause pendant un appel | `setPauseOnInterruption(true)` ; une pause en pleine émission invalide le bip en cours |
| Mode musique (`setMusicMode`) | Android : `setReleaseWhenIdle(10 000)` ; iOS : `setBluetoothCallChannel(false)` (le casque reste en musique, le micro est celui de l'iPhone) |
| Le bip | Si `startTransmitting` a dû ouvrir la sortie : `awaitOutputReady(1500)` puis `playTone(120)`, seulement si la même émission est toujours en cours |

Le talkie ne voit jamais de socket : l'app lui passe les trames (`receive`) et
envoie les siennes (`onFrame`).
