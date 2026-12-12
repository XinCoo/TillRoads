const base = 'https://tillroads-production.up.railway.app';
for (const p of ['/health', '/questions?limit=1', '/me']) {
  try {
    const r = await fetch(base + p, { signal: AbortSignal.timeout(20000) });
    const t = await r.text();
    console.log(p, '->', r.status, t.slice(0, 200));
  } catch (e) { console.log(p, 'ERR', e.name, e.message); }
}
