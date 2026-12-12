import { neonSql } from './.tmp-neon-client.mjs';
const cols = await neonSql("SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_name='import_batches' ORDER BY ordinal_position");
console.log('import_batches cols', cols.rows);
const cons = await neonSql("SELECT conname, pg_get_constraintdef(oid) def FROM pg_constraint WHERE conrelid='import_batches'::regclass");
console.log('constraints', cons.rows);
const qcols = await neonSql("SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name='questions' AND column_name IN ('batch_id','import_filename','imported_at','source','difficulty','type','is_subjective','content_hash','version') ORDER BY column_name");
console.log('questions cols', qcols.rows);
const ver = await neonSql("SELECT * FROM migrations ORDER BY 1 DESC LIMIT 8").catch(e=>({rows:[{err:e.message}]}));
console.log('migrations', ver.rows);
