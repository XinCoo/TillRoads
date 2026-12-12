import { readFileSync } from "node:fs";
const qs = JSON.parse(readFileSync("questions.json","utf8"));
const keys = new Map();
for (const q of qs) for (const k of Object.keys(q)) keys.set(k, (keys.get(k)||0)+1);
console.log("count", qs.length);
console.log("keys", [...keys.entries()]);
const diffs = new Map(); const types=new Map(); const srcs=new Map();
for (const q of qs){ diffs.set(String(q.difficulty), (diffs.get(String(q.difficulty))||0)+1); types.set(String(q.type),(types.get(String(q.type))||0)+1); srcs.set(String(q.source),(srcs.get(String(q.source))||0)+1); }
console.log("difficulty:", [...diffs.entries()]);
console.log("type:", [...types.entries()]);
console.log("source:", [...srcs.entries()]);
console.log("sample keys values:", JSON.stringify(qs[0], null, 1).slice(0, 800));
