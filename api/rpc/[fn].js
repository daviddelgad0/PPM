// Server-side proxy: the browser calls /api/rpc/<function>, this function calls Supabase.
// SUPABASE_URL and SUPABASE_KEY come from Vercel environment variables and are never sent to the browser.
const ALLOWED = new Set([
  'ppm_get_employee', 'ppm_get_item', 'ppm_items_today',
  'ppm_start_operation', 'ppm_finish_operation', 'ppm_record_inspection',
]);

module.exports = async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'POST') {
    res.setHeader('Allow', 'POST');
    return res.status(405).json({ message: 'Method not allowed' });
  }
  const fn = String((req.query && req.query.fn) || '');
  if (!ALLOWED.has(fn)) return res.status(404).json({ message: 'Unknown function' });

  const url = process.env.SUPABASE_URL, key = process.env.SUPABASE_KEY;
  if (!url || !key) {
    return res.status(500).json({ message: 'Server is not configured',
      details: 'SUPABASE_URL or SUPABASE_KEY is missing from the environment variables.' });
  }

  let args = req.body;
  if (typeof args === 'string') { try { args = JSON.parse(args || '{}'); } catch { args = null; } }
  if (!args || typeof args !== 'object' || Array.isArray(args)) {
    return res.status(400).json({ message: 'Bad request', details: 'The request body must be a JSON object.' });
  }

  try {
    const r = await fetch(`${url.replace(/\/+$/, '')}/rest/v1/rpc/${fn}`, {
      method: 'POST',
      headers: { apikey: key, Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(args),
    });
    const text = await r.text();
    res.status(r.status).setHeader('Content-Type', 'application/json');
    return res.send(text || 'null');
  } catch (e) {
    return res.status(502).json({ message: "Can't reach the database", details: 'The server could not connect to Supabase.' });
  }
};
