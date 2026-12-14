// Shelfmark server: syncs the iPhone catalog, serves the web companion, and runs catalog lookups
// and Claude features on behalf of the browser.
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as store from "./db.js";
import { lookup, findCandidates } from "./catalog.js";
import { askCatalog, readCover, claudeAvailable, ClaudeUnavailable } from "./claude.js";
import { rankForAsk } from "./ask.js";
import { accountRoutes, appleWebConfigured } from "./accounts.js";
import { aggregate, setUsageRecorder, withLibrary } from "./usage.js";
import { researchCache } from "./catalog.js";

setUsageRecorder(store.addUsage);
researchCache.get = store.researchCacheGet;
researchCache.put = store.researchCachePut;
import { callNumberOptions } from "./callnumber.js";
import { buildRecord, toISO2709, toMARCXML, toMODS, callSortKey } from "./marc.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.join(here, "..", "public");
// Shared with the web companion, so both build identical MARC records.
const SHARED = { "/marc.js": path.join(here, "marc.js") };
const PORT = Number(process.env.PORT || 8787);
const SIGNUP_CODE = process.env.SIGNUP_CODE || "";
const MAX_BODY = 25 * 1024 * 1024;

const MIME = { ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
               ".svg": "image/svg+xml", ".png": "image/png", ".ico": "image/x-icon", ".json": "application/json", ".webmanifest": "application/manifest+json" };

function send(res, status, body, headers = {}) {
  const isBuf = Buffer.isBuffer(body);
  res.writeHead(status, {
    "Content-Type": isBuf ? "application/octet-stream" : "application/json; charset=utf-8",
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Authorization, Content-Type",
    "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE, OPTIONS",
    "Cache-Control": "no-store",
    ...headers,
  });
  res.end(isBuf ? body : JSON.stringify(body));
}

async function readBody(req) {
  const chunks = []; let size = 0;
  for await (const c of req) {
    size += c.length;
    if (size > MAX_BODY) throw Object.assign(new Error("Upload too large"), { status: 413 });
    chunks.push(c);
  }
  return Buffer.concat(chunks);
}
const readJSON = async (req) => { const b = await readBody(req); return b.length ? JSON.parse(b.toString("utf8")) : {}; };

function auth(req) {
  const h = req.headers.authorization || "";
  const token = h.startsWith("Bearer ") ? h.slice(7) : "";
  const who = store.authenticate(token);
  if (!who) throw Object.assign(new Error("Not signed in"), { status: 401 });
  return { ...who, token };
}

/**
 * Numbered catalog lines for AI search, in a stable order. Large catalogs are ranked locally first and only the
 * best `ASK_LIMIT` books are sent; `complete` says whether every book was included (then the prompt is cacheable).
 */
function catalogForAI(libraryId, query) {
  const s = store.snapshot(libraryId);
  const cases = Object.fromEntries(s.bookcase.map((c) => [c.uid, c]));
  const shelves = Object.fromEntries(s.shelf.map((x) => [x.uid, x]));
  const all = s.book.slice().sort((a, b) => (a.dateAdded || 0) - (b.dateAdded || 0) || String(a.title).localeCompare(String(b.title)))
    .map((b) => {
      const shelf = shelves[b.shelfUid], bc = shelf && cases[shelf.bookcaseUid];
      return { ...b, _address: shelf && bc ? `${bc.code}-${shelf.number}-${String(b.position || 0).padStart(2, "0")} (${bc.name})` : "" };
    });
  const books = rankForAsk(query, all);
  const lines = books.map((b, i) => [i + 1, [b.title, b.subtitle, b.titleOriginal].filter(Boolean).join(" : "), [b.authorsText, b.authorsOriginal].filter(Boolean).join(" / "), b.year, b.lcCallNumber,
    (b.subjectsText || "").split("|").map((x) => x.trim()).filter(Boolean).join("; "),
    [b.edition, b.publisher].filter(Boolean).join(", "), b._address, b.graphicNotes, b.notes].join(" | "));
  return { text: lines.join("\n"), books, complete: books.length === all.length };
}

