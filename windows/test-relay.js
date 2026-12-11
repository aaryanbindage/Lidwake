// Plays the browser against a LidWake relay, with the same WebCrypto AES-GCM wire
// format as remote/index.html, to check a Windows lidwaked end to end.
// Used by windows/test.ps1:  node windows/test-relay.js RELAY_URL DEVICE_ID KEY
'use strict';
const { webcrypto } = require('crypto');
const subtle = webcrypto.subtle;
const [relay, device, keyText] = process.argv.slice(2);
let fails = 0;
const check = (name, ok, detail = '') => {
  console.log(`${ok ? 'PASS' : 'FAIL'}  relay: ${name}${ok ? '' : ' ' + detail}`);
  if (!ok) fails++;
};
const b64url = (s) => Buffer.from(s.replace(/-/g, '+').replace(/_/g, '/'), 'base64');

async function seal(key, obj) {
  const iv = webcrypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await subtle.encrypt({ name: 'AES-GCM', iv }, key, Buffer.from(JSON.stringify(obj))));
  return Buffer.concat([Buffer.from(iv), Buffer.from(ct)]).toString('base64');
}
async function unseal(key, text) {
  const data = Buffer.from(text, 'base64');
  const plain = await subtle.decrypt({ name: 'AES-GCM', iv: data.subarray(0, 12) }, key, data.subarray(12));
  return JSON.parse(Buffer.from(plain).toString('utf8'));
}
async function post(data) {
  const res = await fetch(`${relay}/api/${device}`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ data }),
  });
  return { status: res.status, body: await res.json().catch(() => ({})) };
}
async function call(key, method, path, body) {
  const nonce = Buffer.from(webcrypto.getRandomValues(new Uint8Array(16))).toString('base64');
  const data = await seal(key, { nonce, ts: Date.now(), method, path, body: body || {} });
  const res = await post(data);
  if (res.status !== 200) return { relayStatus: res.status, error: res.body.error, data };
  const reply = await unseal(key, res.body.data);
  return { ...reply, nonceOk: reply.nonce === nonce, data };
}

(async () => {
  const key = await subtle.importKey('raw', b64url(keyText), 'AES-GCM', false, ['encrypt', 'decrypt']);
  // The PC may still be connecting: retry status for a while.
  let s;
  for (let i = 0; i < 20; i++) {
    s = await call(key, 'GET', '/api/status');
    if (s.status === 200) break;
    await new Promise((r) => setTimeout(r, 1500));
  }
  check('status through the relay', s.status === 200 && s.nonceOk && s.body.os === 'windows', JSON.stringify(s));
  const started = await call(key, 'POST', '/api/start', { args: ['--for', '1h', '--then', 'none'] });
  check('start through the relay', started.status === 200 && started.body.active === true, JSON.stringify(started));
  const replay = await post(started.data);
  check('replayed request refused', replay.status === 400 && /expired/.test(replay.body.error || ''), JSON.stringify(replay));
  const wrongKey = await subtle.importKey('raw', webcrypto.getRandomValues(new Uint8Array(32)), 'AES-GCM', false, ['encrypt']);
  const forged = await post(await seal(wrongKey, { nonce: 'x', ts: Date.now(), method: 'POST', path: '/api/stop', body: {} }));
  check('wrong key refused', forged.status === 400 && /out of date/.test(forged.body.error || ''), JSON.stringify(forged));
  const cmd = await call(key, 'POST', '/api/add', { args: ['--cmd', 'calc'] });
  check('--cmd refused remotely', cmd.status === 400, JSON.stringify(cmd));
  const stopped = await call(key, 'POST', '/api/stop', {});
  check('stop through the relay', stopped.status === 200 && stopped.body.active === false, JSON.stringify(stopped));
  process.exit(fails ? 1 : 0);
})().catch((e) => { console.log('FAIL  relay: ' + e.stack); process.exit(1); });
