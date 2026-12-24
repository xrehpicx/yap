#!/usr/bin/env node
// Golden vectors for Yapper ID, worked out without any of the Swift.
//
//   node scripts/yapper-id-vectors.mjs
//
// prints the block that YapperIDTests.swift holds in YapCore and in yap-helper. When it has to
// change, the format did: raise the version. CryptoKit's own signatures are different every time,
// so what is compared is what goes into them, and that Swift accepts these.
import {
  createCipheriv, createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync, pbkdf2Sync, sign,
} from "node:crypto";

const DOMAIN = "yap.yapper-id.v1";
const label = (purpose) => Buffer.from(`${DOMAIN}/${purpose}`);
const u32 = (n) => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };
const u64 = (n) => { const b = Buffer.alloc(8); b.writeBigUInt64BE(BigInt(n)); return b; };
const run = (from, count) => Buffer.from(Array.from({ length: count }, (_, i) => (from + i) & 255));
const short = (text) => { const b = Buffer.from(text); return Buffer.concat([Buffer.from([b.length]), b]); };
const derive = (secret, purpose, context = Buffer.alloc(0)) =>
  Buffer.from(hkdfSync("sha256", secret, Buffer.from(DOMAIN), Buffer.concat([label(purpose), context]), 32));
const hash = (purpose, ...parts) => createHash("sha256").update(Buffer.concat([label(purpose), ...parts])).digest();

// The fixed beginnings of a raw private key as PKCS #8 has it.
const pkcs8 = { ed25519: "302e020100300506032b657004220420", x25519: "302e020100300506032b656e04220420" };
const privateKey = (kind, raw) =>
  createPrivateKey({ key: Buffer.concat([Buffer.from(pkcs8[kind], "hex"), raw]), format: "der", type: "pkcs8" });
const publicKey = (key) => createPublicKey(key).export({ format: "der", type: "spki" }).subarray(-32);

function person(seed) {
  const ik = privateKey("ed25519", derive(seed, "identity-sign"));
  const dk = privateKey("x25519", derive(seed, "discovery-agree"));
  return { seed, ik, dk, IK: publicKey(ik), DK: publicKey(dk), ODK: derive(seed, "own-devices") };
}
const signFor = (purpose, key, message) => sign(null, Buffer.concat([label(purpose), message]), key);

function card(who, { revision, color, monogram, name, tagline }) {
  const body = Buffer.concat([
    Buffer.from([1]), who.IK, who.DK, u32(revision), Buffer.from([color]), short(monogram), short(name), short(tagline),
  ]);
  return Buffer.concat([body, signFor("card", who.ik, body)]);
}

function moved(from, to, at) {
  const body = Buffer.concat([Buffer.from([1]), from.IK, to.IK, u64(at)]);
  return Buffer.concat([body, signFor("moved-from", from.ik, body), signFor("moved-to", to.ik, body)]);
}

function deviceCert(who, { kind, deviceID, sign: signKey, box, issued, expires }) {
  const body = Buffer.concat([Buffer.from([1, kind]), deviceID, signKey, box, u64(issued), u64(expires)]);
  return Buffer.concat([body, signFor("device-cert", who.ik, Buffer.concat([who.IK, body]))]);
}

const sorted = (a, b) => [a, b].sort(Buffer.compare);
function tag(key, sender, token, bucket) {
  const message = Buffer.concat([label("tag"), sender, u32(token.length), token, u64(bucket)]);
  return createHmac("sha256", key).update(message).digest().subarray(0, 4);
}

const ada = person(run(0x01, 32));
const ben = person(run(0x81, 32));
const cat = person(run(0x41, 32));
const at = 1_800_000_000;

const pair = derive(
  diffieHellman({ privateKey: ada.dk, publicKey: createPublicKey(ben.dk) }), "contact-pair", Buffer.concat(sorted(ada.DK, ben.DK)));
