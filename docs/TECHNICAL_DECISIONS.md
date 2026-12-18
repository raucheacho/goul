# Décisions techniques

Pourquoi le code est fait ainsi. Avant de défaire une de ces décisions, relire
sa raison : la plupart viennent d'un bug vu en vrai.

## Le périmètre

### goul est bas niveau, sans métier

Le cœur et le moteur fournissent des capacités brutes (encoder, jouer une ou
plusieurs voix, choisir une sortie, signaler un appel), les apps les orchestrent
(Phono ses appels avec CallKit/Telecom, Goul et Livro leur talkie, demain un salon
audio). Une app de plus ne doit rien reconstruire, seulement ajouter ses
spécificités. Décidé en 2.0.0.

### Aucune app ne garde de copie

Goul, Livro et Phono embarquaient chacun une copie du cœur, puis du moteur. Les
copies divergent et un correctif n'atteint qu'une app. Depuis 2.0.0, toutes
consomment les paquets publiés. Un correctif se fait ici.

### Le talkie est un paquet à part

Ce qui était le talkie dans `goul-audio-native` 1.x (haut-parleur, mode musique,
bip) est un usage, pas une capacité : il est sorti dans `@raucheacho/goul-talkie`,
avec exactement l'API 1.x (Goul et Livro n'ont changé que le nom du paquet).

### Le talkie de Phono n'utilise pas goul-talkie

Phono a son propre talkie, sur le moteur directement. Plus tard il pourra
reprendre le mode musique et le bip de goul-talkie, par une option qui laisse
l'app choisir la sortie, avant que Goul et Livro ne passent sur les SDK de Phono.

### Un seul moteur par app, partagé avec le code natif

Le cœur n'a qu'un état par sens. Un moteur d'appel doit pouvoir tourner sans
JavaScript (écran verrouillé, CallKit) : il prend le même moteur et le marque
`reserved`, et le module JavaScript s'efface.

### Le cœur sait mélanger, l'app décide qui parle

Plusieurs voix (appel de groupe, salon type Spaces) sont une capacité du cœur
(`goul_mix_*`) ; les rôles, la main levée, la modération sont à l'app.

## Le cœur

### Zig, une source pour trois cibles

Une implémentation, donc aucun désaccord possible entre téléphone et navigateur.
Zig compile libopus pour les trois cibles d'une commande, sans CMake ni plugin
NDK ni projet Xcode, et le pont JNI s'écrit en Zig. Version fixée exactement
(binaires reproductibles).

### On jette, on ne joue jamais plus vite

Accélérer donne une voix de dessin animé et ne rattrape rien. Être à l'heure bat
être complet, sur un appel comme sur une radio.

### Le tampon n'est pas un jitter buffer classique

Le transport est une WebSocket sur TCP : pas de désordre, pas de perte, mais des
calages. `seq` sert seulement à voir les trames que le serveur a jetées.

### Le trou est comblé à sa place, une trame par appel, la dernière par FEC

Avant 2.0.0, une seule trame était inventée pour un trou de N, et au mauvais
endroit. L'encodeur payait le FEC sans qu'il serve. Maintenant N trames, à leur
place, la dernière rebâtie du paquet suivant.

### La fin d'une transmission est toujours jouée

Un « oui » court restait sous la cible de démarrage et n'était jamais joué. Après
`endStream`, ce qui reste se joue.

### Le son d'un flux sans perte ne change pas

`compat.test.mjs` garantit que les trames émises et le son joué restent
identiques au bit près au binaire 0.1.0 : un téléphone pas encore mis à jour
comprend un téléphone à jour.

### `FIXED_POINT` pour libopus

Pour une sortie identique sur ARM et en WebAssembly, pas pour la vitesse.

### VBR contraint, FEC, DTX

Mesuré : le VBR ne gagne rien sur la parole mais divise le silence par deux, et le
silence est la majorité du temps d'antenne. DTX le ramène à un octet. La
contrainte borne les pics pour rien.

### Des tas fixes, un par sens

Pas d'allocation sur le chemin audio. Un tas partagé fuyait (pile libérée dans le
désordre) et finissait en « Canal indisponible » définitif.

### Une ABI de fonctions, sans struct ni callback

Ce que tout FFI fait correctement. La liste unique dans `build.zig` : oublier
d'y ajouter une fonction la cache au JavaScript, et c'est le rappel des liaisons à
câbler.

### Rien de construit n'est commité

Des binaires commités se périment en silence (une console sur un cœur qui n'est
plus celui des téléphones). La CI construit et publie à chaque version, et refuse
un paquet natif sans son cœur.

## Le moteur natif

### Un casque passe toujours devant

Celui qui a branché un casque veut entendre dedans, même quand l'app demande le
haut-parleur. Sur Android, `loudspeaker` passait avant le casque, et un vocal
Phono ne sortait pas dans le casque (corrigé en 2.0.0, comme iOS le faisait).

### Le micro sans sortie : celui du téléphone

Sans sortie ouverte, le canal d'appel d'un casque Bluetooth n'existe pas, et son
micro ne donne que du silence. Android le choisissait quand même : vocaux vides.

### Le micro brut et un gain logiciel, seulement sans AGC

Sur un appareil sans `AutomaticGainControl` (Samsung SCV43), la voie « appel »
coupe la voix captée à distance : vocaux à −60 dB. Sans sortie (donc sans écho),
le moteur y prend le micro brut et applique son gain. **Avec** AGC, on garde la
voie d'avant, celle qui marchait sur l'ancien téléphone de test : ne rien changer
à ce qui marche.

### Vérifier chaque sélection de sortie

`setCommunicationDevice` refuse en silence (permission Bluetooth absente, casque
en A2DP seulement). Chaque candidat est essayé et son retour vérifié.

### Rendre la route d'appel quand rien ne se passe (mode musique)

Tenir la route d'appel toute la session coupe la musique d'un casque Bluetooth.
L'option la rend après un silence ; `awaitOutputReady` évite de perdre le début du
son suivant.

### iOS : `.videoChat` pour le haut-parleur, `AVAudioSinkNode` pour le micro

`.voiceChat` colle à l'écouteur et ignore `.defaultToSpeaker`. Un *tap* livrait le
micro par rafales de 100 ms. Repris de la copie de Phono en 2.0.0.

### Pas d'erreur pour ce qui n'existe pas sur une plateforme

`playTone` sur iOS, `setReleaseWhenIdle` sur iOS, `setBluetoothCallChannel` sur
Android ne font rien, sans erreur : l'app n'écrit pas de `Platform.OS`.

## La distribution

### Trois paquets, une version

Le cœur, le moteur et le talkie sortent ensemble à la même version : une console
et une app à la même version tournent sur le même cœur.

### Android `arm64-v8a` seulement, NDK 28.2

Tous les téléphones visés sont arm64. Le NDK 30 refuse les triplets que Zig
produit ; fixé partout pour un binaire identique partout.

### Le worklet reçoit des octets, pas un `WebAssembly.Module`

Un Module envoyé à un worklet est perdu sans erreur. Compiler dans chaque worklet
coûte quelques millisecondes et ne peut pas échouer ainsi.

### Docs publiques en anglais, doc interne en français

Les READMEs et les notes de version sont lus sur npm et GitHub. `docs/` et le
CHANGELOG sont pour qui fait évoluer goul.
