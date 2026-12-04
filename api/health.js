// GET /api/health: confirms this deployment can reach its database.
// Returns only row counts and the server time, never the URL or key.
module.exports = async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  const url = process.env.SUPABASE_URL, key = process.env.SUPABASE_KEY;
  if (!url || !key) return res.status(500).json({ ok: false, error: 'SUPABASE_URL or SUPABASE_KEY is not set' });
  try {
    const r = await fetch(`${url.replace(/\/+$/, '')}/rest/v1/rpc/ppm_health`, {
      method: 'POST',
      headers: { apikey: key, Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
      body: '{}',
    });
    const data = await r.json().catch(() => null);
    if (!r.ok) return res.status(502).json({ ok: false, error: (data && data.message) || `Database returned ${r.status}` });
    return res.status(200).json({ ok: true, project: new URL(url).hostname.split('.')[0], ...data });
  } catch (e) {
    return res.status(502).json({ ok: false, error: "Can't reach the database" });
  }
};
