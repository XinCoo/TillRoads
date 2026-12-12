const url = 'https://tillroads-production.up.railway.app/health';
try {
  const r = await fetch(url, { signal: AbortSignal.timeout(25000) });
  console.log('status', r.status, (await r.text()).slice(0,300));
} catch (e) { console.log('ERR', e.name, e.message, e.cause?.code ?? ''); }
