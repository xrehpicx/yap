#!/usr/bin/env node
// Golden vectors for sealed iPhone Sync (E2EE v2), worked out without any of the Swift.
//
//   node scripts/phone-sync-e2ee-vectors.mjs
//
// prints the block that YapPhoneSyncE2EETests.swift (YapCore) and PhoneSyncE2EETests.swift
// (yap-helper) both hold. When it has to change, the wire format did: raise the version.
import { createCipheriv, createHash, createHmac, hkdfSync } from "node:crypto";

const DOMAIN = "yap.phone-sync.e2ee.v2";
const EPOCH = 1;
const TOKEN = "00112233445566778899aabbccddeeff102132435465768798a9bacbdcedfe0f";
const u16 = (n) => { const b = Buffer.alloc(2); b.writeUInt16BE(n); return b; };
const u32 = (n) => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };
const u64 = (n) => { const b = Buffer.alloc(8); b.writeBigUInt64BE(BigInt(n)); return b; };
const run = (from) => Buffer.from(Array.from({ length: 16 }, (_, i) => from + i));

const hkdf = (key, salt, info, bytes) => Buffer.from(hkdfSync("sha256", key, salt, info, bytes));
const root = createHash("sha256").update(TOKEN).digest();
const derive = (purpose, bytes) =>
  hkdf(root, Buffer.from(DOMAIN), Buffer.concat([Buffer.from(`${DOMAIN}/${purpose}`), u32(EPOCH)]), bytes);
const keyID = derive("key-id", 16);

function frame({ status = 0, headers = {}, body = "" }) {
  const names = Object.keys(headers).sort();
  return Buffer.concat([
    u16(status), u16(names.length),
    ...names.flatMap((name) => [name, headers[name]].flatMap((text) => {
      const bytes = Buffer.from(text);
      return [u16(bytes.length), bytes];
    })),
    Buffer.from(body),
  ]);
}

function seal(message) {
  const { direction, kind = 0, salt, instance, sequence, timestamp, method, target, requestSalt = Buffer.alloc(0) } = message;
  const name = direction === 1 ? "to-mac" : "to-phone";
  const fields = Buffer.concat([
    Buffer.from([2, direction, kind, 0]), u32(EPOCH), keyID, salt, instance, u64(sequence), u64(timestamp),
  ]);
  const context = Buffer.concat([
    Buffer.from(DOMAIN), fields,
    ...[Buffer.from(method), Buffer.from(target), requestSalt].flatMap((part) => [u32(part.length), part]),
  ]);
  const tag = createHmac("sha256", derive(`header/${name}`, 32)).update(context).digest();
  const key = hkdf(derive(`body/${name}`, 32), salt, Buffer.from(`${DOMAIN}/record`), 32);
  const cipher = createCipheriv("chacha20-poly1305", key, Buffer.concat([Buffer.alloc(4), u64(sequence)]), { authTagLength: 16 });
  cipher.setAAD(context);
  const body = Buffer.concat([cipher.update(frame(message)), cipher.final(), cipher.getAuthTag()]);
  return { header: Buffer.concat([fields, tag]), body };
}

const instance = run(0x40);
const at = 1_800_000_000_000;
const vectors = {
  request: {
    direction: 1, salt: run(0x10), instance, sequence: 7, timestamp: at, method: "POST", target: "/v1/sync",
    headers: { "content-type": "application/json" }, body: '{"text":"Pick up oat milk — 牛奶"}',
  },
  query: {
    direction: 1, salt: run(0x20), instance, sequence: 4_294_967_297, timestamp: at + 250, method: "GET",
    target: "/v1/remote/status?windowMinutes=30&includeCatchUp=true",
  },
  answer: {
    direction: 2, salt: run(0x30), instance, sequence: 0, timestamp: at + 40, method: "POST", target: "/v1/sync",
    requestSalt: run(0x10), status: 200,
    headers: { "cache-control": "no-store", "content-type": "application/json; charset=utf-8" }, body: '{"ok":true}',
  },
  resync: {
    direction: 2, kind: 1, salt: run(0x60), instance: run(0x50), sequence: 0, timestamp: at + 90_000, method: "GET",
    target: "/v1/remote/status?windowMinutes=30&includeCatchUp=true", requestSalt: run(0x20), status: 200,
  },
};

console.log("    // BEGIN GOLDEN VECTORS (scripts/phone-sync-e2ee-vectors.mjs)");
console.log(`    static let token = "${TOKEN}"`);
console.log(`    static let keyID = "${keyID.toString("hex")}"`);
for (const [name, message] of Object.entries(vectors)) {
  const { header, body } = seal(message);
  console.log(`    static let ${name}Header = "${header.toString("hex")}"`);
  console.log(`    static let ${name}Body = "${body.toString("hex")}"`);
}
console.log("    // END GOLDEN VECTORS");
