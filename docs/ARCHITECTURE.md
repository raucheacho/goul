# Architecture

## 1. Les morceaux

```mermaid
flowchart TD
    subgraph core["core/ — Zig"]
        FR["frame.zig<br/>le format de trame"]
        JI["jitter.zig<br/>le tampon de lecture"]
        CO["codec.zig<br/>Opus"]
        MI["mixer.zig<br/>plusieurs voix"]
        ABI["abi.zig<br/>23 fonctions C"]
        FR --> ABI
        JI --> ABI
        CO --> ABI
        MI --> ABI
        ABI --> JNI["android.zig<br/>pont JNI"]
    end

    ABI -->|"zig build wasm"| WASM["goul-audio.wasm"]
    JNI -->|"zig build android"| SO["libgoul-audio.so<br/>arm64-v8a"]
    ABI -->|"make-xcframework.sh"| XCF["GoulAudioCore.xcframework"]

    WASM --> WEB["@raucheacho/goul-audio-web<br/>worklets + API JS"]
    SO --> NAT["@raucheacho/goul-audio-native<br/>AudioEngine.kt / .swift"]
    XCF --> NAT
    NAT --> TALK["@raucheacho/goul-talkie"]

    WEB --> GW["Goul : console web"]
    WEB --> LD["Livro : dispatch"]
    WEB --> PW["@raucheacho/phono-web → dashboard Phono"]
    NAT --> PRN["@raucheacho/phono-react-native → app Phono"]
    TALK --> GM["Goul : app mobile"]
    TALK --> LM["Livro : app livreur"]
```

Plus tard (décision prise, pas encore faite) : Goul et Livro passeront par les
SDK de Phono une fois ceux-ci stables. La chaîne deviendra goul → SDK Phono →
Goul et Livro. Voir [FEUILLE-DE-ROUTE.md](FEUILLE-DE-ROUTE.md).

## 2. Les couches, et ce que chacune sait

| Couche | Sait | Ne sait pas |
|---|---|---|
| **Cœur** (`core/`) | Encoder 20 ms de micro en une trame, ranger les trames reçues, rendre 20 ms de son à l'heure, mélanger jusqu'à 16 voix | Le micro, le haut-parleur, le réseau, le temps qui passe (on l'appelle toutes les 20 ms) |
| **Paquet web** | Faire tourner le cœur sur le fil audio du navigateur (AudioWorklets) | Le réseau, les boutons |
| **Moteur natif** | Ouvrir le micro et la sortie, choisir la sortie (casque, écouteur, haut-parleur), voir l'appel d'une autre app, se faire tenir par du code natif | Ce qu'est un talkie ou un appel |
| **Talkie** | Les choix d'un talkie : haut-parleur, une voix à la fois, pause pendant un appel, mode musique, bip | Le réseau, le canal |
| **App** | Tout le reste : socket, droits, écrans, CallKit/Telecom, salon audio | — |

## 3. Le trajet d'une trame

```mermaid
sequenceDiagram
    participant M as Micro (émetteur)
    participant E as Cœur : goul_send_push
    participant A as App émettrice
    participant K as Konet
    participant B as App réceptrice
    participant R as Cœur : recv_push / recv_pull
    participant H as Sortie (récepteur)

    M->>E: 960 échantillons (20 ms, 48 kHz)
    E->>A: une trame : stream_id + seq + Opus
    A->>K: WebSocket binaire
    K->>B: la même trame
    B->>R: goul_recv_push (n'importe quel fil)
    loop toutes les 20 ms, sur l'horloge audio
        H->>R: goul_recv_pull
        R-->>H: 960 échantillons, ou silence
    end
```

- L'audio ne traverse **jamais** vers JavaScript en échantillons : seulement en
  trames encodées, en route vers la socket et retour.
- Le cœur ne voit jamais de socket, et la socket ne voit jamais d'échantillon.
- Le format de trame est le contrat entre téléphones, navigateurs et serveurs :
  il ne change pas de sens (voir [COEUR.md §2](COEUR.md#2-framezig--le-format-de-trame)).

## 4. Les fils

| Plateforme | Capture | Lecture | Arrivée des trames |
|---|---|---|---|
| Navigateur | worklet `goul-capture` | worklet `goul-playback` | page → `port.postMessage` |
| Android | un `Thread` (`AudioRecord`) | un `Thread` (`AudioTrack`) | le fil du module Expo |
| iOS | `AVAudioSinkNode` + une file `goul.capture` | `AVAudioSourceNode` (fil de rendu) | le fil du module Expo |

Le cœur a **un seul état par sens** (une émission, une réception ou un mélange),
et ses tampons d'échange sont à occupant unique : deux fils ne doivent jamais
être dans le cœur en même temps. Kotlin le garantit par
`synchronized(GoulAudioNative)`, Swift par un `NSLock`, le navigateur par le fait
que chaque worklet a sa propre instance du module.

D'où aussi **un seul moteur par app** (`AudioEngine.shared`), partagé entre le
module JavaScript et le code natif de l'app.

## 5. Ce qui est construit, et où ça va

| Artefact | Construit par | Publié dans |
|---|---|---|
| `goul-audio.wasm` | `make -C core wasm` | le paquet web (`assets/`) |
| `libgoul-audio.so` | `make -C core android` (NDK 28.2) | le paquet natif (`android/src/main/jniLibs/arm64-v8a/`) et `goul-audio-android-vX.Y.Z.zip` |
| `GoulAudioCore.xcframework` | `make -C core ios` (Xcode) | le paquet natif (`ios/`) et `goul-audio-ios-vX.Y.Z.zip` |

Rien de construit n'est commité : la CI le construit à chaque version et le
glisse dans les paquets (voir [GUIDE-DEVELOPPEUR.md §7](GUIDE-DEVELOPPEUR.md#7-sortir-une-version)).
Les `.gitignore` (racine et `packages/audio-native/`) y veillent.
