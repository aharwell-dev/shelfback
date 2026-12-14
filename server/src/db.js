// Storage for the Shelfback server: one SQLite file plus a folder of shelf photographs.
import { DatabaseSync } from "node:sqlite";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";

export const DATA_DIR = process.env.DATA_DIR || path.resolve("data");
fs.mkdirSync(path.join(DATA_DIR, "photos"), { recursive: true });

const DB_FILE = path.join(DATA_DIR, "shelfback.db");
// A server set up before the app was renamed has shelfmark.db; move it (and SQLite's side files) once.
const OLD_DB_FILE = path.join(DATA_DIR, "shelfmark.db");
if (fs.existsSync(OLD_DB_FILE) && !fs.existsSync(DB_FILE)) {
  for (const ext of ["", "-wal", "-shm"]) if (fs.existsSync(OLD_DB_FILE + ext)) fs.renameSync(OLD_DB_FILE + ext, DB_FILE + ext);
}
export const db = new DatabaseSync(DB_FILE);
db.exec(`
  PRAGMA journal_mode = WAL;
  CREATE TABLE IF NOT EXISTS libraries (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, seq INTEGER NOT NULL DEFAULT 0
  );
  CREATE TABLE IF NOT EXISTS tokens (
    token_hash TEXT PRIMARY KEY, library_id TEXT NOT NULL, kind TEXT NOT NULL,
    label TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, last_used INTEGER
  );
  CREATE TABLE IF NOT EXISTS login_codes (
    code TEXT PRIMARY KEY, library_id TEXT NOT NULL, expires_at INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS records (
    library_id TEXT NOT NULL, kind TEXT NOT NULL, uid TEXT NOT NULL,
    data TEXT NOT NULL, updated_at INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, seq INTEGER NOT NULL,
    PRIMARY KEY (library_id, kind, uid)
  );
  CREATE INDEX IF NOT EXISTS records_seq ON records (library_id, seq);
  CREATE TABLE IF NOT EXISTS usage (
    id INTEGER PRIMARY KEY AUTOINCREMENT, library_id TEXT NOT NULL, at INTEGER NOT NULL, feature TEXT NOT NULL,
    model TEXT NOT NULL, input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
    cache_read INTEGER NOT NULL DEFAULT 0, cache_write INTEGER NOT NULL DEFAULT 0, searches INTEGER NOT NULL DEFAULT 0
  );
  CREATE INDEX IF NOT EXISTS usage_library ON usage (library_id, at);
  CREATE TABLE IF NOT EXISTS research_cache (key TEXT PRIMARY KEY, record TEXT NOT NULL, at INTEGER NOT NULL);

  -- Accounts: a person, signed in with Apple on the iPhone and with passkeys in browsers.
  CREATE TABLE IF NOT EXISTS users (
    id TEXT PRIMARY KEY, apple_sub TEXT UNIQUE, name TEXT NOT NULL DEFAULT '', email TEXT NOT NULL DEFAULT '',
    apple_refresh TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS memberships (
    user_id TEXT NOT NULL, library_id TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'owner', created_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, library_id)
  );
  CREATE TABLE IF NOT EXISTS sessions (
    token_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL, label TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, last_used INTEGER
  );
  CREATE TABLE IF NOT EXISTS passkeys (
    id TEXT PRIMARY KEY, user_id TEXT NOT NULL, public_key BLOB NOT NULL, counter INTEGER NOT NULL DEFAULT 0,
    transports TEXT NOT NULL DEFAULT '', label TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, last_used INTEGER
  );
  CREATE TABLE IF NOT EXISTS challenges (
    id TEXT PRIMARY KEY, challenge TEXT NOT NULL, user_id TEXT, expires_at INTEGER NOT NULL
  );
`);
// A browser sign-in code can be for one library (older iPhones) or for a whole account.
if (!db.prepare("PRAGMA table_info(login_codes)").all().some((c) => c.name === "user_id")) {
  db.exec("ALTER TABLE login_codes ADD COLUMN user_id TEXT");
}

export const KINDS = ["room", "cluster", "bookcase", "shelf", "photo", "book"];

const sha = (s) => crypto.createHash("sha256").update(s).digest("hex");
const randomToken = () => crypto.randomBytes(32).toString("base64url");

// MARK: Libraries and tokens

export function createLibrary(name) {
  const id = crypto.randomUUID();
  db.prepare("INSERT INTO libraries (id, name, created_at) VALUES (?, ?, ?)").run(id, name || "My library", Date.now());
  return { id, token: issueToken(id, "device", "iPhone") };
}

export function renameLibrary(libraryId, name) {
  db.prepare("UPDATE libraries SET name = ? WHERE id = ?").run(String(name || "My library").slice(0, 120), libraryId);
}

