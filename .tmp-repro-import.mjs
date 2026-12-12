// 用真实 runImport 产出「完整 SQL 序列」，再通过 Neon HTTPS SQL 端点
// 在真实库上以 BEGIN ... ROLLBACK 跑一遍，把 500 背后的真实 SQLSTATE 抓出来。
// 不落库：整段包在 BEGIN/ROLLBACK 里，最后一定回滚。
import { readFileSync, readFileSync as readFile } from 'node:fs';

const env = {};
for (const line of readFileSync('.env', 'utf8').split(/\r?\n/)) {
  const m = /^([A-Z_]+)=(.*)$/.exec(line.trim());
  if (m) env[m[1]] = m[2];
}
const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD || '')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;

async function neonSql(query, params = []) {
  const res = await fetch(`https://${host}/sql`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Neon-Connection-String': conn,
      'Neon-Raw-Text-Output': 'true',
      'Neon-Array-Mode': 'false',
    },
    // params 缺省 => 走 simple query 协议，支持多语句（Neon HTTP 对带参数的
    // 预编译语句只允许单条命令，多语句会报 42601）。
    body: JSON.stringify(params && params.length ? { query, params } : { query }),
  });
  return { status: res.status, text: await res.text() };
}

// ── 1. 走一遍真实 runImport，捕获它发出的每条 SQL 与参数 ────────────────────
const { runImport } = await import('./server/routes/questions_import.mjs');

const raw = await readFile('questions.json', 'utf8');
const body = {
  filename: 'questions.json',
  mime: 'application/json',
  content_base64: Buffer.from(raw, 'utf8').toString('base64'),
  subject_mode: 'from_file',
  default_type: 'choice',
  source: 'import',
};

const captured = [];
let batchRowId = null;
const OWNER = '11111111-1111-4111-8111-111111111111';

const fakeClient = {
  release() {},
  query: async (sql, params) => {
    const s = String(sql).replace(/\s+/g, ' ').trim();
    captured.push({ sql: s, params: params ?? [] });
    if (/^BEGIN|^COMMIT|^ROLLBACK/i.test(s)) return { rows: [], rowCount: 0 };
    if (/^INSERT INTO import_batches/i.test(s)) {
      batchRowId = '11111111-2222-4333-8444-555555555555';
      return { rows: [{ id: batchRowId, user_id: params[0], filename: params[1], question_count: 0, created_at: new Date() }], rowCount: 1 };
    }
    if (/^UPDATE import_batches/i.test(s)) return { rows: [{ id: params[0] }], rowCount: 1 };
    if (/^INSERT INTO questions/i.test(s)) return { rows: [{ id: 'fake', version: 1 }], rowCount: 1 };
    if (/^SELECT/i.test(s)) return { rows: [], rowCount: 0 };
    return { rows: [], rowCount: 0 };
  },
};
const fakePool = { connect: async () => fakeClient, query: fakeClient.query };

try {
  const res = await runImport(fakePool, body, OWNER);
  console.log('runImport OK: new=', res.imported.new, 'batch=', res.batch_id);
} catch (e) {
  console.log('runImport THROWN', e.code, '|', e.message);
}

const real = captured.filter((c) => !/^(BEGIN|COMMIT|ROLLBACK)/i.test(c.sql));
console.log('captured statements:', real.length);

// ── 2. 逐条换成「参数内联」的 SQL 文本 ──────────────────────────────────────
function lit(v) {
  if (v === null || v === undefined) return 'NULL';
  if (typeof v === 'number') return String(v);
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  if (v instanceof Date) return `'${v.toISOString()}'`;
  return `'${String(v).replace(/'/g, "''")}'`;
}
function inline({ sql, params }) {
  let i = 0;
  // 只处理 $1..$n 占位（$1::jsonb 这类带类型标注的也要吃掉）
  return sql.replace(/\$(\d+)(::[a-zA-Z_\[\]]+)?/g, (_, n, cast) => `${lit(params[Number(n) - 1])}${cast ?? ''}`);
}

// 只跑「写」语句，SELECT 跳过（仓库里都是空表，查重结果不影响报错定位）
const writes = real.filter((c) => /^(INSERT|UPDATE|DELETE)/i.test(c.sql));
console.log('write statements:', writes.map((w) => w.sql.slice(0, 40)));

// dblink 无所谓：Neon HTTP 支持多语句，但参数化只允许单条 —— 这里已内联。
const script = ['BEGIN', ...writes.map(inline), 'ROLLBACK'].join(';\n');
const { status, text } = await neonSql(script);
console.log('--- neon status', status);
console.log(text.slice(0, 4000));
