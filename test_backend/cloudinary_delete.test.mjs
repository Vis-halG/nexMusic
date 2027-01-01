import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cloudinaryDelete } from '../push_worker/cloudinary_delete.js';

const env = { CLOUDINARY_API_KEY: 'key', CLOUDINARY_API_SECRET: 'secret' };
const admin = { sub: 'admin-uid', email: 'vishalgupta25980@gmail.com', email_verified: true };
const uploader = { sub: 'uploader-uid', email: 'someone@example.com', email_verified: true };
const hash = 'a'.repeat(64);
const request = () => new Request('https://worker/cloudinary/delete', { method: 'POST', body: JSON.stringify({ songId: 's1' }) });

/** A fake Firestore and Cloudinary that record every call. */
function backend({ song, others = [], claimSongId = 's1' }) {
  const calls = [];
  const fetcher = async (url, options = {}) => {
    const method = options.method || 'GET';
    calls.push({ url, method, body: options.body });
    if (url.includes('/video/destroy')) return Response.json({ result: 'ok' });
    if (url.endsWith(':runQuery')) return Response.json([{ document: { fields: song } }, ...others.map(fields => ({ document: { fields } }))]);
    if (url.includes('/songFingerprints/')) {
      return method === 'DELETE' ? Response.json({}) : Response.json({ fields: { songId: { stringValue: claimSongId } } });
    }
    if (url.includes('/songs/s1')) return method === 'PATCH' ? Response.json({}) : Response.json({ fields: song });
    return new Response('unexpected', { status: 500 });
  };
  return { calls, fetcher };
}
const run = (identity, fake) => cloudinaryDelete(request(), env, { identity, projectId: 'p', getToken: async () => 't', fetcher: fake.fetcher });
const deletedSong = {
  deleted: { booleanValue: true }, publicId: { stringValue: 'nexmusic/abc' }, title: { stringValue: 'Song' },
  url: { stringValue: 'https://res.cloudinary.com/x.mp3' }, ownerUid: { stringValue: 'uploader-uid' }, contentHash: { stringValue: hash },
};

test('only the administrator can delete, even the uploader cannot', async () => {
  const fake = backend({ song: deletedSong });
  const response = await run(uploader, fake);
  assert.equal(response.status, 403);
  assert.equal(fake.calls.length, 0);
});

test('a deletion removes the file, empties the record and releases the fingerprint', async () => {
  const fake = backend({ song: deletedSong });
  const response = await run(admin, fake);
  assert.deepEqual(await response.json(), { removed: true });
  const destroy = fake.calls.find(call => call.url.includes('/video/destroy'));
  assert.equal(destroy.body.get('public_id'), 'nexmusic/abc');
  const patch = fake.calls.find(call => call.method === 'PATCH');
  assert.match(patch.url, /songs\/s1\?currentDocument\.exists=true$/);
  assert.deepEqual(Object.keys(JSON.parse(patch.body).fields).sort(), ['deleted', 'updatedAt']);
  assert.ok(fake.calls.some(call => call.method === 'DELETE' && call.url.endsWith(`/songFingerprints/${hash}`)));
});

test('a song not yet marked deleted is left alone', async () => {
  const fake = backend({ song: { ...deletedSong, deleted: { booleanValue: false } } });
  const response = await run(admin, fake);
  assert.equal(response.status, 409);
  assert.ok(!fake.calls.some(call => call.url.includes('/video/destroy') || call.method !== 'GET'));
});

test('a file another active song uses stays, while the record is still emptied', async () => {
  const fake = backend({ song: deletedSong, others: [{ deleted: { booleanValue: false }, publicId: { stringValue: 'nexmusic/abc' } }] });
  const response = await run(admin, fake);
  assert.deepEqual(await response.json(), { removed: false });
  assert.ok(!fake.calls.some(call => call.url.includes('/video/destroy')));
  assert.ok(fake.calls.some(call => call.method === 'PATCH'));
});

test('another song\'s fingerprint is never released', async () => {
  const fake = backend({ song: deletedSong, claimSongId: 'someone-else' });
  await run(admin, fake);
  assert.ok(!fake.calls.some(call => call.method === 'DELETE'));
});

test('an already emptied record counts as cleaned', async () => {
  const fake = backend({ song: { deleted: { booleanValue: true } } });
  const response = await run(admin, fake);
  assert.deepEqual(await response.json(), { removed: true });
  assert.ok(!fake.calls.some(call => call.url.includes('/video/destroy')));
});