/** Removes a library and everything in it: records, tokens, login codes and photos. */
export function deleteLibrary(libraryId) {
  for (const table of ["records", "tokens", "login_codes", "usage", "memberships"]) db.prepare(`DELETE FROM ${table} WHERE library_id = ?`).run(libraryId);
  db.prepare("DELETE FROM libraries WHERE id = ?").run(libraryId);
  fs.rmSync(path.join(DATA_DIR, "photos", libraryId), { recursive: true, force: true });
}

export function issueToken(libraryId, kind, label = "") {
  const token = randomToken();
  db.prepare("INSERT INTO tokens (token_hash, library_id, kind, label, created_at) VALUES (?, ?, ?, ?, ?)")
    .run(sha(token), libraryId, kind, label, Date.now());
  return token;
}

/** Returns { libraryId, kind, name } for a bearer token, or null. */
export function authenticate(token) {
  if (!token) return null;
  const row = db.prepare(`SELECT t.library_id AS libraryId, t.kind AS kind, l.name AS name
                          FROM tokens t JOIN libraries l ON l.id = t.library_id WHERE t.token_hash = ?`).get(sha(token));
  if (!row) return null;
  db.prepare("UPDATE tokens SET last_used = ? WHERE token_hash = ?").run(Date.now(), sha(token));
  return row;
}

export function revokeToken(token) {
  db.prepare("DELETE FROM tokens WHERE token_hash = ?").run(sha(token));
}

/** A short one-time code the iPhone shows so a browser can sign in to the same library, or, with
 *  `userId`, to every library on the account. */
export function createLoginCode(libraryId, userId = null) {
  db.prepare("DELETE FROM login_codes WHERE expires_at < ?").run(Date.now());
  let code;
  do {
    const n = crypto.randomInt(0, 1_000_000).toString().padStart(6, "0");
    code = `${n.slice(0, 3)}-${n.slice(3)}`;
  } while (db.prepare("SELECT 1 FROM login_codes WHERE code = ?").get(code));
  const expiresAt = Date.now() + 10 * 60 * 1000;
  db.prepare("INSERT INTO login_codes (code, library_id, expires_at, user_id) VALUES (?, ?, ?, ?)").run(code, libraryId || "", expiresAt, userId);
  return { code, expiresAt };
}

export function redeemLoginCode(code) {
  const clean = String(code || "").replace(/\D/g, "");
  if (clean.length !== 6) return null;
  const formatted = `${clean.slice(0, 3)}-${clean.slice(3)}`;
  const row = db.prepare("SELECT library_id AS libraryId, expires_at AS expiresAt, user_id AS userId FROM login_codes WHERE code = ?").get(formatted);
  db.prepare("DELETE FROM login_codes WHERE code = ?").run(formatted);
  if (!row || row.expiresAt < Date.now()) return null;
  if (row.userId) return { account: signInBrowser(row.userId, "Browser") };
  const lib = db.prepare("SELECT name FROM libraries WHERE id = ?").get(row.libraryId);
  return { libraryId: row.libraryId, name: lib?.name || "", token: issueToken(row.libraryId, "web", "Browser") };
}

// MARK: Sync

/**
 * Applies a batch of changes (last writer wins by updatedAt) and returns everything that changed
 * since the client's cursor. Each accepted write gets a new sequence number for the library.
 */
export function sync(libraryId, since, changes) {
  const accepted = new Set();
  const getRow = db.prepare("SELECT updated_at AS updatedAt FROM records WHERE library_id = ? AND kind = ? AND uid = ?");
  const upsert = db.prepare(`INSERT INTO records (library_id, kind, uid, data, updated_at, deleted, seq) VALUES (?, ?, ?, ?, ?, ?, ?)
                             ON CONFLICT (library_id, kind, uid) DO UPDATE SET data = excluded.data,
                             updated_at = excluded.updated_at, deleted = excluded.deleted, seq = excluded.seq`);
  const bump = db.prepare("UPDATE libraries SET seq = seq + 1 WHERE id = ? RETURNING seq");

  db.exec("BEGIN");
  try {
    for (const c of changes || []) {
      if (!KINDS.includes(c.kind) || typeof c.uid !== "string" || !c.uid) continue;
      const updatedAt = Number(c.updatedAt) || Date.now();
      const existing = getRow.get(libraryId, c.kind, c.uid);
      if (existing && existing.updatedAt > updatedAt) continue;          // a newer version is already stored
      const seq = bump.get(libraryId).seq;
      upsert.run(libraryId, c.kind, c.uid, JSON.stringify(c.deleted ? {} : (c.data || {})), updatedAt, c.deleted ? 1 : 0, seq);
      accepted.add(`${c.kind}:${c.uid}`);
      if (c.deleted && c.kind === "photo") removePhoto(libraryId, c.uid);
    }
    db.exec("COMMIT");
  } catch (e) {
    db.exec("ROLLBACK");
    throw e;
  }

  const rows = db.prepare(`SELECT kind, uid, data, updated_at AS updatedAt, deleted, seq FROM records
                           WHERE library_id = ? AND seq > ? ORDER BY seq`).all(libraryId, Number(since) || 0);
  const cursor = db.prepare("SELECT seq FROM libraries WHERE id = ?").get(libraryId)?.seq || 0;
  return {
    cursor,
    accepted: accepted.size,
    changes: rows
      .filter((r) => !accepted.has(`${r.kind}:${r.uid}`))
      .map((r) => ({ kind: r.kind, uid: r.uid, updatedAt: r.updatedAt, deleted: !!r.deleted, data: r.deleted ? null : JSON.parse(r.data) })),
  };
}

