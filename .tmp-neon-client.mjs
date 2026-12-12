// 把 Neon HTTPS SQL 端点包装成「和 pg PoolClient 同形」的客户端，
// 于是 runImport 可以原封不动地在真库上跑 —— 每条语句单发（参数化），
// 事务靠显式 BEGIN/COMMIT/ROLLBACK 各发一条实现。
// 用途：复现线上「点导入 → 后端 500」的真实 SQLSTATE。
import { readFileSync } from 'node:fs';

const env = {};
for (const line of readFileSync('.env', 'utf8').split(/\r?\n/)) {
  const m = /^([A-Z_]+)=(.*)$/.exec(line.trim());
  if (m) env[m[1]] = m[2];
}
export const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD || '')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;

export async function neonSql(query, params = []) {
  const res = await fetch(`https://${host}/sql`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Neon-Connection-String': conn,
      'Neon-Raw-Text-Output': 'true',
      'Neon-Array-Mode': 'false',
    },
    body: JSON.stringify(params.length ? { query, params } : { query }),
  });
  const text = await res.text();
  let data = null;
  try {
    data = JSON.parse(text);
  } catch {
    data = { message: text };
  }
  if (res.status !== 200) {
    // 复刻 pg 的错误形状：code = SQLSTATE，message = 原文
    const err = new Error(data.message ?? text);
    err.code = data.code ?? 'NEON_HTTP_ERROR';
    err.detail = data.detail ?? null;
    err.hint = data.hint ?? null;
    err.severity = data.severity ?? null;
    err.constraint = data.constraint ?? null;
    err.neonStatus = res.status;
    throw err;
  }
  return { rows: data.rows ?? [], rowCount: data.rowCount ?? (data.rows ?? []).length };
}

export function createNeonClient() {
  return {
    query: (sql, params = []) => neonSql(String(sql), params ?? []),
    release() {},
  };
}

export function createNeonPool() {
  const client = createNeonClient();
  return {
    connect: async () => client,
    query: (sql, params = []) => neonSql(String(sql), params ?? []),
    end: async () => {},
  };
}
