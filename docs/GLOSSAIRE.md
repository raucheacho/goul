# Glossaire

| Mot | Sens |
|---|---|
| **A2DP** | Le profil Bluetooth de la musique : stéréo, bonne qualité, **sans micro**. La voix d'un appel n'y passe pas. |
| **ABI** | Les 23 fonctions C du cœur (`core/src/abi.zig`), la seule surface que Kotlin, Swift et JavaScript appellent. |
| **AEC** | Annulation d'écho (`AcousticEchoCanceler`) : retire du micro ce que joue le haut-parleur. |
| **AGC** | Contrôle automatique du gain (`AutomaticGainControl`) : remonte une voix lointaine. Absent sur certains Android ; le moteur a alors le sien (`SoftGain`). |
| **AudioWorklet** | Code JavaScript qui tourne sur le fil de rendu audio du navigateur. goul en a deux : `goul-capture`, `goul-playback`. |
| **Concealment** | Une trame inventée par Opus pour combler un trou, plutôt qu'un silence. |
| **dBFS** | Décibels sous la pleine échelle : 0 est le maximum, −12 une crête de voix confortable, −60 presque rien. |
| **DTX** | Opus n'émet presque plus rien pendant un silence prolongé (un octet). |
| **FEC** | Correction d'erreur : chaque paquet Opus porte une copie dégradée du précédent, qui sert à rebâtir une trame perdue. |
| **Jitter buffer / tampon de lecture** | Ce qui range les trames reçues et les rend à la lecture toutes les 20 ms (`jitter.zig`). |
| **JNI** | Le pont entre Kotlin et le code natif ; chez goul, écrit en Zig (`android.zig`). |
| **Konet** | Le serveur temps réel (Elixir) qui transporte les trames. Pas dans goul. |
| **Mélangeur / mix** | L'écoute de plusieurs transmissions à la fois, additionnées (`mixer.zig`, `voices`). |
| **Mode musique** | Option du talkie : un casque Bluetooth reste sur la musique entre les échanges. |
| **NDK** | Le kit de Google pour compiler du code natif Android. goul exige la 28.2. |
| **Opus** | Le codec audio (libopus 1.5.2), 48 kHz, trames de 20 ms. |
| **`reserved`** | Le moteur est tenu par le code natif de l'app (un appel) ; le module JavaScript s'efface. |
| **Route / sortie** | `speaker`, `earpiece`, `loudspeaker` : ce que l'app demande. `output()` : ce qui sort vraiment (`speaker`, `earpiece`, `headset`, `bluetooth`, `none`). |
| **SCO / HFP** | Le canal d'appel d'un casque Bluetooth : mono, avec micro. Met ~1 s à s'ouvrir. |
| **`seq`** | Le numéro de trame (16 bits), pour voir un trou. |
| **SoftGain** | Le gain logiciel du moteur Android, pour les appareils sans AGC. |
| **`stream_id`** | L'identifiant d'une transmission (32 bits). |
| **Talkie / push-to-talk** | Une radio : une personne parle à la fois, en tenant un bouton. `@raucheacho/goul-talkie`. |
| **Trame** | 6 octets d'en-tête (`stream_id`, `seq`) + un paquet Opus de 20 ms. Le contrat de goul. |
| **Transmission** | Un appel, ou une pression du bouton : tout ce qui porte le même `stream_id`. |
| **Underrun / sous-régime** | Le tampon se vide avant l'arrivée de la trame suivante. |
| **Vocal** | Un message vocal enregistré (Phono) : capture sans sortie ouverte. |
| **`voices`** | Le nombre de voix entendues à la fois (1 à 16) ; absent : une seule. |
| **XCFramework** | Le format Apple qui tient le binaire pour l'iPhone et pour le simulateur. |
