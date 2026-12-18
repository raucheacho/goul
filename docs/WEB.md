# Le paquet web (`packages/audio-web`)

`@raucheacho/goul-audio-web` : le cœur compilé en WebAssembly, les deux
AudioWorklets qui le font tourner, et une API JavaScript pour s'en servir hors du
fil audio (tests, outils, Node.js).

## 1. Les fichiers

```
packages/audio-web/
├── assets/
│   ├── goul-audio.wasm         le cœur (construit par make -C core wasm, jamais commité)
│   └── goul-ptt-worklets.js    goul-capture et goul-playback, en JavaScript brut
├── src/index.ts                GoulAudio, AudioError, MAX_VOICES (compilé par tsup → dist/)
└── test/package.test.mjs       le paquet et ses worklets
```

Les consommateurs : la console web de Goul, le dispatch de Livro,
`@raucheacho/phono-web`. Chacun copie les deux fichiers de `assets/` dans son
dossier public avant `dev` et `build` (un AudioWorklet se charge par une
adresse, pas par un import).

## 2. Les worklets

Un AudioWorklet tourne sur le fil de rendu audio, la seule horloge qui compte :
`process()` est appelé tous les 128 échantillons quoi que fasse la page. Le
tampon de lecture vit donc là, tiré par cette horloge : un `setInterval`
dériverait justement quand la page est chargée.

- **Le module arrive en octets**, compilé dans chaque worklet. Pas en
  `WebAssembly.Module` : un Module ne se sérialise que dans un même groupe
  d'agents, et un worklet est le sien ; l'envoi est jeté **sans erreur**. Et
  `fetch` n'existe pas dans un worklet : c'est la page qui charge les octets.
- **128 contre 960** : un quantum de rendu fait 128 échantillons, une trame Opus
  960. Ils ne se divisent pas ; chaque processeur comble l'écart avec un petit
  réservoir. Le reste de la dernière trame est vidé à la réouverture.
- **48 kHz obligatoire.** Rien ne rééchantillonne. Un `AudioContext` laissé à
  44,1 kHz (souvent le cas sous Windows) donnerait une voix aiguë qui dérive :
  les worklets refusent de démarrer et répondent `{ type: "error", message }`.
  Toujours `new AudioContext({ sampleRate: 48000 })`.

### Le protocole

Documenté en tête de `assets/goul-ptt-worklets.js` (la référence). En bref :

| Sens | Message |
|---|---|
| page → les deux | `{ type: "init", bytes }` |
| worklet → page | `{ type: "ready" }`, `{ type: "error", code }` (code du cœur), `{ type: "error", message }` |
| page → capture | `{ type: "start", streamId, bitrate }`, `{ type: "stop" }` |
| capture → page | `{ type: "frame", frame }` toutes les 20 ms |
| page → lecture | `{ type: "open", targetMs, maxMs }` ou avec `voices` (1 à 16) ; `{ type: "frame", frame }` ; `{ type: "end" }` ou `{ type: "end", streamId }` ; `{ type: "stats" }` ; `{ type: "close" }` |
| lecture → page | `{ type: "stats", values }`, `{ type: "speakers", ids }` (avec `voices`, à chaque changement) |

## 3. L'API JavaScript (`src/index.ts`)

```js
import { GoulAudio } from "@raucheacho/goul-audio-web";
const audio = await GoulAudio.instantiate(bytes);
```

| Méthodes | Rôle |
|---|---|
| `openSender(streamId, bitrate)`, `encode(pcm)`, `closeSender()` | 960 échantillons int16 → une trame |
| `openReceiver({ targetMs, maxMs })`, `push(frame)`, `pull()`, `endStream()`, `closeReceiver()`, `stats()` | Une voix ; `pull()` rend 960 échantillons ou `null` |
| `openMix({ voices, targetMs, maxMs })`, `pushMix`, `pullMix`, `endMixStream(id?)`, `speakers()`, `mixStats()`, `closeMix()` | Plusieurs voix |

Les codes négatifs du cœur deviennent des `AudioError` (argument invalide, appel
hors séquence, erreur du codec, mémoire insuffisante).

C'est aussi l'outil des tests de bout en bout : un pair Node.js qui encode un son
avec `GoulAudio` et décode ce que le téléphone envoie (voir
[TESTING.md §3](TESTING.md#3-le-test-de-bout-en-bout-sur-un-vrai-téléphone)).

> ⚠️ `src/index.ts` et le worklet font la **même** discipline de pointeurs, l'un
> en TypeScript, l'autre en JavaScript brut (un worklet ne charge pas de module
> bundlé). Quand l'ABI change, les deux changent.

## 4. Développer

```bash
make -C core wasm          # → assets/goul-audio.wasm
cd packages/audio-web
npm ci
npm run typecheck && npm run build && npm test
```
