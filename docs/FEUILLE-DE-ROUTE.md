# Feuille de route

État au 18/12/2026, version 2.0.0 publiée.

## À vérifier sur un vrai appareil

La 2.0.0 a été testée de bout en bout sur un Samsung SCV43 (Android 10, sans
AGC) pour Goul, Livro et Phono (talkie, appel, vocaux), avec casque filaire et
Bluetooth. Pas encore vérifié avec le moteur final :

| Quoi | Pourquoi ça compte |
|---|---|
| **iPhone réel** | Le Swift n'a été compilé que pour le simulateur depuis la 2.0 |
| **Un Android avec AGC** | Le code y garde la voie d'avant, mais rien n'a été mesuré |
| **Le mode musique** (talkie, casque Bluetooth) | Repris tel quel, pas retesté avec le moteur final |
| **Le bouton haut-parleur d'un appel Phono** (`loudspeaker`) | Changé (un casque passe devant), pas retesté depuis |

La méthode : [TESTING.md §3](TESTING.md#3-le-test-de-bout-en-bout-sur-un-vrai-téléphone).

## À faire

1. **Publier les SDK de Phono** sur goul 2.0 : `phono-web` 0.3.1, puis
   `phono-react-native` 0.2.0 (dans le dépôt phono : `bun run release web patch`,
   puis `bun run release rn minor`). Bloqué le 18/12/2026 par la facturation
   GitHub (les workflows ne démarrent pas).
2. **Le talkie de Phono** : lui donner le mode musique et le bip de goul-talkie,
   par une option de goul-talkie qui laisse l'app choisir la sortie (Phono ne
   veut pas forcément le haut-parleur).
3. **Goul et Livro sur les SDK de Phono**, une fois ceux-ci stables : la chaîne
   deviendra goul → SDK Phono → Goul et Livro. Leur `ptt.tsx` (encore copié de
   l'un à l'autre) disparaîtra alors au profit du SDK.
4. **Un salon audio** (type Spaces) : le cœur et le moteur savent déjà mélanger
   16 voix (`voices`) ; c'est l'orchestration qui reste à écrire, dans l'app qui
   le voudra (Phono en premier).

## Les docs des apps qui parlent de goul

À relire quand l'API ou le comportement de goul change (règle : aucun client ni
aucune doc laissés en retard).

| Dépôt | Pages |
|---|---|
| `goul_plateform` | `README.md`, `apps/mobile/README.md`, `docs/00-overview.md`, `docs/01-getting-started.md`, `docs/02-architecture/README.md`, `docs/02-architecture/goul-audio.md` (renvoi vers cette doc), `docs/02-architecture/mobile.md` (§7.1, §9), `docs/02-architecture/console-web.md`, `docs/03-codebase-guide/arborescence.md`, `docs/05-workflows.md` (§7), `docs/06-deployment.md`, `docs/07-glossary.md` |
| `livro-plateform` | `README.md`, `apps/livro-driver/README.md`, `apps/dispatch/README.md`, `docs/ARCHITECTURE.md` (§4), `docs/GUIDE-DEVELOPPEUR.md` |
| `phono` | `docs/GUIDE-DEVELOPPEUR.md` (§7), `docs/TECHNICAL_DECISIONS.md`, `docs/FRONTEND.md`, `docs/ARCHITECTURE.md`, `docs/TEMPS-REEL.md`, `docs/TESTING.md`, `docs/GLOSSAIRE.md`, `docs/FEUILLE-DE-ROUTE.md`, `packages/phono-react-native/README.md`, `packages/phono-web/README.md`, `apps/doc-site/content/sdks/web.mdx` |

Pour les retrouver : `grep -rn "goul-audio\|goul-talkie\|GoulAudio" --include=*.md --include=*.mdx`.