/** All live records of a library, grouped by kind (used for AI search and catalog context). */
export function snapshot(libraryId) {
  const out = { room: [], cluster: [], bookcase: [], shelf: [], photo: [], book: [] };
  for (const r of db.prepare("SELECT kind, uid, data FROM records WHERE library_id = ? AND deleted = 0").all(libraryId)) {
    out[r.kind]?.push({ uid: r.uid, ...JSON.parse(r.data) });
  }
  return out;
}

// MARK: Photos

const photoPath = (libraryId, uid) => {
  const safe = String(uid).replace(/[^A-Za-z0-9-]/g, "");
  return path.join(DATA_DIR, "photos", libraryId, `${safe}.img`);
};

export function savePhoto(libraryId, uid, bytes) {
  const p = photoPath(libraryId, uid);
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, bytes);
}

export function readPhoto(libraryId, uid) {
  const p = photoPath(libraryId, uid);
  return fs.existsSync(p) ? fs.readFileSync(p) : null;
}

export function removePhoto(libraryId, uid) {
  try { fs.unlinkSync(photoPath(libraryId, uid)); } catch {}
}

export function photoContentType(bytes) {
  if (bytes[0] === 0x89 && bytes[1] === 0x50) return "image/png";
  if (bytes[0] === 0xff && bytes[1] === 0xd8) return "image/jpeg";
  if (bytes[0] === 0x52 && bytes[1] === 0x49) return "image/webp";
  return "application/octet-stream";
}

// MARK: Claude usage

export function addUsage(r) {
  db.prepare(`INSERT INTO usage (library_id, at, feature, model, input, output, cache_read, cache_write, searches)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`)
    .run(r.libraryId, r.at, r.feature, r.model, r.input, r.output, r.cacheRead, r.cacheWrite, r.searches);
}

export function usageRows(libraryId) {
  return db.prepare(`SELECT at, feature, model, input, output, cache_read AS cacheRead, cache_write AS cacheWrite, searches
                     FROM usage WHERE library_id = ? ORDER BY at`).all(libraryId);
}

// MARK: Shared research cache (across all libraries on this server)

const RESEARCH_TTL = 180 * 24 * 3600 * 1000;

export function researchCacheGet(key) {
  const row = db.prepare("SELECT record, at FROM research_cache WHERE key = ?").get(String(key || ""));
  if (!row || Date.now() - row.at > RESEARCH_TTL) return null;
  try { return JSON.parse(row.record); } catch { return null; }
}

export function researchCachePut(key, record) {
  if (!key || !record || typeof record !== "object") return;
  db.prepare("INSERT INTO research_cache (key, record, at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET record = excluded.record, at = excluded.at")
    .run(String(key).slice(0, 400), JSON.stringify(record).slice(0, 200000), Date.now());
}


// MARK: Accounts

/** The account for an Apple ID (by Apple's stable `sub`), created on first sign-in. */
export function appleUser(sub, { email = "", name = "" } = {}) {
  let u = db.prepare("SELECT id, name, email FROM users WHERE apple_sub = ?").get(sub);
  if (!u) {
    const id = crypto.randomUUID();
    db.prepare("INSERT INTO users (id, apple_sub, name, email, created_at) VALUES (?, ?, ?, ?, ?)").run(id, sub, name, email, Date.now());
    return { id, name, email, created: true };
  }
  // Apple sends the name only on the very first sign-in, and the email when it changes.
  if ((name && !u.name) || (email && email !== u.email)) {
    db.prepare("UPDATE users SET name = CASE WHEN name = '' THEN ? ELSE name END, email = CASE WHEN ? = '' THEN email ELSE ? END WHERE id = ?")
      .run(name, email, email, u.id);
    u = db.prepare("SELECT id, name, email FROM users WHERE id = ?").get(u.id);
  }
  return { ...u, created: false };
}

export const getUser = (id) => db.prepare("SELECT id, name, email, apple_refresh AS appleRefresh FROM users WHERE id = ?").get(id) || null;

export function setAppleRefresh(userId, token) {
  db.prepare("UPDATE users SET apple_refresh = ? WHERE id = ?").run(token || "", userId);
}

