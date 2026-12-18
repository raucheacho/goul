/**
 * Le paquet tel qu'une app le reçoit : `dist/` construit, `assets/` à servir.
 * `npm run build` et `make -C ../../core wasm` d'abord.
 */

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { GoulAudio } from "../dist/index.js";

const asset = (name) => fileURLToPath(new URL(`../assets/${name}`, import.meta.url));

test("un aller-retour par l'API du paquet", async () => {
  const audio = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  audio.openSender(42);
  audio.openReceiver({ targetMs: 40, maxMs: 400 });

  let played = 0;
  for (let i = 0; i < 20; i++) {
    const pcm = new Int16Array(960);
    for (let s = 0; s < pcm.length; s++) pcm[s] = Math.round(Math.sin((i * 960 + s) / 17) * 8000);
    audio.push(audio.encode(pcm).slice());
    if (audio.pull()) played++;
  }
  assert.equal(played, 19);
  assert.equal(audio.stats().received, 20);
  audio.closeSender();
  audio.closeReceiver();
});

test("les worklets sont livrés, sous les noms que les apps enregistrent", async () => {
  const source = await readFile(asset("goul-ptt-worklets.js"), "utf8");
  assert.match(source, /registerProcessor\("goul-capture"/);
  assert.match(source, /registerProcessor\("goul-playback"/);
});

/**
 * Charge les worklets dans un faux AudioWorkletGlobalScope, à `rate` Hz.
 * Rend les processeurs enregistrés, et un port par instance pour lire leurs messages.
 */
async function worklets(rate) {
  const { runInNewContext } = await import("node:vm");
  const source = await readFile(asset("goul-ptt-worklets.js"), "utf8");
  const processors = {};
  class AudioWorkletProcessor {
    constructor() {
      this.sent = [];
      this.port = { postMessage: (m) => this.sent.push(m), onmessage: null };
    }
  }
  runInNewContext(source, {
    AudioWorkletProcessor,
    registerProcessor: (name, cls) => (processors[name] = cls),
    sampleRate: rate,
    WebAssembly,
  });
  return processors;
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 50));

test("les worklets refusent un AudioContext qui n'est pas à 48 kHz", async () => {
  const { "goul-playback": Playback } = await worklets(44100);
  const node = new Playback();
  const bytes = await readFile(asset("goul-audio.wasm"));
  node.port.onmessage({ data: { type: "init", bytes } });
  await settle();
  assert.equal(node.sent.length, 1);
  assert.equal(node.sent[0].type, "error");
  assert.match(node.sent[0].message, /48000/);
});

test("une transmission courte sort du worklet de lecture à la fin", async () => {
  const { "goul-playback": Playback } = await worklets(48000);
  const node = new Playback();
  node.port.onmessage({ data: { type: "init", bytes: await readFile(asset("goul-audio.wasm")) } });
  await settle();
  assert.deepEqual(node.sent.map((m) => m.type), ["ready"]);

  // Trois trames (60 ms), sous la cible de 120 ms, puis la fin de la transmission.
  const audio = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  audio.openSender(7);
  node.port.onmessage({ data: { type: "open", targetMs: 120, maxMs: 400 } });
  for (let i = 0; i < 3; i++) {
    const pcm = new Int16Array(960).map((_, s) => Math.round(Math.sin((i * 960 + s) / 17) * 8000));
    node.port.onmessage({ data: { type: "frame", frame: audio.encode(pcm).slice() } });
  }
  node.port.onmessage({ data: { type: "end" } });

  // 2880 échantillons à rendre, par quanta de 128 : tous doivent porter du son.
  let voiced = 0;
  const out = new Float32Array(128);
  for (let q = 0; q < Math.ceil(2880 / 128) + 4; q++) {
    node.process([], [[out]]);
    voiced += out.filter((v) => v !== 0).length;
  }
  assert.ok(voiced > 2700, `${voiced} échantillons joués sur 2880`);
});

test("le worklet de lecture mélange plusieurs voix et dit qui parle", async () => {
  const { "goul-playback": Playback } = await worklets(48000);
  const node = new Playback();
  node.port.onmessage({ data: { type: "init", bytes: await readFile(asset("goul-audio.wasm")) } });
  await settle();

  // Deux téléphones, chacun son module.
  const alice = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  const bob = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  alice.openSender(101);
  bob.openSender(202);

  node.port.onmessage({ data: { type: "open", targetMs: 40, maxMs: 400, voices: 4 } });
  const out = new Float32Array(128);
  for (let i = 0; i < 20; i++) {
    for (const [who, pitch] of [[alice, 17], [bob, 7]]) {
      const pcm = new Int16Array(960).map((_, s) => Math.round(Math.sin((i * 960 + s) / pitch) * 6000));
      node.port.onmessage({ data: { type: "frame", frame: who.encode(pcm).slice() } });
    }
    for (let q = 0; q < 8; q++) node.process([], [[out]]);
  }

  const reports = node.sent.filter((m) => m.type === "speakers").map((m) => Array.from(m.ids));
  assert.ok(reports.some((ids) => ids.length === 2 && ids.includes(101) && ids.includes(202)), JSON.stringify(reports));

  // Bob s'arrête : le prochain rapport ne nomme plus qu'Alice.
  node.port.onmessage({ data: { type: "end", streamId: 202 } });
  for (let i = 20; i < 40; i++) {
    const pcm = new Int16Array(960).map((_, s) => Math.round(Math.sin((i * 960 + s) / 17) * 6000));
    node.port.onmessage({ data: { type: "frame", frame: alice.encode(pcm).slice() } });
    for (let q = 0; q < 8; q++) node.process([], [[out]]);
  }
  const last = node.sent.filter((m) => m.type === "speakers").at(-1);
  assert.deepEqual(Array.from(last.ids), [101]);
});

test("l'API mélange plusieurs voix", async () => {
  const room = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  const alice = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  const bob = await GoulAudio.instantiate(await readFile(asset("goul-audio.wasm")));
  alice.openSender(1);
  bob.openSender(2);
  room.openMix({ voices: 2, targetMs: 40 });

  let both = 0;
  for (let i = 0; i < 20; i++) {
    const pcm = new Int16Array(960).map((_, s) => Math.round(Math.sin((i * 960 + s) / 11) * 6000));
    room.pushMix(alice.encode(pcm).slice());
    room.pushMix(bob.encode(pcm).slice());
    if (room.pullMix() && room.speakers().length === 2) both++;
  }
  assert.ok(both >= 15);
  assert.equal(room.mixStats().received, 40);
  room.endMixStream();
  room.closeMix();
});
