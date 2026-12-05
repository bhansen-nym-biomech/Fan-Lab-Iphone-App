import { createHash, createHmac, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import express from 'express';
import { Storage } from '@google-cloud/storage';
import { GoogleAuth } from 'google-auth-library';
import { verifyAttestation } from 'node-app-attest';

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '64kb' }));
app.use((req, res, next) => { res.set('Cache-Control', 'no-store'); next(); });
const storage = new Storage();
const bucket = storage.bucket(process.env.CAPTURE_BUCKET);
const registry = storage.bucket(process.env.ENROLLMENT_BUCKET);
const google = new GoogleAuth({ scopes: ['https://www.googleapis.com/auth/devstorage.read_write'] });
const artifacts = {
  'original.mov': 256 << 20, 'tracking.json': 24 << 20, 'motion.json': 64 << 20,
  'capture.json': 32 << 10, 'analysis.json': 256 << 10, 'entry.json': 32 << 10,
  'failure.json': 32 << 10,
};
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const tokenRE = /^[A-Za-z0-9_-]{43}$/;
const hash = value => createHash('sha256').update(value).digest('hex');
const fail = status => Object.assign(new Error('request rejected'), { status });
let challengeKey;
async function signature(value) {
  challengeKey ??= (await registry.file('sync-v2/challenge-key').download())[0];
  if (challengeKey.length !== 32) throw new Error('invalid challenge key');
  return createHmac('sha256', challengeKey).update(value).digest();
}
async function readJSON(file) {
  try { return JSON.parse((await file.download())[0].toString()); }
  catch (error) { if (Number(error.code) === 404) return null; throw error; }
}
async function createOnce(file, record) {
  try {
    await file.save(JSON.stringify(record), { contentType: 'application/json', resumable: false,
      preconditionOpts: { ifGenerationMatch: 0 } });
    return record;
  } catch (error) {
    if (Number(error.code) !== 412) throw error;
    return await readJSON(file);
  }
}
async function identify(req) {
  const token = req.get('Authorization')?.match(/^Bearer ([A-Za-z0-9_-]{43})$/)?.[1];
  if (!token) throw fail(401);
  const info = await readJSON(registry.file('sync-v2/tokens/' + hash(token) + '.json'));
  if (!info?.active || !uuid.test(info.deviceID)) throw fail(401);
  return info.deviceID;
}
app.post('/v2/device/check', async (req, res) => res.json({ deviceID: await identify(req) }));
app.post('/v2/device/challenge', async (req, res) => {
  const value = String(Math.floor(Date.now() / 1000) + 180) + '.' + randomBytes(32).toString('base64url');
  res.json({ challenge: value + '.' + (await signature(value)).toString('base64url') });
});
app.post('/v2/device/enroll', async (req, res) => {
  const { challenge, keyID, attestation, tokenHash } = req.body ?? {};
  if (typeof challenge !== 'string' || !/^[0-9]{10}\.[A-Za-z0-9_-]{43}\.[A-Za-z0-9_-]{43}$/.test(challenge)
      || typeof keyID !== 'string' || keyID.length > 128 || typeof attestation !== 'string'
      || !/^[a-f0-9]{64}$/.test(tokenHash)) throw fail(400);
  const [expiry, nonce, mac] = challenge.split('.');
  if (Number(expiry) < Date.now() / 1000 || !timingSafeEqual(Buffer.from(mac, 'base64url'), await signature(expiry + '.' + nonce))) throw fail(401);
  // The key binds a single install token, so repeating an attestation never mints a second identity.
  try {
    verifyAttestation({ keyId: keyID, attestation: Buffer.from(attestation, 'base64'),
      challenge: challenge + '\n' + tokenHash, bundleIdentifier: process.env.APP_BUNDLE_ID,
      teamIdentifier: process.env.APP_TEAM_ID, allowDevelopmentEnvironment: process.env.APP_ATTEST_DEVELOPMENT === 'true' });
  } catch { throw fail(401); }
  const registered = await createOnce(registry.file('sync-v2/keys/' + hash(keyID) + '.json'), { tokenHash, deviceID: randomUUID() });
  if (registered?.tokenHash !== tokenHash) throw fail(409);
  const identity = await createOnce(registry.file('sync-v2/tokens/' + tokenHash + '.json'), { active: true, deviceID: registered.deviceID });
  if (!identity?.active || identity.deviceID !== registered.deviceID) throw fail(401);
  res.json({ deviceID: identity.deviceID });
});

// The client gets permission for exactly one object and byte count. GCS enforces
// the MD5 and create-only precondition. A lost acknowledgement can be recovered by checking metadata.
app.post('/v2/captures/upload', async (req, res) => {
  const deviceID = await identify(req);
  const { captureID, artifact, byteCount, md5 } = req.body ?? {};
  if (!uuid.test(captureID) || !Object.hasOwn(artifacts, artifact) || !Number.isSafeInteger(byteCount) ||
      byteCount < 1 || byteCount > artifacts[artifact] || typeof md5 !== 'string' || !/^[A-Za-z0-9+/]{22}==$/.test(md5)) throw fail(400);
  const name = ['captures-v2', deviceID, captureID, artifact].join('/');
  const type = artifact === 'original.mov' ? 'video/quicktime' : 'application/json';
  try {
    const [existing] = await bucket.file(name).getMetadata();
    if (Number(existing.size) !== byteCount || existing.md5Hash !== md5) throw fail(409);
    return res.json({ saved: true });
  } catch (error) { if (Number(error.code) !== 404) throw error; }
  const url = 'https://storage.googleapis.com/upload/storage/v1/b/' + encodeURIComponent(bucket.name) +
    '/o?uploadType=resumable&ifGenerationMatch=0&name=' + encodeURIComponent(name);
  const { headers } = await (await google.getClient()).request({ url, method: 'POST',
    headers: { 'X-Upload-Content-Type': type, 'X-Upload-Content-Length': String(byteCount) },
    data: { name, contentType: type, md5Hash: md5 } });
  const session = headers.get('location');
  if (!session || new URL(session).origin !== 'https://storage.googleapis.com') throw new Error('session creation');
  res.json({ saved: false, session });
});
app.use((err, req, res, next) => {
  const status = [400,401,409,413].includes(err.status) ? err.status : 503;
  if (status === 503) console.error('Capture service request failed:', req.path, String(err.code ?? 'upstream'));
  res.status(status).json({ error: ({400:'invalid_request',401:'invalid_identity',409:'object_conflict',413:'too_large'})[status] ?? 'temporarily_unavailable' });
});
app.listen(Number(process.env.PORT || 8080), '0.0.0.0');
