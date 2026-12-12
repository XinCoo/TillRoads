// 用真实 runImport 走真库（Neon HTTPS），逐条执行、不做事务，
// 目的是把「点导入 → 500」背后的真实 SQLSTATE 抓出来。
// 跑完会清理本次写入（按 import_filename 删题 + 删批次）。
import { readFile } from 'node:fs/promises';
import { neonSql, createNeonPool } from './.tmp-neon-client.mjs';

const OWNER = process.env.TMP_OWNER || '11111111-1111-4111-8111-111111111111';

const { runImport } = await import('./server/routes/questions_import.mjs');

const raw = await readFile('questions.json', 'utf8');
const body = {
  filename: process.env.TMP_FILENAME || 'questions.json',
  mime: 'application/json',
  content_base64: Buffer.from(raw, 'utf8').toString('base64'),
  subject_mode: 'from_file',
  default_type: 'choice',
  source: 'import',
};

// 逐条执行并记录「哪一条炸了」
const trace = [];
const client = {
  release() {},
  async query(sql, params = []) {
    const s = String(sql).replace(/\s+/g, ' ').trim();
    if (/^(BEGIN|COMMIT|ROLLBACK)$/i.test(s)) return { rows: [], rowCount: 0 };
    try {
      const res = await neonSql(s, params ?? []);
      trace.push({ ok: true, sql: s.slice(0, 60) });
      return res;
    } catch (e) {
      trace.push({ ok: false, sql: s.slice(0, 200), params: (params ?? []).map((p) => String(p).slice(0, 40)), code: e.code, message: e.message, detail: e.detail, constraint: e.constraint });
      throw e;
    }
  },
};
const pool = { connect: async () => client, query: client.query };

let result = null;
try {
  result = await runImport(pool, body, OWNER);
  console.log('runImport OK: new=', result.imported.new, 'skipped=', result.duplicates.skipped, 'batch=', result.batch_id);
} catch (e) {
  console.log('=== runImport THROWN ===');
  console.log('code    :', e.code);
  console.log('message :', e.message);
  console.log('detail  :', e.detail);
  console.log('constraint:', e.constraint);
  console.log('statusCode:', e.statusCode);
}

const failed = trace.filter((t) => !t.ok);
if (failed.length) {
  console.log('=== FAILED STATEMENT ===');
  console.log(JSON.stringify(failed[failed.length - 1], null, 1));
  console.log('=== last 3 ok before failure ===');
  console.log(trace.slice(Math.max(0, trace.length - 4), trace.length - 1));
}

// ── 清理：本次写入的题 + 批次 ─────────────────────────────────────────────
try {
  const delBatches = await neonSql(
    `DELETE FROM import_batches WHERE filename = $1 RETURNING id`,
    [body.filename],
  );
  const delQ = await neonSql(
    `DELETE FROM questions WHERE import_filename = $1 RETURNING id`,
    [body.filename],
  );
  console.log('cleanup: batches', delBatches.rowCount, 'questions', delQ.rowCount);
} catch (e) {
  console.log('cleanup failed:', e.code, e.message);
}