const routes = [
  ["GET", /^\/api\/health$/, async () => ({ ok: true, claude: claudeAvailable(), signupCodeRequired: !!SIGNUP_CODE, appleWeb: appleWebConfigured() })],

  // The iPhone creates a library and receives its device token.
  ["POST", /^\/api\/libraries$/, async (req) => {
    const body = await readJSON(req);
    // An iPhone signed in to a Shelfmark account needs no signup code, and the library joins the account.
    const user = store.authenticateSession((req.headers.authorization || "").replace(/^Bearer /, ""));
    if (!user && SIGNUP_CODE && body.signupCode !== SIGNUP_CODE) throw Object.assign(new Error("That signup code isn't right."), { status: 403 });
    const { id, token } = store.createLibrary(String(body.name || "My library").slice(0, 120));
    if (user) store.addMembership(user.id, id);
    return { libraryId: id, token, onAccount: !!user };
  }],

  ["GET", /^\/api\/me$/, async (req) => { const a = auth(req); return { libraryId: a.libraryId, name: a.name, kind: a.kind }; }],

  // The iPhone renames its library, or deletes it (with everything in it) from the server.
  ["PATCH", /^\/api\/me$/, async (req) => {
    const a = auth(req);
    if (a.kind !== "device") throw Object.assign(new Error("Rename the library on your iPhone."), { status: 403 });
    const { name } = await readJSON(req);
    store.renameLibrary(a.libraryId, name);
    return { libraryId: a.libraryId, name: String(name || "My library").slice(0, 120) };
  }],

  ["DELETE", /^\/api\/me$/, async (req) => {
    const a = auth(req);
    if (a.kind !== "device") throw Object.assign(new Error("Delete the library on your iPhone."), { status: 403 });
    store.deleteLibrary(a.libraryId);
    return { ok: true };
  }],

  // A signed-in device asks for a short code to sign a browser in.
  ["POST", /^\/api\/login-codes$/, async (req) => {
    const a = auth(req);
    const { code, expiresAt } = store.createLoginCode(a.libraryId);
    const base = process.env.PUBLIC_URL || `http://${req.headers.host}`;
    return { code, expiresAt, url: `${base}/#/login/${code.replace("-", "")}` };
  }],

  ["POST", /^\/api\/login$/, async (req) => {
    const { code } = await readJSON(req);
    const r = store.redeemLoginCode(code);
    if (!r) throw Object.assign(new Error("That code has expired or isn't valid. Generate a new one on your iPhone."), { status: 401 });
    return r;
  }],

  ...accountRoutes(readJSON),

  ["POST", /^\/api\/logout$/, async (req) => { const a = auth(req); store.revokeToken(a.token); return { ok: true }; }],

  ["POST", /^\/api\/sync$/, async (req) => {
    const a = auth(req);
    const { since = 0, changes = [] } = await readJSON(req);
    return store.sync(a.libraryId, since, changes);
  }],

  ["PUT", /^\/api\/photos\/([A-Za-z0-9-]+)$/, async (req, m) => {
    const a = auth(req);
    const bytes = await readBody(req);
    if (!bytes.length) throw Object.assign(new Error("Empty photo"), { status: 400 });
    store.savePhoto(a.libraryId, m[1], bytes);
    return { ok: true };
  }],

  ["GET", /^\/api\/photos\/([A-Za-z0-9-]+)$/, async (req, m, res) => {
    const a = auth(req);
    const bytes = store.readPhoto(a.libraryId, m[1]);
    if (!bytes) throw Object.assign(new Error("No photo"), { status: 404 });
    send(res, 200, bytes, { "Content-Type": store.photoContentType(bytes), "Cache-Control": "private, max-age=86400" });
    return undefined;
  }],

  ["POST", /^\/api\/lookup$/, async (req) => {
    auth(req);
    const b = await readJSON(req);
    const record = await lookup({ title: b.title, authors: b.authors || [], publisher: b.publisher, spineText: b.spineText,
                                  designNotes: b.designNotes, isbn: b.isbn }, { deep: b.deep !== false && claudeAvailable() });
    return { record };
  }],

  // Possible matches for what the user knows (title, author/editor, other details).
  ["POST", /^\/api\/candidates$/, async (req) => {
    auth(req);
    const b = await readJSON(req);
    const candidates = await findCandidates({ title: b.title, authors: b.authors || [], publisher: b.publisher, keywords: b.keywords,
                                              isbn: b.isbn }, { deep: b.deep !== false && claudeAvailable() });
    return { candidates };
  }],

  ["POST", /^\/api\/identify-cover$/, async (req) => {
    auth(req);
    const bytes = await readBody(req);
    const type = store.photoContentType(bytes);
    if (!type.startsWith("image/")) throw Object.assign(new Error("Please upload a JPEG or PNG photo."), { status: 400 });
    const cover = await readCover(bytes.toString("base64"), type);
    const record = cover.title || cover.isbn
      ? await lookup({ title: [cover.title, cover.subtitle].filter(Boolean).join(": "), authors: cover.authors,
                       publisher: cover.publisher, isbn: (cover.isbn || "").replace(/\D/g, "") }, { deep: claudeAvailable() })
      : null;
    return { cover, record };
  }],

  // Options for a locally assigned call number: one per subject, from LC and library precedent.
  ["POST", /^\/api\/call-number-options$/, async (req) => {
    const a = auth(req);
    const { book } = await readJSON(req);
    if (!book || typeof book !== "object") throw Object.assign(new Error("No book given"), { status: 400 });
    return callNumberOptions(book, store.snapshot(a.libraryId).book);
  }],

  // The catalog as MARC 21 (ISO 2709 or MARCXML) or MODS, in call-number order.
  ["GET", /^\/api\/export$/, async (req, m, res) => {
    const a = auth(req);
    const format = new URL(req.url, "http://x").searchParams.get("format") || "mrc";
    if (!["mrc", "marcxml", "mods"].includes(format)) throw Object.assign(new Error("Unknown export format"), { status: 400 });
    const books = store.snapshot(a.libraryId).book.filter((b) => b.title)
      .sort((x, y) => (callSortKey(x.lcCallNumber) < callSortKey(y.lcCallNumber) ? -1 : callSortKey(x.lcCallNumber) > callSortKey(y.lcCallNumber) ? 1 : 0));
    const now = new Date();
    const date = now.toISOString().slice(0, 10);
    const [body, type, ext] = format === "mrc" ? [Buffer.from(toISO2709(books.map((b) => buildRecord(b, { now })))), "application/marc", "mrc"]
      : format === "marcxml" ? [Buffer.from(toMARCXML(books.map((b) => buildRecord(b, { now }))), "utf8"), "application/marcxml+xml; charset=utf-8", "xml"]
      : [Buffer.from(toMODS(books), "utf8"), "application/mods+xml; charset=utf-8", "mods.xml"];
    send(res, 200, body, { "Content-Type": type, "Content-Disposition": `attachment; filename="shelfmark-${date}.${ext}"`,
                           "Access-Control-Expose-Headers": "Content-Disposition" });
    return undefined;
  }],

  // Claude token usage and approximate cost for this library.
  ["GET", /^\/api\/usage$/, async (req) => { const a = auth(req); return aggregate(store.usageRows(a.libraryId)); }],

  // Catalog research shared by every library on this server, so a book researched once is never researched again.
  ["GET", /^\/api\/research-cache$/, async (req) => {
    auth(req);
    const key = new URL(req.url, "http://x").searchParams.get("key") || "";
    const record = store.researchCacheGet(key);
    if (!record) throw Object.assign(new Error("Not cached"), { status: 404 });
    return { key, record };
  }],

  ["POST", /^\/api\/research-cache$/, async (req) => {
    auth(req);
    const { key, record } = await readJSON(req);
    if (!key || !record || typeof record !== "object" || !record.title) throw Object.assign(new Error("A key and a record with a title are needed"), { status: 400 });
    store.researchCachePut(key, record);
    return { ok: true };
  }],

  ["POST", /^\/api\/ask$/, async (req) => {
    const a = auth(req);
    const { query } = await readJSON(req);
    if (!query?.trim()) return { interpretation: "", results: [] };
    const { text, books, complete } = catalogForAI(a.libraryId, query);
    if (!books.length) return { interpretation: "Your catalog is empty.", results: [] };
    const r = await askCatalog(query.trim(), text, { cache: complete });
    return { interpretation: r.interpretation,
             results: r.results.filter((h) => books[h.index - 1]).map((h) => ({ uid: books[h.index - 1].uid, reason: h.reason })) };
  }],
];

