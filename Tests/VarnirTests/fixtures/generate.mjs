// Regenerates the cross-check fixtures from the reference's OWN libraries,
// so the Swift crypto is checked against them rather than against itself:
//   npm i @noble/post-quantum@0.7.1 @activeledger/sdk-web@2.6 @scure/bip32 bip39
//   node generate.mjs
// mldsa-vector.json: noble's ML-DSA-65 key pair from a fixed seed, and a
// hedged plus a deterministic signature. phrase-vectors.json: the keys the
// Activeledger SDK (ml-dsa-65) and BIP-32 master key (secp256k1) derive.
import {writeFileSync} from 'node:fs';
import {ml_dsa65} from '@noble/post-quantum/ml-dsa.js';
import {KeyHandler} from '@activeledger/sdk-web';
import {HDKey} from '@scure/bip32';
import * as bip39 from 'bip39';

const b64 = (u) => Buffer.from(u).toString('base64');
const hex = (u) => '0x' + Buffer.from(u).toString('hex');

const seed = new Uint8Array(32).fill(7);
const k = ml_dsa65.keygen(seed);
const msg = new TextEncoder().encode('{"a":1}');
writeFileSync('mldsa-vector.json', JSON.stringify({
  seed: b64(seed), pk: b64(k.publicKey), sk: b64(k.secretKey), msg: '{"a":1}',
  sig: b64(ml_dsa65.sign(msg, k.secretKey)),
  detSig: b64(ml_dsa65.sign(msg, k.secretKey, {extraEntropy: false})),
}) + '\n');

const kh = new KeyHandler();
const phrases = [
  'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about',
  'legal winner thank year wave sausage worth useful legal winner thank yellow',
  'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong',
];
const out = [];
for (const p of phrases) {
  const r = await kh.restoreBIP39Key('varnir', p, {type: 'ml-dsa-65'});
  const m = HDKey.fromMasterSeed(bip39.mnemonicToSeedSync(p));
  out.push({
    phrase: p,
    mlDsa65: {privateKey: `ml-dsa-65:${r.key.prv.pkcs8pem}:${r.key.pub.pkcs8pem}`, publicKey: `ml-dsa-65:${r.key.pub.pkcs8pem}`},
    secp256k1: {privateKey: hex(m.privateKey), publicKey: hex(m.publicKey)},
  });
}
writeFileSync('phrase-vectors.json', JSON.stringify(out) + '\n');
