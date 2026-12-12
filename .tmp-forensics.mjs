import { neonSql } from './.tmp-neon-client.mjs';
const b = await neonSql("SELECT id, user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC LIMIT 15");
console.log('batches', b.rows);
const q = await neonSql("SELECT count(*)::int n, min(created_at) mn, max(created_at) mx FROM questions WHERE deleted_at IS NULL");
console.log('questions', q.rows);
const recent = await neonSql("SELECT id, left(stem,24) stem, owner_user_id, import_filename, batch_id, created_at FROM questions ORDER BY created_at DESC LIMIT 8");
console.log('recent', recent.rows);
