#!/usr/bin/env node
// Golden vectors for Chats (YapMesh), worked out without any of the Swift.
//
//   node scripts/yap-mesh-vectors.mjs
//
// prints the block that YapMeshVectorTests.swift holds in YapCore and MeshTwinTests.swift in yap-helper.
// When it has to change, the format did: raise the version. CryptoKit's own signatures are different
// every time, so what is compared is what goes into them, and that Swift accepts these.
//
// The Noise code here is held to a published vector first, and stops when it does not give that one.
import assert from "node:assert/strict";
import {
  createCipheriv, createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync, sign,
} from "node:crypto";

const ID = "yap.yapper-id.v1", MESH = "yap.mesh.v1";
const cat = (...parts) => Buffer.concat(parts);
const hex = (text) => Buffer.from(text, "hex");
const label = (domain, purpose) => Buffer.from(`${domain}/${purpose}`);
const byte = (...values) => Buffer.from(values);
const u16 = (n) => { const b = Buffer.alloc(2); b.writeUInt16BE(n); return b; };
const u32 = (n) => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };
const u64 = (n) => { const b = Buffer.alloc(8); b.writeBigUInt64BE(BigInt(n)); return b; };
const long = (data) => cat(u32(data.length), data);
const short = (text) => { const b = Buffer.from(text); return cat(byte(b.length), b); };
const run = (from, count) => Buffer.from(Array.from({ length: count }, (_, i) => (from + i) & 255));
const sha = (...parts) => createHash("sha256").update(cat(...parts)).digest();
const mac = (key, ...parts) => createHmac("sha256", key).update(cat(...parts)).digest();
const hkdf = (secret, salt, info, count = 32) => Buffer.from(hkdfSync("sha256", secret, salt, info, count));
const mesh = (purpose, ...parts) => sha(label(MESH, purpose), ...parts);
const sorted = (a, b) => [a, b].sort(Buffer.compare);

const pkcs8 = { ed25519: "302e020100300506032b657004220420", x25519: "302e020100300506032b656e04220420" };
const privateKey = (kind, raw) =>
  createPrivateKey({ key: cat(hex(pkcs8[kind]), raw), format: "der", type: "pkcs8" });
const publicOf = (key) => createPublicKey(key).export({ format: "der", type: "spki" }).subarray(-32);
const x = (raw) => { const key = privateKey("x25519", raw); return { key, raw, pub: publicOf(key) }; };
const spki = (raw) => createPublicKey({ key: cat(hex("302a300506032b656e032100"), raw), format: "der", type: "spki" });
const dh = (mine, theirs) => diffieHellman({ privateKey: mine.key, publicKey: spki(theirs) });
const signFor = (purpose, key, message) => sign(null, cat(label(ID, purpose), message), key);
const seal = (key, nonce, associated, plain) => {
  const cipher = createCipheriv("chacha20-poly1305", key, nonce, { authTagLength: 16 });
  cipher.setAAD(associated);
  return cat(cipher.update(plain), cipher.final(), cipher.getAuthTag());
};

// MARK: Noise, XX with any pre-shared keys

function noise(secrets, prologue, a, b, payloads) {
  const name = Buffer.from(`Noise_XX${Object.keys(secrets).map((n) => `psk${n}`).join("+")}_25519_ChaChaPoly_SHA256`);
  let h = name.length <= 32 ? cat(name, Buffer.alloc(32 - name.length)) : sha(name), ck = h, k = null, n = 0;
  const mixHash = (data) => { h = sha(h, data); };
  const derive = (input, count) => {
    const temp = mac(ck, input), out = [];
    for (let i = 1; i <= count; i++) out.push(mac(temp, out.at(-1) ?? Buffer.alloc(0), byte(i)));
    return out;
  };
  const mixKey = (input) => { [ck, k] = derive(input, 2); n = 0; };
  const mixSecret = (at) => { if (secrets[at]) { const [c, t, key] = derive(secrets[at], 3); ck = c; mixHash(t); k = key; n = 0; } };
  const nonce = (count) => { const b = Buffer.alloc(12); b.writeBigUInt64LE(BigInt(count), 4); return b; };
  const encrypt = (plain) => { const out = k ? seal(k, nonce(n++), h, plain) : plain; mixHash(out); return out; };
  const ephemeral = (key) => { mixHash(key); if (Object.keys(secrets).length) mixKey(key); return key; };
  mixHash(prologue);
  mixSecret(0);
  const messages = [cat(ephemeral(a.e.pub), (mixSecret(1), encrypt(payloads[0])))];
  let second = ephemeral(b.e.pub);
  mixKey(dh(b.e, a.e.pub));
  second = cat(second, encrypt(b.s.pub));
  mixKey(dh(b.s, a.e.pub));
  mixSecret(2);
  messages.push(cat(second, encrypt(payloads[1])));
  let third = encrypt(a.s.pub);
  mixKey(dh(a.s, b.e.pub));
  mixSecret(3);
  messages.push(cat(third, encrypt(payloads[2])));
  const [first, other] = derive(Buffer.alloc(0), 2);
  const hash = h;
  payloads.slice(3).forEach((payload, i) =>
    messages.push(seal(i % 2 ? first : other, nonce(Math.floor(i / 2)), Buffer.alloc(0), payload)));
  return { messages, hash };
}

