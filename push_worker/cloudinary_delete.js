import { isAdmin } from './admin_users.js';

const reply = (data, status = 200) => Response.json(data, { status });

export async function cloudinaryDelete(request, env, { identity, projectId, getToken, fetcher = fetch }) {
  try {
    const { songId } = await request.json();
    if (typeof songId !== 'string' || !/^[A-Za-z0-9_-]{1,150}$/.test(songId)) return reply({ error: 'Invalid song ID.' }, 400);
    const cloud = env.CLOUDINARY_CLOUD_NAME || 'j0fu6gju';
    if (!env.CLOUDINARY_API_KEY || !env.CLOUDINARY_API_SECRET || !/^[A-Za-z0-9_-]+$/.test(cloud)) return reply({ error: 'Cloudinary is not connected.' }, 503);
    const token = await getToken();
    const root = `https://firestore.googleapis.com/v1/projects/${projectId}/databases/(default)/documents`;
    const headers = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
    const document = await fetcher(`${root}/songs/${encodeURIComponent(songId)}`, { headers });
    if (document.status === 404) return reply({ removed: false });
    if (!document.ok) return reply({ error: 'Catalogue unavailable.' }, 503);
    const fields = (await document.json()).fields || {};
    if (fields.ownerUid?.stringValue !== identity.sub && !isAdmin(identity)) return reply({ error: 'This song belongs to another user.' }, 403);
    if (fields.deleted?.booleanValue !== true) return reply({ error: 'Song deletion has not committed yet.' }, 409);
    const publicId = fields.publicId?.stringValue;
    if (!publicId || !/^nexmusic\/[A-Za-z0-9_-]{1,120}$/.test(publicId)) return reply({ error: 'Unknown asset ID.' }, 400);
    // Never remove an asset while another active catalogue entry references it.
    const query = await fetcher(`${root}:runQuery`, { method: 'POST', headers, body: JSON.stringify({ structuredQuery: {
      from: [{ collectionId: 'songs' }],
      where: { fieldFilter: { field: { fieldPath: 'publicId' }, op: 'EQUAL', value: { stringValue: publicId } } },
    } }) });
    if (!query.ok) return reply({ error: 'Could not check asset references.' }, 503);
    if ((await query.json()).some(row => row.document && row.document.fields?.deleted?.booleanValue !== true)) return reply({ removed: false });
    const params = { invalidate: 'true', public_id: publicId, timestamp: String(Math.floor(Date.now() / 1000)), type: 'upload' };
    const signed = Object.keys(params).sort().map(key => `${key}=${params[key]}`).join('&');
    const digest = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(signed + env.CLOUDINARY_API_SECRET));
    const signature = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
    const destroyed = await fetcher(`https://api.cloudinary.com/v1_1/${cloud}/video/destroy`, {
      method: 'POST', body: new URLSearchParams({ ...params, api_key: env.CLOUDINARY_API_KEY, signature }), signal: AbortSignal.timeout(15000),
    });
    const result = await destroyed.json();
    if (!destroyed.ok || !['ok', 'not found'].includes(result.result)) return reply({ error: 'Cloudinary cleanup failed.' }, 503);
    return reply({ removed: true });
  } catch {
    return reply({ error: 'Cloud cleanup could not finish. Try again.' }, 503);
  }
}
