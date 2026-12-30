import { Database } from 'bun:sqlite';
const db = new Database(':memory:');
let refusals = 0;
function unsupported(fn) {
  let error;
  try { fn(); } catch (e) { error = e; }
  if (!error || error.code !== 'ERR_HOME_UNSUPPORTED') throw new Error('Unsupported SQLite capability was accepted');
  refusals++;
}
try {
  unsupported(() => db.loadExtension('must-not-load'));
  unsupported(() => db.serialize());
  unsupported(() => db.fileControl(0, 0));
  unsupported(() => db.function('mustNotRun', () => 1));
  unsupported(() => db.aggregate('mustNotRun', {}));
  unsupported(() => db.handle);
  const stmt = db.prepare('SELECT 1');
  unsupported(() => stmt.native);
  unsupported(() => stmt.columnTypes);
  const exprDecl = stmt.declaredTypes;
  if (!Array.isArray(exprDecl) || exprDecl.length !== 1 || exprDecl[0] !== null) throw new Error('Expected [null] declaredTypes for expression');
  stmt.finalize();
  unsupported(() => Database.setCustomSQLite('must-not-load'));
  unsupported(() => Database.deserialize(new Uint8Array(0)));
  db.run('CREATE TABLE x(n INTEGER, label TEXT)');
  const typedStmt = db.prepare('SELECT n, label FROM x');
  const typedDecl = typedStmt.declaredTypes;
  if (typedDecl[0] !== 'INTEGER' || typedDecl[1] !== 'TEXT') throw new Error('Unexpected declaredTypes for table columns');
  typedStmt.finalize();
  unsupported(() => db.transaction(async () => { db.run('INSERT INTO x VALUES(1, \'a\')'); })());
  if (db.query('SELECT COUNT(*) AS n FROM x').get().n !== 0) throw new Error('Refused async transaction committed writes');
  if (refusals !== 11) throw new Error('Incomplete unsupported-profile checks');
  console.log('HOME SQLITE UNSUPPORTED 11 REFUSALS OK');
} finally { db.close(true); }
