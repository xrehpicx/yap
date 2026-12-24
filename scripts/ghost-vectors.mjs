#!/usr/bin/env node
// Golden vectors for a Ghost Mode frame, worked out without any of the Swift.
//
//   node scripts/ghost-vectors.mjs
//
// prints what YapGhostTests.swift (YapCore) and GhostTests.swift (yap-helper) both hold. When it
// has to change, the wire format did: raise the version.
import { createHash, createHmac, hkdfSync } from "node:crypto";

const DOMAIN = "yap.ghost.v1";
const TOKENS = ["ghost-token-a", "ghost-token-b"];
const NONCE = Buffer.from(Array.from({ length: 16 }, (_, i) => i));
const FILLER = Buffer.alloc(8, 0xee);

const root = (token) => createHash("sha256").update(token).digest();
const key = (token) => Buffer.from(hkdfSync("sha256", root(token), DOMAIN, "own-device", 32));
const tag = (token) =>
  createHmac("sha256", key(token)).update(`${DOMAIN}/own`).update(NONCE).digest().subarray(0, 8);

const frame = (active) =>
  Buffer.concat([Buffer.from([1, active ? 1 : 0]), NONCE, ...TOKENS.map(tag), FILLER, FILLER]).toString("hex");

console.log("tokens     ", TOKENS.join(" "));
console.log("tokenHashes", TOKENS.map((token) => root(token).toString("hex")).join(" "));
console.log("active     ", frame(true));
console.log("ending     ", frame(false));