const token = Buffer.from("yap-0a1b2c3d4e");
const bucket = Math.floor(at / 600);

const adaCard = card(ada, { revision: 7, color: 2, monogram: "AL", name: "Ada Lövelace", tagline: "Notes on engines — 牛" });
const benCard = card(ben, { revision: 1, color: 0, monogram: "B", name: "Ben", tagline: "" });
const catCard = card(cat, { revision: 9, color: 5, monogram: "AL", name: "Ada Lövelace", tagline: "" });
const move = moved(ada, cat, at);
const share = Buffer.concat([Buffer.from("M"), Buffer.from([1]), move, catCard]);

const deviceSign = privateKey("ed25519", run(0x21, 32));
const deviceBox = privateKey("x25519", run(0x61, 32));
const cert = deviceCert(ada, {
  kind: 1, deviceID: run(0xa0, 16), sign: publicKey(deviceSign), box: publicKey(deviceBox), issued: at, expires: at + 365 * 86400,
});

const passphrase = "correct horse battery";
const iterations = 600_000;
const salt = run(0x10, 16);
const nonce = run(0x30, 12);
const header = Buffer.concat([Buffer.from([1]), u32(iterations), salt]);
const kitKey = derive(pbkdf2Sync(passphrase, salt, iterations, 32, "sha256"), "recovery-kit");
const cipher = createCipheriv("chacha20-poly1305", kitKey, nonce, { authTagLength: 16 });
cipher.setAAD(Buffer.concat([label("recovery-kit"), header]));
const kit = Buffer.concat([header, nonce, cipher.update(Buffer.concat([ada.seed, adaCard])), cipher.final(), cipher.getAuthTag()]);

const safety = hash("safety-code", ...sorted(ada.IK, ben.IK));
const safetyCode = [0, 1, 2, 3].map((g) => String(safety.readBigUInt64BE(g * 8) % 100000n).padStart(5, "0")).join(" ");
const badge = hash("badge", ada.IK);
const bits = badge.readUInt16BE(0);
const cells = Array.from({ length: 25 }, (_, i) => {
  const row = Math.floor(i / 5), column = i % 5;
  return (bits >> (row * 3 + Math.min(column, 4 - column))) & 1;
}).join("");
const phone = publicKey(privateKey("x25519", run(0x51, 32)));
const mac = publicKey(privateKey("x25519", run(0x71, 32)));
const code = String(hash("handoff-code", phone, mac, run(0xc0, 16)).readBigUInt64BE(0) % 10000n).padStart(4, "0");

const vectors = {
  adaSeed: ada.seed, benSeed: ben.seed, catSeed: cat.seed,
  adaIdentity: ada.IK, adaDiscovery: ada.DK, adaOwnDevices: ada.ODK, adaID: hash("id", ada.IK).subarray(0, 16),
  adaCard, benCard, moved: move, movedShare: share, deviceCert: cert,
  pairKey: pair, tagFromAda: tag(pair, ada.IK, token, bucket), tagFromBen: tag(pair, ben.IK, token, bucket),
  ownDeviceTag: tag(ada.ODK, Buffer.alloc(0), token, bucket), recoveryKit: kit,
};
console.log("    // BEGIN GOLDEN VECTORS");
console.log("    // From scripts/yapper-id-vectors.mjs. The same block is in both packages.");
console.log("    private enum Golden {");
console.log(`        static let at: TimeInterval = ${at}`);
console.log(`        static let token = "${token}"`);
console.log(`        static let passphrase = "${passphrase}"`);
console.log(`        static let link = "yap://id/${adaCard.toString("base64url")}"`);
console.log(`        static let safetyCode = "${safetyCode}"`);
console.log(`        static let badge = "${cells}"`);
console.log(`        static let handoffCode = "${code}"`);
for (const [name, value] of Object.entries(vectors)) console.log(`        static let ${name} = "${value.toString("hex")}"`);
console.log("    }");
console.log("    // END GOLDEN VECTORS");