export function issueSession(userId, label = "") {
  const token = randomToken();
  db.prepare("INSERT INTO sessions (token_hash, user_id, label, created_at) VALUES (?, ?, ?, ?)").run(sha(token), userId, label, Date.now());
  return token;
}

/** The account for a session token, or null. */
export function authenticateSession(token) {
  if (!token) return null;
  const row = db.prepare("SELECT user_id AS userId FROM sessions WHERE token_hash = ?").get(sha(token));
  if (!row) return null;
  db.prepare("UPDATE sessions SET last_used = ? WHERE token_hash = ?").run(Date.now(), sha(token));
  return getUser(row.userId);
}

export function revokeSession(token) {
  db.prepare("DELETE FROM sessions WHERE token_hash = ?").run(sha(token));
}

export function userLibraries(userId) {
  return db.prepare(`SELECT l.id AS libraryId, l.name AS name, m.role AS role FROM memberships m JOIN libraries l ON l.id = m.library_id
                     WHERE m.user_id = ? ORDER BY l.created_at`).all(userId);
}

export function addMembership(userId, libraryId, role = "owner") {
  db.prepare("INSERT OR IGNORE INTO memberships (user_id, library_id, role, created_at) VALUES (?, ?, ?, ?)").run(userId, libraryId, role, Date.now());
}

export const isMember = (userId, libraryId) =>
  !!db.prepare("SELECT 1 FROM memberships WHERE user_id = ? AND library_id = ?").get(userId, libraryId);

/** A browser signed in to an account: a session, and a web token for each of its libraries. */
export function signInBrowser(userId, label = "Browser") {
  const user = getUser(userId);
  return {
    sessionToken: issueSession(userId, label),
    user: { id: user.id, name: user.name, email: user.email },
    libraries: userLibraries(userId).map((l) => ({ libraryId: l.libraryId, name: l.name, token: issueToken(l.libraryId, "web", label) })),
  };
}

/** Deletes an account. Its libraries are deleted too where nobody else belongs to them, when asked. */
export function deleteUser(userId, { deleteLibraries = false } = {}) {
  if (deleteLibraries) {
    for (const l of userLibraries(userId)) {
      const others = db.prepare("SELECT COUNT(*) AS n FROM memberships WHERE library_id = ? AND user_id != ?").get(l.libraryId, userId).n;
      if (!others) deleteLibrary(l.libraryId);
    }
  }
  for (const table of ["memberships", "sessions", "passkeys", "challenges"]) db.prepare(`DELETE FROM ${table} WHERE user_id = ?`).run(userId);
  db.prepare("DELETE FROM login_codes WHERE user_id = ?").run(userId);
  db.prepare("DELETE FROM users WHERE id = ?").run(userId);
}

// MARK: Passkeys

export function savePasskey(userId, { id, publicKey, counter, transports = [], label = "" }) {
  db.prepare(`INSERT INTO passkeys (id, user_id, public_key, counter, transports, label, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)`)
    .run(id, userId, Buffer.from(publicKey), counter || 0, transports.join(","), String(label).slice(0, 80), Date.now());
}

export function getPasskey(id) {
  const r = db.prepare("SELECT id, user_id AS userId, public_key AS publicKey, counter, transports FROM passkeys WHERE id = ?").get(id);
  return r ? { ...r, publicKey: new Uint8Array(r.publicKey), transports: r.transports ? r.transports.split(",") : [] } : null;
}

export function userPasskeys(userId) {
  return db.prepare("SELECT id, label, created_at AS createdAt, last_used AS lastUsed FROM passkeys WHERE user_id = ? ORDER BY created_at").all(userId);
}

export function touchPasskey(id, counter) {
  db.prepare("UPDATE passkeys SET counter = ?, last_used = ? WHERE id = ?").run(counter || 0, Date.now(), id);
}

export function deletePasskey(userId, id) {
  db.prepare("DELETE FROM passkeys WHERE id = ? AND user_id = ?").run(id, userId);
}

/** A WebAuthn challenge, kept five minutes and usable once. */
export function saveChallenge(challenge, userId = null) {
  db.prepare("DELETE FROM challenges WHERE expires_at < ?").run(Date.now());
  const id = crypto.randomUUID();
  db.prepare("INSERT INTO challenges (id, challenge, user_id, expires_at) VALUES (?, ?, ?, ?)").run(id, challenge, userId, Date.now() + 5 * 60 * 1000);
  return id;
}

export function takeChallenge(id) {
  const r = db.prepare("SELECT challenge, user_id AS userId, expires_at AS expiresAt FROM challenges WHERE id = ?").get(String(id || ""));
  db.prepare("DELETE FROM challenges WHERE id = ?").run(String(id || ""));
  return r && r.expiresAt >= Date.now() ? r : null;
}
