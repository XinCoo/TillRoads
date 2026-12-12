import pg from 'pg';
import fs from 'node:fs';
const env = fs.readFileSync('.env','utf8');
const get = (k) => (env.match(new RegExp('^'+k+'=(.*)$','m'))||[])[1]?.trim().replace(/\r/,'');
const c = new pg.Client({host:get('PGHOST'),port:+get('PGPORT')||5432,user:get('PGUSER'),password:get('PGPASSWORD'),database:get('PGDATABASE'),ssl:{rejectUnauthorized:false},connectionTimeoutMillis:8000});
try { await c.connect(); const r = await c.query('select 1 as ok'); console.log('PG OK', r.rows); } catch(e){ console.log('PG FAIL', e.code, e.message); }
finally { try{await c.end()}catch{} }