// From the cacophony vectors for Noise_XX_25519_ChaChaPoly_SHA256.
const noiseA = {
  s: x(hex("e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1")),
  e: x(hex("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a")),
};
const noiseB = {
  s: x(hex("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893")),
  e: x(hex("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b")),
};
const noisePayloads = ["Ludwig von Mises", "Murray Rothbard", "F. A. Hayek", "Carl Menger"].map((text) => Buffer.from(text));
assert.equal(
  noise({}, Buffer.from("John Galt"), noiseA, noiseB, noisePayloads).hash.toString("hex"),
  "c8e5f64e846193be2a834104c2a009868d6c9f3bd3c186299888b488b2f1f58e");
const psk0 = noise({ 0: run(0x70, 32) }, label(MESH, "link"), noiseA, noiseB, noisePayloads);

// MARK: Two people with a device each

function person(seed, { deviceID, signKey, box, kind, name, monogram }) {
  const derive = (purpose) => hkdf(seed, Buffer.from(ID), label(ID, purpose));
  const ik = privateKey("ed25519", derive("identity-sign")), dk = x(derive("discovery-agree"));
  const device = { id: deviceID, sign: privateKey("ed25519", signKey), signRaw: signKey, box: x(box) };
  const IK = publicOf(ik);
  const cardBody = cat(byte(1), IK, dk.pub, u32(1), byte(0), short(monogram), short(name), short(""));
  const certBody = cat(byte(1, kind), device.id, publicOf(device.sign), device.box.pub, u64(at), u64(at + 365 * 86400));
  return {
    seed, ik, dk, IK, device, card: cat(cardBody, signFor("card", ik, cardBody)),
    cert: cat(certBody, signFor("device-cert", ik, cat(IK, certBody))),
  };
}
const at = 1_800_000_000, now = at * 1000;
const ada = person(run(0x01, 32), {
  deviceID: run(0xa0, 16), signKey: run(0x21, 32), box: run(0x61, 32), kind: 1, name: "Ada", monogram: "A" });
const ben = person(run(0x81, 32), {
  deviceID: run(0xb0, 16), signKey: run(0x31, 32), box: run(0x91, 32), kind: 2, name: "Ben", monogram: "B" });

const pair = hkdf(dh(ada.dk, ben.dk.pub), Buffer.from(ID), cat(label(ID, "contact-pair"), ...sorted(ada.dk.pub, ben.dk.pub)));
const linkSecret = hkdf(pair, Buffer.from(MESH), label(MESH, "link-psk"));
const hint = mac(linkSecret, label(MESH, "link-hint"), noiseA.e.pub).subarray(0, 4);
const conversation = mesh("direct", ...sorted(ada.IK, ben.IK)).subarray(0, 16);

// MARK: An op

const epoch = BigInt(at - 1_577_836_800);
const prev = [run(0x10, 16), run(0x20, 16)];
const text = cat(Buffer.alloc(16), Buffer.from("On my way — 牛"));
// What is signed holds the mark of the body, and the body follows with its salt: it can be taken out.
const salt = run(0xc0, 16);
const mark = (body) => mesh("body", salt, body);
const opSigned = cat(
  byte(2, 1), conversation, ada.device.id, u64((epoch << 32n) | 3n), u64((BigInt(now) << 16n) | 7n), u64(5), byte(2), ...prev, mark(text));
const opFront = cat(opSigned, signFor("mesh-op", ada.device.sign, opSigned));
const op = cat(opFront, byte(1), salt, long(text)), strippedOp = cat(opFront, byte(0));
const opID = mesh("op", opSigned).subarray(0, 16);

// MARK: A session, and an envelope each way

const session = { E: x(run(0x41, 32)), first: x(run(0x51, 32)), reply: x(run(0x11, 32)) };
const ends = (a, b) => cat(a.IK, b.IK, a.device.id, b.device.id);
const root0 = hkdf(
  cat(dh(ada.device.box, ben.device.box.pub), dh(session.E, ben.device.box.pub)), Buffer.from(MESH),
  cat(label(MESH, "session"), ends(ada, ben), session.E.pub));
const sessionID = mesh("session-id", ends(ada, ben), session.E.pub).subarray(0, 8);
const step = (root, secret) => { const out = hkdf(secret, root, label(MESH, "ratchet"), 64); return [out.subarray(0, 32), out.subarray(32)]; };
const [root1, chain1] = step(root0, dh(session.first, ben.device.box.pub));
const [, chain2] = step(root1, dh(session.reply, session.first.pub));

