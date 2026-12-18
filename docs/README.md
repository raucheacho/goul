# La documentation de goul

goul est la technologie audio commune à Goul, Livro et Phono : un cœur écrit une
fois (en Zig) et compilé pour le navigateur, Android et iOS, un moteur natif
bas niveau pour les apps Expo, et un talkie posé dessus. Il porte la voix des
**appels** comme celle du **push-to-talk**, et sait mélanger plusieurs voix
(appel de groupe, salon audio).

goul n'a **aucun métier** : il ne sait pas ce qu'est un appel, un canal ou un
bouton. Chaque app consomme ses paquets publiés et y ajoute ses features.

Chaque information n'est écrite qu'à un endroit ; les autres y renvoient.
Commencer ici. La page publique (en anglais, pour npm et GitHub) est le
[README](../README.md) du dépôt ; cette doc-ci est celle de qui fait évoluer goul.

## Selon ce qu'on veut faire

| Je veux… | Lire |
|---|---|
| Installer ma machine, tester, construire, essayer un changement dans une app, sortir une version | [GUIDE-DEVELOPPEUR.md](GUIDE-DEVELOPPEUR.md) |
| Réparer quelque chose qui casse | [RUNBOOKS.md](RUNBOOKS.md) |
| Avoir la vue d'ensemble : les morceaux, qui consomme quoi, le trajet d'une trame | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Comprendre le cœur Zig : trame, tampon, codec, mélangeur, ABI, compilation | [COEUR.md](COEUR.md) |
| Comprendre le moteur natif (Kotlin, Swift) et le talkie | [NATIF.md](NATIF.md) |
| Comprendre le paquet web : worklets, protocole, API JavaScript | [WEB.md](WEB.md) |
| Les tests, la CI, et le test de bout en bout sur un vrai téléphone | [TESTING.md](TESTING.md) |
| Pourquoi le code est fait ainsi | [TECHNICAL_DECISIONS.md](TECHNICAL_DECISIONS.md) |
| Ce qui reste à faire ou à vérifier | [FEUILLE-DE-ROUTE.md](FEUILLE-DE-ROUTE.md) |
| Un mot que je ne connais pas | [GLOSSAIRE.md](GLOSSAIRE.md) |
| Ce qui a changé, version par version | [CHANGELOG.md](../CHANGELOG.md) |

## En une minute

```
core/                   le cœur : sources Zig, tests, compilation vers les 3 cibles
packages/audio-web/     @raucheacho/goul-audio-web     le .wasm, les AudioWorklets, l'API JS
packages/audio-native/  @raucheacho/goul-audio-native  le moteur natif Expo (Kotlin, Swift), cœur inclus
packages/talkie/        @raucheacho/goul-talkie        le talkie, sur le moteur natif
dist/                   (construit, jamais commité) libgoul-audio.so, GoulAudioCore.xcframework
docs/                   cette documentation
```

| Paquet | Qui l'utilise |
|---|---|
| `@raucheacho/goul-audio-web` | la console web de Goul, le dispatch de Livro, `@raucheacho/phono-web` (donc le dashboard Phono) |
| `@raucheacho/goul-audio-native` | `@raucheacho/phono-react-native` (donc l'app Phono), et sous le talkie |
| `@raucheacho/goul-talkie` | l'app mobile de Goul, l'app livreur de Livro |

Les trois paquets sortent **ensemble, à la même version**, par une étiquette
`vX.Y.Z` (voir [GUIDE-DEVELOPPEUR.md §7](GUIDE-DEVELOPPEUR.md#7-sortir-une-version)).

Le transport temps réel n'est pas ici : c'est [Konet](https://github.com/raucheacho/konet).
goul produit et consomme des trames ; ce qui les fait voyager est l'affaire de l'app.

## Les deux règles

1. **Un correctif du cœur ou du moteur se fait ici, jamais dans une app**, et
   aucune app n'en garde de copie. Il atteint les appels et le talkie d'un coup.
2. **Pas de métier dans goul.** Une capacité brute (mélanger N voix, choisir une
   sortie, signaler un appel entrant d'une autre app) a sa place ici ; *quand*
   s'en servir (lever la main dans un salon, l'écran éteint contre la joue,
   CallKit) appartient à l'app.
