# Les tests

## 1. Les suites

| Suite | Commande | Nombre | Ce qu'elle prouve |
|---|---|---|---|
| Cœur | `cd core && zig build test` | 74 | La trame, le tampon, le codec, le mélangeur et l'ABI, sur l'hôte |
| Module wasm | `cd core && zig build wasm && node --test js/` | 11 | Le module tel que le navigateur le charge, et sa compatibilité avec le binaire en service |
| Paquet web | `cd packages/audio-web && npm test` | 6 | L'API du paquet et les deux worklets |
| Tout le cœur | `make -C core test` | 74 + 11 | Les deux premières |

Le moteur natif (Kotlin, Swift) n'a **pas** de test automatique : il touche le
micro, la sortie et le système. Il se teste sur un téléphone (§3). C'est pour ça
que la logique va le plus possible dans le cœur.

### Le cœur (`zig build test`)

Les tests sont dans chaque fichier, à côté du code (`test "…"`). Ils se lisent
comme des scénarios : une rafale est jetée et pas jouée vite, un changement de
`stream_id` vide le tampon, un trou de N trames donne N trames à sa place, la
dernière par FEC, la fin d'une transmission courte est jouée, le bouclage 16 bits
de `seq`, un mélange de deux voix entend les deux, une voix muette est libérée,
ouvrir et fermer indéfiniment n'épuise pas les tas, le VBR coûte moins sur le
silence… Un test donne au paquet son propre numéro de séquence pour pouvoir
demander **quelles** trames sont sorties, pas seulement combien.

### Le module wasm (`core/js/`)

- `wasm.test.mjs` : le module n'importe rien, n'exporte que l'ABI, fait un
  aller-retour complet, jette une rafale, refuse sans planter ce qui est hors
  séquence ou corrompu, mélange plusieurs voix.
- `compat.test.mjs` : face à `testdata/goul-audio-0.1.0.wasm`, le binaire que
  les trois apps embarquaient avant ce dépôt : mêmes constantes, mêmes octets
  émis, même son joué, et chacun décode ce que l'autre émet. **S'il casse, des
  téléphones en service ne comprendront plus les nouveaux** : c'est une décision,
  pas un test à ajuster.

### Le paquet web (`packages/audio-web/test/`)

L'API, les worklets livrés sous les noms que les apps enregistrent
(`goul-capture`, `goul-playback`), le refus d'un contexte qui n'est pas à 48 kHz,
une transmission courte qui sort à la fin, le mélange avec l'événement
`speakers`. Les worklets y tournent dans un faux `AudioWorkletGlobalScope`.

## 2. La CI

| Workflow | Quand | Jobs |
|---|---|---|
| `ci.yml` | chaque push sur `main`, chaque PR | cœur (tests, wasm, compatibilité), paquet web (typecheck, build, tests), binaire Android, binaire iOS |
| `release.yml` | une étiquette `vX.Y.Z` | les tests, puis la publication (voir [GUIDE-DEVELOPPEUR.md §7](GUIDE-DEVELOPPEUR.md#7-sortir-une-version)) |

Les versions de Zig (0.17.1) et du NDK (28.2.13676358) sont fixées en tête des
deux workflows et doivent rester égales à `core/build.zig.zon` et au README.

```bash
gh run list --limit 5
gh run view <id> --log-failed
```

## 3. Le test de bout en bout sur un vrai téléphone

Ce qui ne se teste qu'en vrai : le micro, la sortie, le Bluetooth, un appareil
sans AGC, l'appel d'une autre app. La méthode qui a validé la 2.0 :

**Le montage.**

- Le téléphone en USB (`adb devices`), posé près du micro et du haut-parleur du
  Mac.
- La stack locale de l'app qu'on teste (son API, sa base, Konet), avec l'adresse
  IP du Mac donnée à l'app.
- L'app installée en build de développement, sous un identifiant de test pour
  ne pas écraser celle du store. Exemple Android : un fichier Gradle d'init qui
  ajoute `applicationIdSuffix ".goultest"`.
- `adb reverse tcp:<port> tcp:<port>` pour Metro si besoin, et l'écran qui ne
  s'éteint pas (`adb shell svc power stayon usb`).

**Le pair.** Un petit script Node.js qui se connecte à la même socket Konet que
le téléphone (avec un deuxième compte de test), et qui utilise
`@raucheacho/goul-audio-web` (`GoulAudio`) :

- **téléphone → pair** : il décode les trames reçues et les écrit en WAV. On parle
  (ou le Mac joue une voix enregistrée) près du téléphone ;
- **pair → téléphone** : il encode un son de 700 Hz et l'envoie ; on l'entend
  sortir du téléphone (et on vérifie la sortie : haut-parleur, écouteur, casque).

**Les mesures.**

```bash
ffmpeg -i reçu.wav -af volumedetect -f null - 2>&1 | grep -E "mean_volume|max_volume"
adb logcat -d | grep GoulAudio
```

Les repères de la 2.0 (Samsung SCV43, sans AGC, sans casque) :

| Test | Attendu |
|---|---|
| Talkie, téléphone → pair | ~200 trames pour 4 s, 0 à 5 en retard, autour de −26 dB moyen / −10 dB crête |
| Appel, téléphone → pair | crêtes 5000 à 9000 (avant le correctif : ~300) |
| Vocal enregistré sans sortie | autour de −26 / −10 dB |
| Pair → téléphone | le 700 Hz entendu, sur la bonne sortie |

Un niveau autour de −60 dB moyen veut dire que la voie « appel » d'un appareil
sans AGC a coupé la voix (voir [RUNBOOKS.md](RUNBOOKS.md#un-vocal-ou-une-voix-trop-faible-ou-muette)).

**Le ménage après.** Supprimer les comptes et données de test des bases locales,
désinstaller les apps `.goultest` (`adb uninstall …`), `adb reverse --remove-all`,
`adb shell svc power stayon false`.

**À tester chaque fois que le moteur natif change** : talkie dans les deux sens,
appel (Phono) dans les deux sens avec l'écouteur, vocal enregistré et rejoué,
avec un casque filaire puis Bluetooth, et l'appel d'une autre app pendant
l'écoute (pause puis reprise).