const expires = now + 30 * 86400_000;
const route = (device) => mesh("route", device, u64(Math.floor(now / (7 * 86400_000)))).subarray(0, 8);
const pad = (content) => {
  const size = [256, 1024, 4096, 16384, 65536].find((size) => content.length + 4 <= size);
  return cat(long(content), Buffer.alloc(size - content.length - 4));
};
function envelope(from, to, opening, header, key, content) {
  const front = cat(byte(1, opening ? 3 : 1), route(to.device.id), u64(expires), ...(opening ? [opening, from.cert] : []), header);
  return cat(front, seal(key, Buffer.alloc(12), cat(front, ends(from, to)), pad(content)));
}
const content = (author, op) => cat(byte(1), long(Buffer.alloc(0)), long(author.cert), op);
const first = envelope(
  ada, ben, session.E.pub, cat(sessionID, session.first.pub, u32(0), u32(0)), mac(chain1, byte(1)), content(ada, op));
const replyText = cat(opID, Buffer.from("Bring the tripod"));
const replySigned = cat(
  byte(2, 1), conversation, ben.device.id, u64((epoch << 32n) | 1n), u64(BigInt(now) << 16n), u64(6), byte(1), opID, mark(replyText));
const reply = cat(replySigned, signFor("mesh-op", ben.device.sign, replySigned), byte(1), salt, long(replyText));
const second = envelope(ben, ada, null, cat(sessionID, session.reply.pub, u32(0), u32(0)), mac(chain2, byte(1)), content(ben, reply));
const envelopeID = mesh("envelope", first).subarray(0, 12);

// MARK: A file in two pieces, and what is said of it

const blobKey = run(0xd0, 32), blobID = run(0xe0, 16);
const file = Buffer.from(Array.from({ length: 65_536 + 5 }, (_, i) => (i * 7) & 255));
const piece = (index, last) => seal(
  blobKey, cat(u32(0), u64(index)), cat(label(MESH, "blob"), blobID, u32(index), byte(last ? 1 : 0)),
  file.subarray(index * 65_536, (index + 1) * 65_536));
const pieces = [piece(0, false), piece(1, true)];
// 48 bars of five bits: 0, 1, 2… and again from 0 after 31.
const bars = Array.from({ length: 48 }, (_, i) => (i % 32).toString(2).padStart(5, "0")).join("");
const waveform = Buffer.from(bars.match(/.{8}/g).map((bits) => parseInt(bits, 2)));
const transcript = cat(short("en"), short("Parakeet"), u16(2), byte(0), long(Buffer.from("Bring the tripod")), byte(255), long(Buffer.from("Yes")));
const attachment = cat(
  byte(1), blobID, byte(4), u32(file.length), sha(...pieces), blobKey, short("audio/aac"), u32(0), u32(0), u32(12_500),
  long(Buffer.alloc(0)), long(waveform), long(transcript), ada.IK, byte(5), u64(now), byte(1), short("Trip planning"),
  u32(40_000), u32(52_500), byte(3), byte(2), short("Ada"), short("Ben"), u64(now + 86400_000), byte(0));

const rosterSigned = cat(byte(1), ada.IK, u32(at / 60), byte(1), ada.cert, byte(1), u64(BigInt(now) << 16n));
const roster = cat(rosterSigned, signFor("mesh-roster", ada.ik, rosterSigned));
const receiptSigned = cat(byte(1), ben.device.id, u16(1), envelopeID, u64(now));
const receipt = cat(receiptSigned, signFor("mesh-receipt", ben.device.sign, receiptSigned));
const resetSigned = cat(byte(1), ben.device.id, sessionID, envelopeID, u64(now));
const reset = cat(resetSigned, signFor("mesh-reset", ben.device.sign, resetSigned));

const deviceKeys = (who) => cat(who.device.id, who.device.signRaw, who.device.box.raw);
const vectors = {
  adaSeed: ada.seed, benSeed: ben.seed, adaDevice: deviceKeys(ada), benDevice: deviceKeys(ben),
  adaCard: ada.card, benCard: ben.card, adaCert: ada.cert, benCert: ben.cert,
  linkSecret, linkHint: hint, conversation, op, opID, strippedOp, attachment, blobPiece: pieces[1], blobDigest: sha(...pieces), route: route(ben.device.id), sessionID,
  firstEnvelope: first, firstEnvelopeID: envelopeID, replyEnvelope: second, roster, receipt, reset,
  noiseSecret: run(0x70, 32), noise1: psk0.messages[0], noise2: psk0.messages[1], noise3: psk0.messages[2], noise4: psk0.messages[3],
  noiseHash: psk0.hash,
};
console.log("    // BEGIN GOLDEN VECTORS");
console.log("    // From scripts/yap-mesh-vectors.mjs. The same block is in both packages.");
console.log("    private enum Golden {");
console.log(`        static let at: TimeInterval = ${at}`);
for (const [name, value] of Object.entries(vectors)) console.log(`        static let ${name} = "${value.toString("hex")}"`);
console.log("    }");
console.log("    // END GOLDEN VECTORS");