function serveStatic(req, res) {
  const url = new URL(req.url, "http://x");
  if (SHARED[url.pathname]) {
    res.writeHead(200, { "Content-Type": MIME[".js"], "Cache-Control": "no-cache" });
    return fs.createReadStream(SHARED[url.pathname]).pipe(res);
  }
  let p = path.normalize(decodeURIComponent(url.pathname)).replace(/^(\.\.[/\\])+/, "");
  let file = path.join(PUBLIC_DIR, p);
  if (!file.startsWith(PUBLIC_DIR)) return send(res, 403, { error: "Forbidden" });
  if (!fs.existsSync(file) || fs.statSync(file).isDirectory()) file = path.join(PUBLIC_DIR, "index.html");
  if (!fs.existsSync(file)) return send(res, 404, { error: "Not found" });
  res.writeHead(200, { "Content-Type": MIME[path.extname(file)] || "application/octet-stream", "Cache-Control": "no-cache" });
  fs.createReadStream(file).pipe(res);
}

const server = http.createServer(async (req, res) => {
  if (req.method === "OPTIONS") return send(res, 204, {});
  const url = new URL(req.url, "http://x");
  if (!url.pathname.startsWith("/api/")) return serveStatic(req, res);
  const route = routes.find(([method, re]) => method === req.method && re.test(url.pathname));
  if (!route) return send(res, 404, { error: "Not found" });
  try {
    // Usage of any Claude call made while handling the request is charged to the signed-in library.
    const who = store.authenticate((req.headers.authorization || "").replace(/^Bearer /, ""));
    const run = () => route[2](req, url.pathname.match(route[1]), res);
    const out = who ? await withLibrary(who.libraryId, run) : await run();
    if (out !== undefined) send(res, 200, out);
  } catch (e) {
    const status = e instanceof ClaudeUnavailable ? 503 : e.status || 500;
    if (status >= 500) console.error(e);
    send(res, status, { error: e.message || "Server error" });
  }
});

server.listen(PORT, () => {
  console.log(`Shelfmark server on http://localhost:${PORT}  (data: ${store.DATA_DIR})`);
  if (!claudeAvailable()) console.log("Note: ANTHROPIC_API_KEY is not set; AI search, cover reading and online research are off.");
});
