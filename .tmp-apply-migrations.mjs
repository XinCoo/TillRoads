// 通过 Neon HTTPS SQL 端点逐条执行增量迁移（本机 TCP 5432 被断）。
// 端点只接受单条语句（"cannot insert multiple commands into a prepared statement"），
// 所以这里按行剥掉 -- 注释后再按分号切分语句，逐条 POST。
// 用法: node .tmp-apply-migrations.mjs migrations/0004_question_mastery.sql [...]
import { readFileSync } from 'node:fs';

const env = {};
for (const line of readFileSync('.env', 'utf8').split(/\r?\n/)) {
  const m = /^([A-Z_]+)=(.*)$/.exec(line.trim());
  if (m) env[m[1]] = m[2];
}
const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD || '')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;

async function run(sql) {
  const res = await fetch(`https://${host}/sql`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Neon-Connection-String': conn,
      'Neon-Raw-Text-Output': 'true',
    },
    body: JSON.stringify({ query: sql, params: [] }),
  });
  const body = await res.text();
  if (!res.ok) throw new Error(`${res.status} ${body}`);
  return body;
}

// 剥行首/行内 -- 注释，再按分号切分。迁移文件里没有 $$ 块与含分号的字符串字面量（已核对）。
function splitStatements(text) {
  const noComments = text
    .split(/\r?\n/)
    .map((line) => {
      const i = line.indexOf('--');
      return i === -1 ? line : line.slice(0, i);
    })
    .join('\n');
  return noComments
    .split(';')
    .map((s) => s.trim())
    .filter((s) => s.length > 0);
}

const files = process.argv.slice(2);
if (files.length === 0) {
  console.error('用法: node .tmp-apply-migrations.mjs <file.sql> [...]');
  process.exit(1);
}

let failed = 0;
for (const f of files) {
  const statements = splitStatements(readFileSync(f, 'utf8'));
  console.log(`\n=== ${f} : ${statements.length} statements ===`);
  for (const [i, sql] of statements.entries()) {
    const head = sql.replace(/\s+/g, ' ').slice(0, 72);
    try {
      await run(sql);
      console.log(`  [${i + 1}/${statements.length}] OK   ${head}`);
    } catch (e) {
      failed += 1;
      console.log(`  [${i + 1}/${statements.length}] FAIL ${head}`);
      console.log(`        ${e.message.split('\n')[0]}`);
    }
  }
}
console.log(`\n[done] failed=${failed}`);
process.exit(failed ? 1 : 0);
