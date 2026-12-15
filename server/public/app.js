// Shelfback web companion. Plain JavaScript, no build step.
// Data comes from the Shelfback server, which syncs with the iPhone app.
// MARC records and call-number rules are shared with the server (and match the iPhone app).
import { normalizeCallNumber, callSortKey, buildRecord, marcText, normalizeAddedEntries, addedEntriesOf, shelfNeighbors, splitList,
         UNPUBLISHED_FORMS, unpublishedFormOf, isLocalSeries, nextLocalNumber } from "/marc.js";

/* ============================================================
   State, persistence, API
   ============================================================ */
const KINDS = ["room", "cluster", "bookcase", "shelf", "photo", "book"];
const emptyRecords = () => ({ room: {}, cluster: {}, bookcase: {}, shelf: {}, photo: {}, book: {} });
// The current library's token and name; every library this browser is signed in to (accounts);
// and, per library, a cached copy of its records and the edits still waiting to be sent.
const LS = { token: "sm.token", cache: "sm.cache", pending: "sm.pending", lib: "sm.library", accounts: "sm.accounts", session: "sm.session", user: "sm.user" };
const keyFor = (base, libraryId) => `${base}.${libraryId}`;
const readJSONKey = (k, fallback) => { try { return JSON.parse(localStorage.getItem(k) || "null") ?? fallback; } catch { return fallback; } };

const state = {
  token: localStorage.getItem(LS.token) || "",
  library: readJSONKey(LS.lib, null),
  cursor: 0,
  records: emptyRecords(),
  pending: [],
  health: { claude: false },
  lastSync: null, syncing: false, syncError: null,
  catalog: { q: "", mode: "keyword", sort: "call", layout: "list", limit: 200, ask: null, asking: false },
  finder: { mode: "plan" },
  review: { index: null, shelf: null },
};

/** Libraries this browser is signed in to: [{ token, libraryId, name }]. */
function accounts() {
  const list = readJSONKey(LS.accounts, []);
  if (!list.length && state.token && state.library) {
    // Signed in before libraries could be switched: that sign-in becomes the first account.
    const seeded = [{ token: state.token, libraryId: state.library.libraryId, name: state.library.name }];
    localStorage.setItem(LS.accounts, JSON.stringify(seeded));
    return seeded;
  }
  return list;
}
const saveAccounts = (list) => localStorage.setItem(LS.accounts, JSON.stringify(list));

/** Loads the current library's cached records and waiting edits. */
function loadLibraryData() {
  state.records = emptyRecords(); state.cursor = 0; state.pending = [];
  const id = state.library?.libraryId;
  if (!id) return;
  // Move data saved before caches were kept per library.
  for (const base of [LS.cache, LS.pending]) {
    const old = localStorage.getItem(base);
    if (old === null) continue;
    if (base === LS.pending || readJSONKey(base, {})?.library === id) localStorage.setItem(keyFor(base, id), old);
    localStorage.removeItem(base);
  }
  const c = readJSONKey(keyFor(LS.cache, id), null);
  if (c) { state.cursor = c.cursor || 0; state.records = { ...emptyRecords(), ...c.records }; }
  state.pending = readJSONKey(keyFor(LS.pending, id), []);
}
loadLibraryData();

let saveTimer;
function persist(now = false) {
  clearTimeout(saveTimer);
  const id = state.library?.libraryId;
  if (!id) return;
  const write = () => {
    try {
      localStorage.setItem(keyFor(LS.cache, id), JSON.stringify({ library: id, cursor: state.cursor, records: state.records }));
    } catch { /* storage full: the server remains the source of truth */ }
    localStorage.setItem(keyFor(LS.pending, id), JSON.stringify(state.pending));
  };
  if (now) write(); else saveTimer = setTimeout(write, 300);
}

async function api(path, { method = "GET", body, raw } = {}) {
  const headers = { Authorization: `Bearer ${state.token}` };
  if (body !== undefined && !raw) headers["Content-Type"] = "application/json";
  const res = await fetch(path, { method, headers, body: raw ? body : body !== undefined ? JSON.stringify(body) : undefined });
  if (res.status === 401 && state.token) { signOut(false); throw new Error("Signed out"); }
  const isJSON = (res.headers.get("content-type") || "").includes("json");
  const data = isJSON ? await res.json() : await res.blob();
  if (!res.ok) throw new Error(data?.error || `Request failed (${res.status})`);
  return data;
}

/* ============================================================
   Sync: push pending edits, pull everything newer than the cursor
   ============================================================ */
let syncTimer, syncQueued = false, syncGeneration = 0;
async function sync() {
  if (!state.token) return;
  if (state.syncing) { syncQueued = true; return; }
  state.syncing = true; renderSyncBox();
  const sending = state.pending.slice();
  const generation = syncGeneration;
  try {
    const r = await api("/api/sync", { method: "POST", body: { since: state.cursor, changes: sending } });
    if (generation !== syncGeneration) return; // switched libraries while this was in flight
    // Drop what we sent (anything edited again meanwhile stays queued).
    state.pending = state.pending.filter((p) => !sending.some((s) => s.kind === p.kind && s.uid === p.uid && s.updatedAt === p.updatedAt));
    let touched = r.changes.length > 0;
    for (const c of r.changes) {
      if (!KINDS.includes(c.kind)) continue;
      if (c.deleted) delete state.records[c.kind][c.uid];
      else state.records[c.kind][c.uid] = { ...c.data, uid: c.uid, _updatedAt: c.updatedAt };
    }
    state.cursor = r.cursor;
    state.lastSync = new Date();
    state.syncError = null;
    persist();
    if (touched) render();
  } catch (e) {
    if (generation === syncGeneration) state.syncError = e.message;
  } finally {
    if (generation === syncGeneration) {
      state.syncing = false; renderSyncBox();
      if (syncQueued) { syncQueued = false; sync(); }
    }
  }
}
const scheduleSync = (ms = 500) => { clearTimeout(syncTimer); syncTimer = setTimeout(sync, ms); };
setInterval(() => { if (document.visibilityState === "visible") sync(); }, 15000);
document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible") sync(); });

const clean = (rec) => { const { uid, _updatedAt, ...data } = rec; return data; };

/** Local edit: update immediately, queue for the server, sync shortly. */
function update(kind, uid, patch) {
  const rec = state.records[kind][uid];
  if (!rec) return;
  Object.assign(rec, patch);
  queue(kind, uid, { data: clean(rec) });
}
function removeRecord(kind, uid) {
  delete state.records[kind][uid];
  queue(kind, uid, { deleted: true });
}
function queue(kind, uid, change) {
  state.pending = state.pending.filter((p) => !(p.kind === kind && p.uid === uid));
  state.pending.push({ kind, uid, updatedAt: Date.now(), ...change });
  persist(); render(); scheduleSync();
}

/* ============================================================
   Derived data
   ============================================================ */
const all = (kind) => Object.values(state.records[kind]);
const books = () => all("book");
const bySort = (a, b) => (a.sortOrder ?? 0) - (b.sortOrder ?? 0);
const rooms = () => all("room").sort(bySort);
const clustersOf = (room) => all("cluster").filter((c) => c.roomUid === room.uid).sort(bySort);
const casesIn = (cluster) => all("bookcase").filter((b) => b.clusterUid === cluster.uid).sort(bySort);
const roomOfCase = (bc) => { const c = state.records.cluster[bc?.clusterUid]; return c && state.records.room[c.roomUid]; };
const clusterName = (c) => c.name || `Cluster ${(c.sortOrder ?? 0) + 1}`;
/** Every bookcase in walking order: room by room, cluster by cluster, then any not yet placed. */
function cases() {
  const placed = rooms().flatMap((r) => clustersOf(r).flatMap(casesIn));
  const seen = new Set(placed.map((b) => b.uid));
  return [...placed, ...all("bookcase").filter((b) => !seen.has(b.uid)).sort(bySort)];
}
const shelvesOf = (bc) => all("shelf").filter((s) => s.bookcaseUid === bc.uid).sort((a, b) => a.number - b.number);
const booksOn = (shelf) => books().filter((b) => b.shelfUid === shelf.uid).sort((a, b) => (a.position ?? 0) - (b.position ?? 0));
const shelfOf = (b) => state.records.shelf[b.shelfUid];
const caseOf = (shelf) => shelf && state.records.bookcase[shelf.bookcaseUid];
const photoOf = (b) => state.records.photo[b.photoUid];

function address(b) {
  const s = shelfOf(b), c = caseOf(s);
  return s && c ? `${c.code}-${s.number}-${String(b.position ?? 0).padStart(2, "0")}` : (b.shelfUid ? "—" : "Not on shelf");
}
function describe(b) {
  const s = shelfOf(b), c = caseOf(s);
  if (!s || !c) return b.lastAddress ? `Not on shelf · last at ${b.lastAddress}` : "Not on a shelf";
  const room = roomOfCase(c)?.name || c.room;
  return `${c.name}${room ? ` in ${room}` : ""}, shelf ${s.number} from the top, book ${b.position} from the left`;
}
const subjectsOf = (b) => String(b.subjectsText || "").split("|").map((s) => s.trim()).filter(Boolean);
const genresOf = (b) => splitList(b.genresText);
/** Cataloged without an LC record: the owner accepted that none exists, or assigned the call number locally. */
const catalogedLocally = (b) => !!(b.noLCRecord || b.callNumberLocal);
const statusOf = (b) => b.catalogStatusRaw || "pending";
const isUnidentified = (b) => !b.title || statusOf(b) === "pending";
function drawingWidth(b) {
  const w = Math.max((b.boxX1 ?? 0) - (b.boxX0 ?? 0), 0.004);
  const p = photoOf(b);
  return p && p.pixelHeight > 0 ? w * p.pixelWidth / p.pixelHeight : w * 4;
}
/** The part of a photo that is shelf (fractions of its width): the ends Claude measured when scanning,
 *  or, for older scans, the stretch from the first book to the last in that photo. Same rule as the iPhone. */
function photoSpan(p, books) {
  if (p.shelfX0 >= 0 && p.shelfX1 > p.shelfX0 + 0.02 && p.shelfX1 <= 1.0001) return [p.shelfX0, Math.min(p.shelfX1, 1)];
  const own = books.filter((b) => b.photoUid === p.uid && (b.boxX1 ?? 0) > (b.boxX0 ?? 0));
  if (!own.length) return [0, 1];
  const lo = Math.min(...own.map((b) => b.boxX0)), hi = Math.max(...own.map((b) => b.boxX1));
  return Math.min(hi, 1) > Math.max(lo, 0) ? [Math.max(lo, 0), Math.min(hi, 1)] : [0, 1];
}
/** A shelf as photographed: the shelf part of its photos side by side, measured in photo-height units. */
function shelfUnits(shelf) {
  const photos = all("photo").filter((p) => p.shelfUid === shelf.uid && p.pixelWidth > 0 && p.pixelHeight > 0)
    .sort((a, b) => (a.order ?? 0) - (b.order ?? 0));
  const books = booksOn(shelf);
  const offset = {}, start = {}; let units = 0;
  for (const p of photos) {
    const [x0, x1] = photoSpan(p, books);
    offset[p.uid] = units; start[p.uid] = x0;
    units += (p.pixelWidth / p.pixelHeight) * (x1 - x0);
  }
  return { offset, start, units };
}
const median = (xs) => { const v = xs.filter((x) => Number.isFinite(x)).sort((a, b) => a - b); return v.length ? v[Math.floor(v.length / 2)] : null; };

/** Drawn shelf height for a bookcase: the shelves' real proportions as framed in their photos. */
function caseShelfHeight(shelves, innerW, fallback) {
  const ratios = shelves.map(shelfUnits).filter((u) => u.units > 0).map((u) => 1 / u.units);
  const r = median(ratios);
  return r ? innerW * Math.min(0.5, Math.max(0.12, r)) : (fallback ?? innerW * 0.28);
}

/** Where each book sits on its shelf, as in the photo: a full shelf spans edge to edge, gaps stay where they are.
 *  Width and height are both fractions of the shelf opening, so proportions are true. */
function shelfLayout(shelf, innerW, shelfH) {
  const list = booksOn(shelf);
  const { offset, start, units } = shelfUnits(shelf);
  const heights = list.map((b) => (b.boxY1 ?? 0) - (b.boxY0 ?? 0)).filter((h) => h > 0.01);
  const typicalH = median(heights) ?? 0.8;
  const packed = !(units > 0);
  const total = packed ? Math.max(list.reduce((a, b) => a + drawingWidth(b), 0), 0.0001) : units;
  const scale = innerW / total;
  let cursor = 0;
  return list.map((b) => {
    const p = photoOf(b);
    const h = ((b.boxY1 ?? 0) - (b.boxY0 ?? 0)) > 0.01 ? b.boxY1 - b.boxY0 : typicalH;
    let x0, x1;
    if (!packed && p && offset[p.uid] !== undefined) {
      const aspect = p.pixelWidth / p.pixelHeight;
      x0 = offset[p.uid] + Math.max((b.boxX0 ?? 0) - start[p.uid], 0) * aspect;
      x1 = offset[p.uid] + Math.max((b.boxX1 ?? 0) - start[p.uid], 0) * aspect;
      // A book a little past a measured end stays on the shelf.
      const w = x1 - x0; x0 = Math.min(Math.max(x0, 0), Math.max(total - w, 0)); x1 = x0 + w;
    } else { x0 = cursor; x1 = cursor + drawingWidth(b); }
    cursor = Math.max(cursor, x1);
    return { b, left: x0 * scale, width: Math.max((x1 - x0) * scale, 1.5), height: Math.min(h, 1) * shelfH };
  });
}
function shortTitle(t) {
  let s = t || "Unidentified"; const c = s.search(/[:;]/); if (c > 0) s = s.slice(0, c);
  for (const a of ["The ", "A ", "An "]) if (s.startsWith(a) && s.length > a.length + 3) s = s.slice(a.length);
  return s.trim();
}
function surname(b) {
  if (b.authorHeading?.includes(",")) return b.authorHeading.split(",")[0];
  return (String(b.authorsText || "").split(",")[0] || "").trim().split(" ").pop() || "";
}

// LC conventions (same rules as the iPhone app and server)
const classLetters = (c) => (isLocalSeries(c) ? "" : (String(c || "").match(/^[A-Za-z]+/) || [""])[0].toUpperCase());
/** Plain ordinal comparison, so books without a call number ("~") sort after every class. */
const cmp = (x, y) => (x < y ? -1 : x > y ? 1 : 0);
function normalizeSubjects(list) {
  const seen = new Set();
  return list.map((h) => h.replace(/[—–]/g, " -- ").replace(/\s*--\s*/g, " -- ").replace(/^[\s.;,]+|[\s.;,]+$/g, ""))
    .filter((h) => h && !seen.has(h.toLowerCase()) && seen.add(h.toLowerCase()));
}
function labelLines(c) {
  const m = normalizeCallNumber(c).match(/^([A-Z]+)(\d+(?:\.\d+)?)(\.[A-Z]\d+)?\s*(.*)$/);
  if (!m) return c ? [c] : [];
  return [m[1], m[2], m[3] || "", ...m[4].split(" ")].filter(Boolean);
}
const searchBlob = (b) => [b.title, b.subtitle, b.authorsText, b.authorHeading, b.titleOriginal, b.authorsOriginal, b.language, b.spineText, b.publisher, b.edition, b.year,
  b.isbn, b.lccn, b.lcCallNumber, b.subjectsText, address(b), b.notes, b.genresText, b.catalogNotes, b.tableOfContents, b.addedEntries,
  b.physicalDescription, b.oclcNumber].join(" ").toLowerCase();

// Matching (same rules as the iPhone app and server)
const STOP = new Set(["the", "a", "an", "of", "and", "in", "on", "to", "for"]);
const tokens = (s) => new Set(String(s || "").toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").split(/[^a-z0-9]+/).filter((t) => t.length > 1 && !STOP.has(t)));
function titleScore(q, c) {
  const a = tokens(q), b = tokens(c); if (!a.size || !b.size) return 0;
  let n = 0; for (const t of a) if (b.has(t)) n++;
  return 0.75 * n / a.size + 0.25 * n / b.size;
}
function coverage(title, text) { const t = tokens(title), x = tokens(text); if (!t.size) return 0; let n = 0; for (const w of t) if (x.has(w)) n++; return n / t.size; }
const surnameOf = (n) => { n = String(n || "").trim(); return (n.includes(",") ? n.split(",")[0] : n.split(/\s+/).at(-1) || "").toLowerCase(); };
const splitNames = (s) => String(s || "").split(",").map((x) => x.trim()).filter(Boolean);

/** Why a book's record looks like it's for a different book than its spine, or null. Confirmed books are trusted. */
function mismatch(b) {
  if (b.verified || b.noLCRecord || b.unpublished || !b.title || statusOf(b) === "pending") return null;
  const rec = `${b.title} ${b.subtitle || ""}`;
  if (b.spineTitle) {
    if (titleScore(b.spineTitle, rec) < 0.5 && titleScore(b.title, b.spineTitle) < 0.5) return `Spine reads “${b.spineTitle}”`;
    const want = splitNames(b.spineAuthors).map(surnameOf).filter((w) => w.length > 1);
    const names = `${b.authorsText || ""} ${b.authorHeading || ""}`.toLowerCase();
    if (want.length && names.trim() && !want.some((w) => names.includes(w))) return `Spine names ${b.spineAuthors}`;
    return null;
  }
  const spine = String(b.spineText || "").trim();
  return spine && coverage(b.title, spine) < 0.5 ? `Spine reads “${spine}”` : null;
}

const BLANK = { title: "", subtitle: "", authorsText: "", authorHeading: "", publisher: "", edition: "", publicationPlace: "", year: "",
                isbn: "", lccn: "", lcCallNumber: "", lcClass: "", callNumberSource: "", subjectsText: "", catalogSource: "", catalogURL: "",
                physicalDescription: "", genresText: "", tableOfContents: "", catalogNotes: "", addedEntries: "", recordSource: "", oclcNumber: "",
                callNumberLocal: false, callNumberBasis: "", noLCRecord: false, unpublished: false, unpublishedFormRaw: "", titleDevised: false };
const LOCAL_BASIS = "Local series for unpublished items";
const LOCAL_CALL_FIELDS = ["lcCallNumber", "lcClass", "callNumberSource", "callNumberLocal", "callNumberBasis", "noLCRecord", "catalogStatusRaw"];

/** Looks a book up again from its spine (title and author verified, LC last) and replaces its record. */
async function repairFromSpine(uid) {
  const b = state.records.book[uid]; if (!b) return null;
  const was = b.title;
  const body = b.spineTitle ? { title: b.spineTitle, authors: splitNames(b.spineAuthors), designNotes: b.graphicNotes }
                            : { title: "", authors: [], spineText: b.spineText, designNotes: b.graphicNotes };
  const res = await api("/api/lookup", { method: "POST", body });
  if (res.record) {
    const r = applyRecord({ ...b, ...BLANK }, res.record);
    if (!r.authorsText) r.authorsText = b.spineAuthors || "";
    update("book", uid, { ...BLANK, ...r });
    return { uid, was, now: state.records.book[uid].title, fixed: true };
  }
  update("book", uid, { ...BLANK, title: b.spineTitle || "", authorsText: b.spineAuthors || "", catalogStatusRaw: b.spineTitle ? "notFound" : "pending" });
  return { uid, was, fixed: false };
}

const isAuthoritative = (r) => !!r.lcCallNumber && !/proposed/i.test(r.callNumberSource || "");

/**
 * Applies a catalog record from the server to a book, the same way the iPhone app does. A locally assigned
 * call number survives a record without an LC number, and also one with an LC number when `keepLocal` is set.
 */
function applyRecord(b, r, { keepLocal = false } = {}) {
  const authoritative = isAuthoritative(r);
  const out = {
    title: r.title || b.title, subtitle: r.subtitle || "", authorsText: r.authors?.length ? r.authors.join(", ") : b.authorsText,
    authorHeading: r.authorHeading || "", publisher: r.publisher || b.publisher, edition: r.edition || "", publicationPlace: r.place || "",
    year: r.year || "", isbn: r.isbn || "", lccn: r.lccn || "", lcCallNumber: normalizeCallNumber(r.lcCallNumber), lcClass: classLetters(r.lcCallNumber),
    callNumberSource: r.callNumberSource || "", subjectsText: (r.subjects || []).join(" | "), catalogSource: (r.sources || []).join(" + "),
    catalogURL: r.catalogURL || "", catalogStatusRaw: authoritative ? "matched" : "partial",
    physicalDescription: r.physicalDescription || b.physicalDescription || "", genresText: r.genres?.length ? r.genres.join(" | ") : b.genresText || "",
    tableOfContents: r.tableOfContents || b.tableOfContents || "", catalogNotes: r.catalogNotes?.length ? r.catalogNotes.join("\n") : b.catalogNotes || "",
    addedEntries: r.addedEntries?.length ? r.addedEntries.join("\n") : b.addedEntries || "", oclcNumber: r.oclcNumber || b.oclcNumber || "",
    recordSource: r.recordSource || b.recordSource || "",
  };
  if (b.callNumberLocal && (keepLocal || !authoritative)) for (const k of LOCAL_CALL_FIELDS) out[k] = b[k] ?? BLANK[k] ?? "";
  else if (authoritative) {
    Object.assign(out, { callNumberLocal: false, callNumberBasis: "" });
    if (r.callNumberSource === "Library of Congress") { out.recordSource = r.recordSource || "Library of Congress"; out.noLCRecord = false; }
  }
  return out;
}

/* ============================================================
   Small rendering helpers
   ============================================================ */
const $ = (s, root = document) => root.querySelector(s);
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
// The bookcase's own code (room, cluster, case) is everything before shelf and book.
const badge = (a, lg) => {
  if (!String(a).includes("-")) return `<span class="badge${lg ? " lg" : ""}"><span>${esc(a)}</span></span>`;
  const parts = String(a).split("-"), n = Math.max(parts.length - 2, 1);
  return `<span class="badge${lg ? " lg" : ""}">${parts.map((p, i) => `<span class="${i < n ? "loc" : ""}${i < n - 1 ? " join" : ""}">${esc(p)}</span>`).join("")}</span>`;
};
const lum = (hex) => { const v = parseInt(String(hex || "#888888").replace("#", ""), 16); return isNaN(v) ? .5 : (0.299 * (v >> 16 & 255) + 0.587 * (v >> 8 & 255) + 0.114 * (v & 255)) / 255; };
const validHex = (h) => /^#?[0-9a-fA-F]{6}$/.test(h || "");
function inkFor(b) {
  const base = validHex(b.colorHex) ? b.colorHex : "#3a3a40";
  if (validHex(b.accentColorHex) && Math.abs(lum(b.accentColorHex) - lum(base)) > .35) return b.accentColorHex.startsWith("#") ? b.accentColorHex : `#${b.accentColorHex}`;
  return lum(base) > .6 ? "#111" : "#fff";
}
/** A spine in its measured color with its title along it, reading top to bottom. */
function spine(b, w, h, { cls = "", title = true, author = true } = {}) {
  const color = validHex(b.colorHex) ? (b.colorHex.startsWith("#") ? b.colorHex : `#${b.colorHex}`) : "#3a3a40";
  const natural = Math.min(w * 0.5, 13, h * 0.1);
  const fs = natural >= 3 ? natural : Math.min(3, w * 0.9);
  const showT = title && fs >= 2.5;
  const showA = showT && author && h >= 70 && natural >= 5;
  const pad = Math.max(h * 0.05, 2);
  const label = showT ? `<span class="vt" style="font-size:${fs.toFixed(2)}px;color:${inkFor(b)};padding:${pad}px 0"><span>${esc(shortTitle(b.title))}</span>${showA ? `<span style="font-size:${(fs * .8).toFixed(2)}px;font-weight:500;opacity:.9">${esc(surname(b))}</span>` : ""}</span>` : "";
  return `<div class="sw ${cls}" data-book="${b.uid}" style="width:${w.toFixed(2)}px;height:${h.toFixed(2)}px;background:linear-gradient(90deg,rgba(255,255,255,.10),transparent 45%,rgba(0,0,0,.18)),${color}">${label}</div>`;
}
const statusDot = (b) => {
  if (b.unpublished) return `<span class="status unpublished"><i></i>Unpublished</span>`;
  const s = statusOf(b);
  const t = catalogedLocally(b) && s !== "pending" ? "Cataloged without LC record"
    : { matched: "LC record", partial: "Partial record", notFound: "No LC record", pending: "Not cataloged" }[s] || s;
  return `<span class="status ${s}"><i></i>${t}</span>`;
};
function toast(msg) {
  const root = $("#toast-root");
  root.innerHTML = "";                       // one message at a time
  const t = document.createElement("div"); t.className = "toast"; t.textContent = msg;
  root.appendChild(t); setTimeout(() => t.remove(), 2400);
}
const icon = {
  catalog: '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="3" y="4" width="4" height="16" rx="1"/><rect x="8.5" y="2" width="4" height="18" rx="1"/><rect x="14" y="5" width="3.5" height="15" rx="1" transform="rotate(-12 16 12)"/><rect x="2" y="20.5" width="20" height="1.5" rx=".7"/></svg>',
  finder: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="8"/><circle cx="12" cy="12" r="3" fill="currentColor"/><path d="M12 1v4M12 19v4M1 12h4M19 12h4"/></svg>',
  subjects: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 12V4a1 1 0 0 1 1-1h8l9 9-9 9-9-9z"/><circle cx="8" cy="8" r="1.5" fill="currentColor"/></svg>',
  review: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="9"/><path d="m8 12 3 3 5-6"/></svg>',
  settings: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M4 6h10M18 6h2M4 12h4M12 12h8M4 18h12"/><circle cx="16" cy="6" r="2"/><circle cx="10" cy="12" r="2"/><circle cx="18" cy="18" r="2"/></svg>',
  search: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg>',
  scope: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4"><circle cx="12" cy="12" r="7"/><circle cx="12" cy="12" r="2" fill="currentColor"/></svg>',
};

/* ============================================================
   Photos (fetched with the auth header, cached as object URLs)
   ============================================================ */
const photoURLs = {}, photoLoading = {};
function photoURL(uid) {
  if (photoURLs[uid]) return Promise.resolve(photoURLs[uid]);
  if (!photoLoading[uid]) {
    photoLoading[uid] = api(`/api/photos/${uid}`).then((blob) => (photoURLs[uid] = URL.createObjectURL(blob))).catch(() => null);
  }
  return photoLoading[uid];
}
/** Fills <img data-photo="uid"> elements after a render. */
function hydratePhotos(root = document) {
  root.querySelectorAll("img[data-photo]").forEach(async (img) => {
    const url = await photoURL(img.dataset.photo);
    if (url) { img.src = url; img.closest("[data-photo-wrap]")?.classList.remove("nophoto"); }
    else img.closest("[data-photo-wrap]")?.replaceWith(Object.assign(document.createElement("div"), { className: "muted", textContent: "Photo not uploaded yet." }));
  });
}

/* ============================================================
   Router and shell
   ============================================================ */
const route = () => {
  const h = location.hash.replace(/^#\/?/, "");
  const [name, ...rest] = h.split("/");
  return { name: name || "catalog", arg: rest.map(decodeURIComponent).join("/") };
};
const go = (path) => { location.hash = `#/${path}`; };
window.addEventListener("hashchange", () => { render(); $(".main")?.scrollTo(0, 0); });

function render() {
  const r = route();
  if (r.name === "login") return renderSignIn(r.arg);
  if (!state.token) return renderSignIn();
  if (!$(".shell")) {
    $("#app").innerHTML = `<div class="shell"><nav class="side"></nav><main class="main"></main></div>`;
  }
  renderSide(r.name);
  const main = $(".main");
  const views = { catalog: viewCatalog, book: viewBook, subjects: viewSubjects, subject: viewSubject, genre: viewGenre, finder: viewFinder,
                  bookcase: viewBookcase, review: viewReview, settings: viewSettings, check: viewCheck };
  (views[r.name] || viewCatalog)(main, r.arg);
}

function renderSide(name) {
  const top = { book: "catalog", subject: "subjects", genre: "subjects", bookcase: "finder", check: "settings" }[name] || name;
  const items = [["catalog", "Catalog"], ["finder", "Finder"], ["subjects", "Subjects"], ["review", "Review"], ["settings", "Settings"]];
  $(".side").innerHTML = `
    <div class="brand">Shelf<span>back</span></div>
    ${librarySwitcher()}
    ${items.map(([k, l]) => `<a class="nav ${top === k ? "on" : ""}" href="#/${k}">${icon[k]}<span>${l}</span></a>`).join("")}
    <div class="grow"></div>
    <div class="syncbox" id="syncbox"></div>`;
  renderSyncBox();
}
function librarySwitcher() {
  const list = accounts();
  const current = state.library?.libraryId;
  return `<label class="libswitch"><span class="label">Library</span>
    <select id="libsel" aria-label="Library">
      ${list.map((a) => `<option value="${esc(a.libraryId)}" ${a.libraryId === current ? "selected" : ""}>${esc(a.name || "Library")}</option>`).join("")}
      <option value="__add">Add a library…</option>
    </select></label>`;
}
document.addEventListener("change", (e) => {
  if (e.target.id !== "libsel") return;
  const v = e.target.value;
  if (v === "__add") { e.target.value = state.library?.libraryId || ""; go("login"); }
  else switchLibrary(v);
});

/** Makes another signed-in library the current one. */
function activate(account) {
  persist(true);
  syncGeneration++; state.syncing = false; syncQueued = false;
  state.token = account.token;
  state.library = { libraryId: account.libraryId, name: account.name };
  localStorage.setItem(LS.token, account.token); localStorage.setItem(LS.lib, JSON.stringify(state.library));
  loadLibraryData();
  state.lastSync = null; state.syncError = null;
  state.catalog = { ...state.catalog, q: "", ask: null, asking: false, limit: 200 };
  state.review = { index: null, shelf: null };
}
function switchLibrary(libraryId) {
  if (libraryId === state.library?.libraryId) return;
  const account = accounts().find((a) => a.libraryId === libraryId);
  if (!account) return;
  activate(account);
  history.replaceState(null, "", "#/catalog");
  render(); sync(); refreshLibraryName();
  toast(`Switched to ${account.name || "library"}`);
}
/** Picks up a rename made on the iPhone. */
async function refreshLibraryName() {
  try {
    const me = await api("/api/me");
    if (!me?.libraryId || me.libraryId !== state.library?.libraryId || me.name === state.library.name) return;
    state.library.name = me.name;
    localStorage.setItem(LS.lib, JSON.stringify(state.library));
    saveAccounts(accounts().map((a) => (a.libraryId === me.libraryId ? { ...a, name: me.name } : a)));
    renderSide(route().name);
  } catch {}
}

function renderSyncBox() {
  const el = $("#syncbox"); if (!el) return;
  const n = books().length;
  const when = state.lastSync ? state.lastSync.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" }) : "—";
  el.innerHTML = `<b>${esc(state.library?.name || "Library")}</b><br>${n} books<br>
    <span class="dotlive ${state.syncError ? "off" : ""}"></span>${state.syncing ? "Syncing…" : state.syncError ? "Offline — will retry" : `Synced ${when}`}
    ${state.pending.length ? `<br>${state.pending.length} change${state.pending.length === 1 ? "" : "s"} waiting` : ""}`;
}

/* ============================================================
   Sign in
   ============================================================ */
function renderSignIn(code = "") {
  const palette = ["#B23A2E", "#E8DCC0", "#1F3A5F", "#FF5A1F", "#2E2E2E", "#6B8F71"];
  $("#app").innerHTML = `<div class="signin"><div class="box">
    <div class="minis">${palette.map((c, i) => `<div class="sw" style="width:${20 + (i % 3) * 6}px;height:${80 + (i * 37) % 40}px;background:${c}"></div>`).join("")}</div>
    <h1>Shelf<span>back</span></h1>
    <p class="muted" style="margin-top:6px">${state.token ? "Add another of your libraries to this browser." : "Your shelves, indexed, on the web."}</p>
    <form id="signin"><input class="codein" id="code" inputmode="numeric" autocomplete="one-time-code" maxlength="7" placeholder="000-000" value="${esc(code)}">
    <button class="btn" style="width:100%">Sign in</button></form>
    ${state.health.appleWeb ? `<button class="btn apple" id="apple-signin" style="width:100%;margin-top:10px">Sign in with Apple</button>` : ""}
    ${passkeysSupported() ? `<button class="btn ghost" id="passkey-signin" style="width:100%;margin-top:10px">Sign in with a passkey</button>` : ""}
    <p id="signin-msg" class="muted" style="margin-top:12px;min-height:20px"></p>
    <div class="steps">${state.health.appleWeb ? "Sign in with the same Apple ID you use in Shelfback on your iPhone, or with a passkey. " : "If you've added a passkey for your Shelfback account, use it to sign in. "}Otherwise, to get a code: open <b>Shelfback</b> on your iPhone, go to <b>Settings › Account</b> (or <b>Settings › Web companion</b> for a single library) and tap <b>Sign in a browser</b>. Codes last ten minutes. You can also send yourself the sign-in link from the same screen.</div>
    ${state.token ? `<p style="margin-top:14px"><a class="signal" href="#/catalog">Cancel</a></p>` : ""}
  </div></div>`;
  const submit = async (e) => {
    e?.preventDefault();
    const v = $("#code").value;
    $("#signin-msg").textContent = "Signing in…";
    try {
      const res = await fetch("/api/login", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ code: v }) });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error);
      if (data.account) return await signedInToAccount(data.account, { offerPasskey: true });
      const account = { token: data.token, libraryId: data.libraryId, name: data.name };
      // Signing in again to a library already here replaces its old sign-in.
      saveAccounts([...accounts().filter((a) => a.libraryId !== account.libraryId), account]);
      activate(account);
      history.replaceState(null, "", "#/catalog");
      await sync(); render();
    } catch (err) { $("#signin-msg").textContent = err.message; }
  };
  $("#signin").addEventListener("submit", submit);
  $("#apple-signin")?.addEventListener("click", async () => {
    $("#signin-msg").textContent = "Signing in with Apple…";
    try { await signedInToAccount(await appleSignIn()); }
    catch (err) { $("#signin-msg").textContent = /popup_closed|user_cancelled/.test(err?.error || err?.message || "") ? "" : (err.message || err.error || "Sign in with Apple didn't finish."); }
  });
  $("#passkey-signin")?.addEventListener("click", async () => {
    $("#signin-msg").textContent = "Waiting for your passkey…";
    try { await signedInToAccount(await passkeySignIn()); }
    catch (err) { $("#signin-msg").textContent = err.name === "NotAllowedError" ? "" : err.message; }
  });
  $("#code").addEventListener("input", (e) => {
    const d = e.target.value.replace(/\D/g, "").slice(0, 6);
    e.target.value = d.length > 3 ? `${d.slice(0, 3)}-${d.slice(3)}` : d;
  });
  if (code.replace(/\D/g, "").length === 6) { $("#code").value = `${code.slice(0, 3)}-${code.slice(3, 6)}`; submit(); }
}

/** Signs this browser out of the current library; another signed-in library, if any, takes its place. */
function signOut(callServer = true) {
  const id = state.library?.libraryId;
  if (callServer) api("/api/logout", { method: "POST" }).catch(() => {});
  clearTimeout(saveTimer);
  const forget = () => { if (id) { localStorage.removeItem(keyFor(LS.cache, id)); localStorage.removeItem(keyFor(LS.pending, id)); } };
  const rest = accounts().filter((a) => a.libraryId !== id);
  saveAccounts(rest);
  if (rest.length) {
    state.library = null; // so switching doesn't save this library's data again
    activate(rest[0]);
    forget();
    history.replaceState(null, "", "#/catalog");
    render(); sync(); refreshLibraryName();
    return;
  }
  forget();
  syncGeneration++; state.syncing = false;
  state.token = ""; state.library = null; state.records = emptyRecords(); state.cursor = 0; state.pending = [];
  [LS.token, LS.lib, LS.cache, LS.pending, LS.accounts].forEach((k) => localStorage.removeItem(k));
  if (callServer) endAccountSession();
  location.hash = "#/catalog"; render();
}


/* ============================================================
   Shelfback account: passkeys, and every library on the account
   ============================================================ */
const session = () => localStorage.getItem(LS.session) || "";
const accountUser = () => readJSONKey(LS.user, null);
const passkeysSupported = () => !!window.PublicKeyCredential && !!navigator.credentials;

async function accountAPI(path, { method = "GET", body } = {}) {
  const res = await fetch(path, { method, headers: { Authorization: `Bearer ${session()}`, "Content-Type": "application/json" },
                                  body: body !== undefined ? JSON.stringify(body) : undefined });
  const data = await res.json().catch(() => ({}));
  if (res.status === 401 && path.startsWith("/api/account")) { localStorage.removeItem(LS.session); localStorage.removeItem(LS.user); }
  if (!res.ok) throw new Error(data.error || `Request failed (${res.status})`);
  return data;
}

/** After an account sign-in (passkey or account code): keeps the session and adds every library on the account. */
async function signedInToAccount(data, { offerPasskey = false } = {}) {
  localStorage.setItem(LS.session, data.sessionToken);
  localStorage.setItem(LS.user, JSON.stringify(data.user));
  const libs = data.libraries.map((l) => ({ token: l.token, libraryId: l.libraryId, name: l.name }));
  if (!libs.length) {
    $("#signin-msg").textContent = "You're signed in, but your account has no libraries yet. On your iPhone, open Settings › Account and add your library.";
    return;
  }
  const ids = new Set(libs.map((l) => l.libraryId));
  saveAccounts([...accounts().filter((a) => !ids.has(a.libraryId)), ...libs]);
  activate(libs.find((l) => l.libraryId === state.library?.libraryId) || libs[0]);
  history.replaceState(null, "", "#/catalog");
  await sync(); render(); refreshLibraryName();
  toast(libs.length === 1 ? `Signed in to ${libs[0].name}` : `Signed in to ${libs.length} libraries`);
  if (offerPasskey && passkeysSupported()) offerPasskeyCreation();
}

function endAccountSession() {
  if (session()) accountAPI("/api/account/logout", { method: "POST" }).catch(() => {});
  localStorage.removeItem(LS.session); localStorage.removeItem(LS.user);
}

// WebAuthn sends binary fields; the server speaks base64url.
const fromB64u = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(s.length / 4) * 4, "=")), (c) => c.charCodeAt(0)).buffer;
const toB64u = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

/** Sign in with Apple on the website, through Apple's own script and pop-up window. */
function loadAppleScript() {
  if (window.AppleID) return Promise.resolve();
  return new Promise((resolve, reject) => {
    const s = Object.assign(document.createElement("script"), {
      src: "https://appleid.cdn-apple.com/appleauth/static/jsapi/appleid/1/en_US/appleid.auth.js", onload: resolve,
      onerror: () => reject(new Error("Couldn't reach Apple. Check your connection and try again.")) });
    document.head.appendChild(s);
  });
}
async function appleSignIn() {
  const [start] = await Promise.all([accountAPI("/api/auth/apple/web/start", { method: "POST" }), loadAppleScript()]);
  AppleID.auth.init({ clientId: start.clientId, scope: "name email", redirectURI: start.redirectURI, nonce: start.nonce, usePopup: true });
  const r = await AppleID.auth.signIn();
  const n = r.user?.name;
  return accountAPI("/api/auth/apple/web", { method: "POST", body: {
    challengeId: start.challengeId, identityToken: r.authorization.id_token,
    name: n ? [n.firstName, n.lastName].filter(Boolean).join(" ") : "" } });
}

async function passkeySignIn() {
  const { challengeId, options } = await accountAPI("/api/passkeys/login/options", { method: "POST" });
  const cred = await navigator.credentials.get({ publicKey: {
    ...options, challenge: fromB64u(options.challenge),
    allowCredentials: (options.allowCredentials || []).map((c) => ({ ...c, id: fromB64u(c.id) })),
  } });
  const r = cred.response;
  return accountAPI("/api/passkeys/login/verify", { method: "POST", body: { challengeId, response: {
    id: cred.id, rawId: toB64u(cred.rawId), type: cred.type, clientExtensionResults: cred.getClientExtensionResults(),
    authenticatorAttachment: cred.authenticatorAttachment || undefined,
    response: { clientDataJSON: toB64u(r.clientDataJSON), authenticatorData: toB64u(r.authenticatorData), signature: toB64u(r.signature),
                userHandle: r.userHandle ? toB64u(r.userHandle) : undefined },
  } } });
}

async function createPasskey() {
  const { challengeId, options } = await accountAPI("/api/passkeys/register/options", { method: "POST" });
  const cred = await navigator.credentials.create({ publicKey: {
    ...options, challenge: fromB64u(options.challenge), user: { ...options.user, id: fromB64u(options.user.id) },
    excludeCredentials: (options.excludeCredentials || []).map((c) => ({ ...c, id: fromB64u(c.id) })),
  } });
  const r = cred.response;
  const ua = navigator.userAgent;
  const label = /iPhone|iPad/.test(ua) ? "iPhone or iPad" : /Mac/.test(ua) ? "Mac" : /Android/.test(ua) ? "Android" : /Windows/.test(ua) ? "Windows" : "Passkey";
  return accountAPI("/api/passkeys/register/verify", { method: "POST", body: { challengeId, label, response: {
    id: cred.id, rawId: toB64u(cred.rawId), type: cred.type, clientExtensionResults: cred.getClientExtensionResults(),
    authenticatorAttachment: cred.authenticatorAttachment || undefined,
    response: { clientDataJSON: toB64u(r.clientDataJSON), attestationObject: toB64u(r.attestationObject),
                transports: r.getTransports ? r.getTransports() : [] },
  } } });
}

function offerPasskeyCreation() {
  modal(`<h3>Add a passkey?</h3><p class="muted" style="margin-top:6px">A passkey lets you sign in to Shelfback on this browser, or any device that shares your passwords, with Face ID, Touch ID or your device's PIN. You won't need a code from your iPhone again.</p>
    <div class="foot"><button class="btn ghost" data-close>Not now</button><button class="btn" id="mk">Add a passkey</button></div>`, (m, close) => {
    m.querySelector("#mk").addEventListener("click", async () => {
      try { await createPasskey(); close(); toast("Passkey added"); if (route().name === "settings") render(); }
      catch (err) { if (err.name !== "NotAllowedError") toast(err.message); close(); }
    });
  });
}

/** The Account card in Settings: the account's passkeys, and signing out of every library. */
async function loadAccountCard() {
  const card = $("#account-card"); if (!card) return;
  const body = card.querySelector(".body");
  if (!session()) {
    body.innerHTML = `<p class="muted" style="font-size:14px;line-height:1.55">This browser is signed in to libraries one at a time. To sign in to your whole Shelfback account, and to use a passkey, sign in to an account on your iPhone (Settings › Account), tap Sign in a browser there, and enter the code here.</p>
      <button class="btn ghost" style="margin-top:12px" data-act="add-library">Enter an account code</button>`;
    return;
  }
  let a;
  try { a = await accountAPI("/api/account"); }
  catch (e) { body.innerHTML = `<p class="muted" style="font-size:14px">${esc(e.message)}</p>`; return; }
  if (!$("#account-card")) return;
  localStorage.setItem(LS.user, JSON.stringify(a.user));
  const day = (t) => (t ? new Date(t).toLocaleDateString() : "never");
  body.innerHTML = `<dl class="kv"><dt>NAME</dt><dd>${esc(a.user.name || "—")}</dd><dt>EMAIL</dt><dd>${esc(a.user.email || "—")}</dd>
      <dt>LIBRARIES</dt><dd>${a.libraries.map((l) => esc(l.name)).join(", ") || "None yet"}</dd></dl>
    <div class="label" style="margin:16px 0 8px">Passkeys</div>
    ${a.passkeys.length ? a.passkeys.map((p) => `<div class="librow"><span>${esc(p.label || "Passkey")} <span class="muted" style="font-size:12px">added ${day(p.createdAt)}, last used ${day(p.lastUsed)}</span></span>
      <button class="btn ghost small" data-act="remove-passkey" data-passkey="${esc(p.id)}">Remove</button></div>`).join("")
      : `<p class="muted" style="font-size:14px">No passkeys yet.</p>`}
    <div class="actions" style="margin-top:12px">${passkeysSupported() ? `<button class="btn ghost" data-act="add-passkey">Add a passkey</button>` : ""}
      <button class="btn ghost" data-act="sync-account">Add new libraries from the account</button></div>
    <button class="btn danger" style="margin-top:16px" data-act="signout-all">Sign out of the account on this browser</button>`;
}

/** Brings in libraries added to the account since this browser signed in. */
async function syncAccountLibraries() {
  const a = await accountAPI("/api/account");
  const have = new Set(accounts().map((x) => x.libraryId));
  const add = [];
  for (const l of a.libraries.filter((l) => !have.has(l.libraryId))) {
    const t = await accountAPI(`/api/account/libraries/${l.libraryId}/token`, { method: "POST", body: { kind: "web" } });
    add.push({ token: t.token, libraryId: t.libraryId, name: t.name });
  }
  saveAccounts([...accounts(), ...add]);
  toast(add.length ? `Added ${add.length} librar${add.length === 1 ? "y" : "ies"}` : "Every library on the account is already here");
  if (!state.token && add.length) { activate(add[0]); sync(); }
  render();
}

function signOutEverywhere() {
  modal(`<h3>Sign out of your account?</h3><p class="muted" style="margin-top:6px">This browser signs out of every Shelfback library. Nothing is deleted; sign in again with a passkey or a code from your iPhone.</p>
    <div class="foot"><button class="btn ghost" data-close>Cancel</button><button class="btn danger" id="go">Sign out</button></div>`, (m, close) => {
    m.querySelector("#go").addEventListener("click", () => {
      close();
      for (const a of accounts()) fetch("/api/logout", { method: "POST", headers: { Authorization: `Bearer ${a.token}` } }).catch(() => {});
      endAccountSession();
      saveAccounts([]);
      signOut(false);
    });
  });
}

/* ============================================================
   Catalog
   ============================================================ */
function viewCatalog(main) {
  const c = state.catalog;
  if (!books().length) {
    main.innerHTML = `<div class="page"><h1 class="title">Catalog</h1><div class="card"><b>No books yet.</b>
      <p class="muted" style="margin-top:6px">Scan shelves with Shelfback on your iPhone; they appear here within a few seconds of saving.</p></div></div>`;
    return;
  }
  const matched = books().filter((b) => statusOf(b) === "matched").length;
  main.innerHTML = `<div class="page">
    <h1 class="title">Catalog</h1>
    <div style="display:flex;gap:10px;align-items:center;flex-wrap:wrap">
      <form class="search" id="qform" style="flex:1;min-width:260px">${icon.search}
        <input id="q" placeholder="${c.mode === "ask" ? "Ask in your own words, e.g. books on public housing in New Haven" : "Title, author, subject, call number, address…"}" value="${esc(c.q)}" autocomplete="off"></form>
      <div class="seg"><button data-mode="keyword" class="${c.mode === "keyword" ? "on" : ""}">Keyword</button>
        <button data-mode="ask" class="${c.mode === "ask" ? "on" : ""}" ${state.health.claude ? "" : 'title="Needs a Claude API key on the server"'}>✦ Ask</button></div>
    </div>
    ${c.mode === "keyword" ? `
      <div class="stats">
        <div class="stat"><b>${books().length}</b><span class="label">books</span></div>
        <div class="stat"><b>${cases().length}</b><span class="label">bookcases</span></div>
        <div class="stat"><b>${Math.round(matched / books().length * 100)}%</b><span class="label">LC matched</span></div>
        <div class="stat"><b>${books().filter((b) => b.verified).length}</b><span class="label">confirmed</span></div>
      </div>
      <div class="row-controls">
        <div class="seg">${[["call", "Call no."], ["title", "Title"], ["author", "Author"], ["location", "Location"], ["recent", "Recent"], ["unconfirmed", "Unconfirmed"], ["offshelf", `Not on shelf (${books().filter((b) => !b.shelfUid).length})`]]
          .map(([k, l]) => `<button data-sort="${k}" class="${c.sort === k ? "on" : ""}">${l}</button>`).join("")}</div>
        <div class="spacer"></div>
        <div class="seg"><button data-layout="list" class="${c.layout === "list" ? "on" : ""}">List</button><button data-layout="spines" class="${c.layout === "spines" ? "on" : ""}">Spines</button></div>
      </div>` : ""}
    <div id="results"></div></div>`;
  renderResults();
  const q = $("#q");
  q.focus(); q.setSelectionRange(q.value.length, q.value.length);
  q.addEventListener("input", () => { c.q = q.value; c.limit = 200; if (c.mode === "keyword") renderResults(); });
  $("#qform").addEventListener("submit", (e) => {
    e.preventDefault();
    if (c.mode === "ask") return askAI();
    const r = keywordResults(); if (r.length === 1) go(`finder/${r[0].uid}`);
  });
}

function keywordResults() {
  const c = state.catalog;
  const terms = c.q.toLowerCase().split(/\s+/).filter(Boolean);
  let list = books().filter((b) => { const blob = searchBlob(b); return terms.every((t) => blob.includes(t)); });
  const order = Object.fromEntries(cases().map((c, i) => [c.uid, i]));
  const loc = (b) => { const s = shelfOf(b), bc = caseOf(s); return `${String(order[bc?.uid] ?? 999).padStart(4, "0")}-${String(s?.number ?? 0).padStart(3, "0")}-${String(b.position ?? 0).padStart(4, "0")}`; };
  const sorts = {
    call: (a, b) => cmp(callSortKey(a.lcCallNumber), callSortKey(b.lcCallNumber)),
    title: (a, b) => String(a.title).localeCompare(String(b.title)),
    author: (a, b) => String(a.authorsText).localeCompare(String(b.authorsText)),
    location: (a, b) => loc(a).localeCompare(loc(b)),
    recent: (a, b) => (b.dateAdded || 0) - (a.dateAdded || 0),
    unconfirmed: (a, b) => loc(a).localeCompare(loc(b)),
    offshelf: (a, b) => (b.offShelfSince || 0) - (a.offShelfSince || 0),
  };
  if (c.sort === "unconfirmed") list = list.filter((b) => !b.verified);
  // Books a rescan didn't find again, kept with their records until found or deleted.
  if (c.sort === "offshelf") list = list.filter((b) => !b.shelfUid);
  return list.sort(sorts[c.sort] || sorts.call);
}

function bookRow(b, reason) {
  return `<div class="brow" data-open="${b.uid}">
    ${spine(b, 20, 66)}
    <div class="meta"><div class="ti">${esc(b.title || "Unidentified spine")} ${b.verified ? '<span class="tick">✔</span>' : ""}</div>
      ${b.authorsText ? `<div class="au">${esc(b.authorsText)}</div>` : ""}
      <div class="cn">${b.lcCallNumber ? esc(b.lcCallNumber) : statusDot(b)}</div>
      ${reason ? `<div class="reason">${esc(reason)}</div>` : ""}</div>
    ${badge(address(b))}</div>`;
}

function renderResults() {
  const el = $("#results"); if (!el) return;
  const c = state.catalog;
  if (c.mode === "ask") {
    if (c.asking) { el.innerHTML = `<p class="muted" style="margin-top:30px"><span class="spinner"></span>&nbsp; Reading your catalog…</p>`; return; }
    if (c.askError) { el.innerHTML = `<p class="warn" style="margin-top:20px">${esc(c.askError)}</p>`; return; }
    if (!c.ask) {
      const ex = ["Books about public housing in American cities", "The yellow MIT Press book about Las Vegas", "Everything by Christopher Alexander", "Novels set in New York on bookcase B"];
      el.innerHTML = `<div style="margin-top:26px"><div class="display" style="font-size:24px;margin-bottom:10px">Ask in your own words</div>
        ${ex.map((x) => `<p style="margin:8px 0"><a href="#" class="signal" data-example="${esc(x)}">“${esc(x)}”</a></p>`).join("")}
        ${state.health.claude ? "" : `<p class="muted" style="margin-top:14px">AI search needs a Claude API key set on the Shelfback server.</p>`}</div>`;
      return;
    }
    el.innerHTML = `<div style="margin:22px 0 12px"><span class="signal">✦</span> <b>${esc(c.ask.interpretation)}</b>
      <div class="label" style="margin-top:6px">${c.ask.results.length} matches</div></div>
      <div class="rows">${c.ask.results.map((h) => state.records.book[h.uid] ? bookRow(state.records.book[h.uid], h.reason) : "").join("")}</div>`;
    return;
  }
  const list = keywordResults();
  if (!list.length) { el.innerHTML = `<p class="muted" style="margin-top:30px">No books match “${esc(c.q)}”. Try ✦ Ask to search by meaning.</p>`; return; }
  if (c.layout === "spines") {
    el.innerHTML = `<div class="wall">${list.slice(0, c.limit * 2).map((b) => spine(b, 30, 120 + (b.boxY1 - b.boxY0 || .7) * 50)).join("")}</div>`;
    return;
  }
  el.innerHTML = `<div class="rows">${list.slice(0, c.limit).map((b) => bookRow(b)).join("")}</div>
    ${list.length > c.limit ? `<p style="text-align:center;margin:18px"><button class="btn ghost" data-more>Show more (${list.length - c.limit})</button></p>` : ""}`;
}

async function askAI() {
  const c = state.catalog;
  if (!c.q.trim()) return;
  c.asking = true; c.askError = null; renderResults();
  try { c.ask = await api("/api/ask", { method: "POST", body: { query: c.q } }); }
  catch (e) { c.askError = e.message; c.ask = null; }
  c.asking = false; renderResults();
}

/* ============================================================
   Book record
   ============================================================ */
function viewBook(main, uid) {
  const b = state.records.book[uid];
  if (!b) { main.innerHTML = `<div class="page"><p class="muted">This book is no longer in the catalog.</p><p><a class="signal" href="#/catalog">Back to the catalog</a></p></div>`; return; }
  const titleStmt = `${esc(b.title || "[Untitled]")}${b.subtitle ? ` : ${esc(b.subtitle)}` : ""}${b.authorsText ? ` / ${esc(b.authorsText)}` : ""}.`;
  // ISBD: "Place : Publisher, Year", leaving out the punctuation of a missing element.
  let pub = [b.publicationPlace, b.publisher].filter(Boolean).join(" : ");
  if (b.year) pub += pub ? `, ${b.year}` : b.year;
  const imprint = [b.edition, pub && `${pub}.`].filter(Boolean).join(" — ");
  const subjects = subjectsOf(b);
  const p = photoOf(b);
  main.innerHTML = `<div class="page">
    <p style="margin-bottom:16px"><a class="signal" href="javascript:history.back()">‹ Back</a></p>
    <div class="detail-head">
      ${spine(b, 50, 210)}
      <div style="flex:1;min-width:0">
        <h1>${esc(b.title || "Unidentified spine")}</h1>
        ${b.titleOriginal ? `<p style="font-size:22px;margin-top:6px">${esc(b.titleOriginal)}${b.authorsOriginal ? ` <span class="muted" style="font-size:15px">${esc(b.authorsOriginal)}</span>` : ""}</p>` : ""}
        ${b.subtitle ? `<p class="muted" style="font-size:17px;margin-top:6px">${esc(b.subtitle)}</p>` : ""}
        ${b.authorsText ? `<p class="muted" style="font-size:20px;margin-top:8px">${esc(b.authorsText)}</p>` : ""}
        <div style="display:flex;gap:14px;align-items:center;margin-top:16px;flex-wrap:wrap">${badge(address(b), true)}
          ${b.verified ? `<span class="confirmed">✔ CONFIRMED</span>` : ""}</div>
        <p class="muted" style="font-size:13.5px;margin-top:8px">${esc(describe(b))}</p>
        <div class="actions" style="margin-top:18px">
          <a class="btn" href="#/finder/${b.uid}">${icon.scope} Show on shelf</a>
          ${b.shelfUid ? `<a class="btn ghost" href="#/review/${b.shelfUid}/${b.uid}">✓ Review shelf</a>` : ""}
          <button class="btn ghost" data-act="verify" data-uid="${b.uid}">${b.verified ? "Mark unconfirmed" : "✔ Confirm"}</button>
          <button class="btn ghost" data-act="edit" data-uid="${b.uid}">Edit</button>
        </div>
      </div>
    </div>
    ${mismatch(b) ? `<div class="warn" style="margin-bottom:20px"><b>This record may be for a different book</b>
      <p>${esc(mismatch(b))}, but the record is for “${esc(b.title)}”.</p>
      <div class="actions"><button class="btn" data-act="fix-one" data-uid="${b.uid}">Look up from spine</button><button class="btn ghost" data-act="identify" data-uid="${b.uid}">Identify</button>
      <button class="btn ghost" data-act="verify" data-uid="${b.uid}">The record is correct</button></div></div>` :
      !catalogedLocally(b) && !b.unpublished && (isUnidentified(b) || statusOf(b) === "notFound") ? `<div class="warn" style="margin-bottom:20px"><b>${b.title ? "No catalog record found" : "This spine wasn't identified"}</b>
      <p>Upload a photo of the cover, title page or copyright page, or type the title and author. If it was never published, catalog it from the item instead.</p>
      <div class="actions"><button class="btn" data-act="identify" data-uid="${b.uid}">Identify this book</button>
      <button class="btn ghost" data-act="unpublished" data-uid="${b.uid}">Not published — one of a kind</button></div></div>` : ""}
    <div class="grid2">
      <div class="card">
        <div style="display:flex;justify-content:space-between;margin-bottom:14px"><span class="label">Catalog record</span>${statusDot(b)}</div>
        <div class="lccard">
          <div class="lcstack">${b.lcCallNumber ? labelLines(b.lcCallNumber).map((l) => `<div>${esc(l)}</div>`).join("") : '<span class="muted">—</span>'}</div>
          <div class="entry">${b.authorHeading ? `<b>${esc(b.authorHeading)}</b><br>` : ""}${titleStmt}${imprint ? `<br>${esc(imprint)}` : ""}</div>
        </div>
        ${callNumberNote(b)}
        <dl class="kv">${[["ITEM", b.unpublished ? `${UNPUBLISHED_FORMS[unpublishedFormOf(b)].label}, not published` : ""], ["SOURCE", b.recordSource], ["OCLC", b.oclcNumber], ["ISBN", b.isbn], ["LCCN", b.lccn], ["DESCRIPTION", b.physicalDescription],
          ["NOTES", [...(b.titleDevised ? ["Title devised by cataloger."] : []), ...splitLines(b.catalogNotes)]], ["CONTENTS", b.tableOfContents],
          ["OTHER NAMES", addedEntriesOf(b).map((e) => [e.heading, e.relator].filter(Boolean).join(", "))], ["FOUND VIA", b.catalogSource]]
          .filter(([, v]) => v?.length).map(([k, v]) => `<dt>${k}</dt><dd>${Array.isArray(v) ? v.map(esc).join("<br>") : esc(v)}</dd>`).join("")}</dl>
        ${b.catalogURL ? `<p style="margin-top:10px"><a class="signal" target="_blank" rel="noopener" href="${esc(b.catalogURL)}">View source record ↗</a></p>` : ""}
        ${subjects.length ? `<div class="label" style="margin:18px 0 4px">Subjects</div>${subjects.map((s, i) => `<a class="subj" href="#/subject/${encodeURIComponent(s)}"><i>${i + 1}.</i><span>${esc(s)}</span><em class="muted">›</em></a>`).join("")}` : ""}
        ${genresOf(b).length ? `<div class="label" style="margin:16px 0 8px">Genre</div><div class="chips">${genresOf(b).map((g) => `<a class="chip" href="#/genre/${encodeURIComponent(g)}">${esc(g)}</a>`).join("")}</div>` : ""}
        ${canAcceptNoLC(b) || canMarkUnpublished(b) ? `<div class="actions" style="margin-top:18px">
          ${canAcceptNoLC(b) ? `<button class="btn ghost small" data-act="accept-nolc" data-uid="${b.uid}">Accept — no LC record exists</button>` : ""}
          ${canMarkUnpublished(b) ? `<button class="btn ghost small" data-act="unpublished" data-uid="${b.uid}">Not published — one of a kind</button>` : ""}</div>` : ""}
        <details class="marc"><summary>MARC view</summary><pre>${esc(marcText(buildRecord(b)))}</pre></details>
      </div>
      <div style="display:grid;gap:18px">
        ${p ? `<div><div class="label" style="margin-bottom:8px">As photographed</div>${cropHTML(b, 230)}</div>` : ""}
        ${b.spineText || b.graphicNotes ? `<div class="card"><div class="label" style="margin-bottom:8px">Read from the spine</div>
          ${b.spineText ? `<p style="font-style:italic">“${esc(b.spineText)}”</p>` : ""}${b.graphicNotes ? `<p class="muted" style="margin-top:6px;font-size:14px">${esc(b.graphicNotes)}</p>` : ""}
          <p class="mono muted" style="font-size:11px;margin-top:8px">Identification confidence ${Math.round((b.confidence || 0) * 100)}%</p></div>` : ""}
        ${b.notes ? `<div class="card"><div class="label" style="margin-bottom:6px">Your notes</div><p style="white-space:pre-wrap">${esc(b.notes)}</p></div>` : ""}
        <div class="actions">
          ${b.unpublished ? "" : `<button class="btn ghost" data-act="lookup" data-uid="${b.uid}" ${b.title ? "" : "disabled"}>↻ Look up again</button>
          <button class="btn ghost" data-act="research" data-uid="${b.uid}" ${b.title && state.health.claude ? "" : "disabled"}>◍ Research online</button>`}
          <button class="btn ghost" data-act="identify" data-uid="${b.uid}">Identify by cover</button>
          <button class="btn danger" data-act="delete" data-uid="${b.uid}">Delete</button>
        </div>
        <p id="lookup-msg" class="muted" style="font-size:13px"></p>
      </div>
    </div></div>`;
  hydratePhotos(main);
}

const splitLines = (s) => String(s || "").split("\n").map((x) => x.trim()).filter(Boolean);
/** "LC" or "Assigned locally" (with how it was reached) under the call number; other sources as before. */
function callNumberNote(b) {
  if (!b.lcCallNumber) return "";
  if (isLocalSeries(b.lcCallNumber)) return `<p class="cnnote">Local series</p>`;
  if (b.callNumberLocal) return `<p class="cnnote">Assigned locally${b.callNumberBasis ? ` <span class="muted">· ${esc(b.callNumberBasis)}</span>` : ""}</p>`;
  if (b.callNumberSource === "Library of Congress") return `<p class="cnnote">LC</p>`;
  return b.callNumberSource ? `<p class="cnnote" style="color:${/proposed/i.test(b.callNumberSource) ? "var(--yellow)" : "var(--muted)"}">Call number: ${esc(b.callNumberSource)}</p>` : "";
}
/** Identified, without an LC call number, and not already accepted or numbered locally. */
const canAcceptNoLC = (b) => !!b.title && statusOf(b) !== "pending" && (!b.lcCallNumber || b.callNumberSource !== "Library of Congress")
  && !b.noLCRecord && !b.callNumberLocal && !b.unpublished;
/** Nothing found for it (or LC has no record), and not already marked unpublished. */
const canMarkUnpublished = (b) => !b.unpublished && b.callNumberSource !== "Library of Congress"
  && (isUnidentified(b) || statusOf(b) === "notFound" || !!b.noLCRecord);
/** Marks a book as never published (the iPhone app's Book.markUnpublished). */
const unpublishedPatch = (b, form) => ({ unpublished: true, unpublishedFormRaw: form, noLCRecord: true,
  ...(b.recordSource ? {} : { recordSource: "From the item" }), ...(b.title ? { catalogStatusRaw: "matched" } : {}) });

/** The spine cut from its shelf photo, with neighbours dimmed. */
function cropHTML(b, height) {
  const p = photoOf(b); if (!p) return "";
  const imgH = height, imgW = imgH * (p.pixelWidth / p.pixelHeight || 1);
  const cx = ((b.boxX0 + b.boxX1) / 2) * imgW;
  const hx = b.boxX0 * imgW, hw = (b.boxX1 - b.boxX0) * imgW, hy = b.boxY0 * imgH, hh = (b.boxY1 - b.boxY0) * imgH;
  return `<div class="cropbox" data-photo-wrap style="height:${height}px" data-cx="${cx}">
    <div class="cropinner" style="position:absolute;top:0;left:calc(50% - ${cx}px);width:${imgW}px;height:${imgH}px">
      <img data-photo="${p.uid}" style="left:0;top:0;width:${imgW}px;height:${imgH}px" alt="">
      <div class="hole" style="left:${hx - 3}px;top:${hy - 3}px;width:${hw + 6}px;height:${hh + 6}px"></div></div></div>`;
}

/* ============================================================
   Subjects
   ============================================================ */
function viewSubjects(main) {
  const counts = {}, gcounts = {};
  for (const b of books()) {
    for (const s of subjectsOf(b)) counts[s] = (counts[s] || 0) + 1;
    for (const g of genresOf(b)) gcounts[g] = (gcounts[g] || 0) + 1;
  }
  const headings = Object.keys(counts).sort((a, b) => a.localeCompare(b));
  const genres = Object.keys(gcounts).sort((a, b) => a.localeCompare(b));
  main.innerHTML = `<div class="page"><h1 class="title">Subjects</h1>
    <form class="search" onsubmit="return false">${icon.search}<input id="sf" placeholder="Filter ${headings.length} subject headings"></form>
    <div id="slist" style="margin-top:16px"></div></div>`;
  const rows = (list, route, n) => `<div class="card" style="padding:6px 18px">${list.map((h) =>
    `<a class="subj" href="#/${route}/${encodeURIComponent(h)}"><span>${esc(h)}</span><em class="mono muted" style="font-size:12px">${n[h]}</em></a>`).join("")}</div>`;
  const draw = (f = "") => {
    const list = headings.filter((h) => h.toLowerCase().includes(f.toLowerCase()));
    const glist = genres.filter((h) => h.toLowerCase().includes(f.toLowerCase()));
    $("#slist").innerHTML = (list.length ? rows(list, "subject", counts)
      : `<p class="muted">${headings.length ? "No headings match." : "Subject headings appear as books are matched to Library of Congress records."}</p>`)
      + (glist.length ? `<div class="label" style="margin:24px 0 10px">Genres</div>${rows(glist, "genre", gcounts)}` : "");
  };
  draw(); $("#sf").addEventListener("input", (e) => draw(e.target.value));
}

function viewSubject(main, heading) {
  const main0 = heading.split(" -- ")[0].toLowerCase();
  const exact = books().filter((b) => subjectsOf(b).some((s) => s.toLowerCase() === heading.toLowerCase()));
  const related = books().filter((b) => !exact.includes(b) && subjectsOf(b).some((s) => s.split(" -- ")[0].toLowerCase() === main0));
  const sorted = (l) => l.sort((a, b) => cmp(callSortKey(a.lcCallNumber), callSortKey(b.lcCallNumber)));
  main.innerHTML = `<div class="page"><p style="margin-bottom:16px"><a class="signal" href="javascript:history.back()">‹ Back</a></p>
    <h1 class="title">${esc(heading)}</h1>
    <div class="label" style="margin-bottom:10px">${exact.length} book${exact.length === 1 ? "" : "s"}</div>
    <div class="rows">${sorted(exact).map((b) => bookRow(b)).join("")}</div>
    ${related.length ? `<div class="label" style="margin:24px 0 10px">Also under “${esc(heading.split(" -- ")[0])}”</div><div class="rows">${sorted(related).map((b) => bookRow(b)).join("")}</div>` : ""}</div>`;
}

function viewGenre(main, genre) {
  const list = books().filter((b) => genresOf(b).some((g) => g.toLowerCase() === genre.toLowerCase()))
    .sort((a, b) => cmp(callSortKey(a.lcCallNumber), callSortKey(b.lcCallNumber)));
  main.innerHTML = `<div class="page"><p style="margin-bottom:16px"><a class="signal" href="javascript:history.back()">‹ Back</a></p>
    <div class="label" style="margin-bottom:4px">Genre</div><h1 class="title">${esc(genre)}</h1>
    <div class="label" style="margin-bottom:10px">${list.length} book${list.length === 1 ? "" : "s"}</div>
    <div class="rows">${list.map((b) => bookRow(b)).join("")}</div></div>`;
}

/* ============================================================
   Finder: every bookcase drawn as an elevation, on a zoomable canvas
   ============================================================ */
/** The objects read on a shelf without books (set on the iPhone with "Draw objects"), placed like books. */
function shelfObjects(shelf) {
  if (!shelf.objects || !shelf.contentsNote || booksOn(shelf).length) return [];
  try {
    const o = JSON.parse(shelf.objects);
    const items = Array.isArray(o.items) ? o.items : [];
    const total = Math.max(o.units || 0, ...items.map((i) => i.x1 || 0), 0.001);
    return items.slice().sort((a, b) => a.x0 - b.x0).map((i) => {
      const x0 = Math.min(Math.max(i.x0 || 0, 0), total);
      return { label: i.label || "", x: x0 / total, w: Math.max(Math.min(i.x1 || 0, total) - x0, 0) / total,
        h: Math.min(Math.max(i.height || 0, 0.05), 1), color: /^#[0-9a-f]{6}$/i.test(i.color || "") ? i.color : "#555", round: !!i.round };
    });
  } catch { return []; }
}

function objectsHTML(shelf, innerW, shelfH) {
  const objs = shelfObjects(shelf);
  if (!objs.length) return "";
  return `<span class="objnote">${esc(shelf.contentsNote.toUpperCase())}</span>` + objs.map((o) => {
    const w = Math.max(o.w * innerW, 2), h = o.h * shelfH;
    const r = o.round ? Math.min(w, h) * 0.4 : 2;
    const label = w >= 24 && h >= 24 ? `<span>${esc(o.label)}</span>` : "";
    return `<div class="obj" title="${esc(o.label)}" style="left:${(o.x * innerW).toFixed(2)}px;width:${w.toFixed(2)}px;height:${h.toFixed(2)}px;background:${o.color};border-radius:${r.toFixed(1)}px;color:${readableOn(o.color)}">${label}</div>`;
  }).join("");
}

function readableOn(hex) {
  const n = parseInt(hex.slice(1), 16), r = (n >> 16) & 255, g = (n >> 8) & 255, b = n & 255;
  return (0.299 * r + 0.587 * g + 0.114 * b) / 255 > 0.6 ? "#000" : "#fff";
}

function shelfHTML(shelf, bc, innerW, shelfH, target) {
  const list = booksOn(shelf);
  const hot = target && target.shelfUid === shelf.uid;
  const objects = objectsHTML(shelf, innerW, shelfH);
  return `<div class="shelf ${hot ? "hot" : ""}" style="height:${shelfH}px">
    <span class="num">${shelf.number}</span>
    ${objects || (shelf.contentsNote ? `<div class="hatch"><span>${esc(shelf.contentsNote.toUpperCase())}</span></div>` : list.length ? "" : `<div class="empty">shelf ${shelf.number} · not scanned</div>`)}
    ${shelfLayout(shelf, innerW, shelfH).map(({ b, left, width: w, height: h }) => {
      const hit = target && b.uid === target.uid;
      return `<div style="position:absolute;bottom:0;left:${left.toFixed(2)}px;display:flex;align-items:flex-end;${hit ? "z-index:4" : ""}">${spine(b, w, h, { cls: hit ? "hit" : "" })}${hit ? `<div class="ring"></div><div class="flag" style="bottom:${h + 6}px"><b>${address(b)}</b><i></i><u></u></div>` : ""}</div>`;
    }).join("")}</div>`;
}

function caseHTML(bc, target, { caseW = 300, shelfH = 78 } = {}) {
  const shelves = shelvesOf(bc);
  const sh = caseShelfHeight(shelves, caseW, shelfH);
  const hot = target && caseOf(shelfOf(target))?.uid === bc.uid;
  return `<div class="case ${hot ? "hot" : ""} ${target && !hot ? "dim" : ""}" data-case="${bc.uid}">
    <h3 data-fullcase="${bc.uid}" title="Open the whole bookcase"><span class="code">${esc(bc.code)}</span><div><small>${esc(bc.name)}</small></div><span class="muted" style="font-size:13px">⤢</span></h3>
    <div class="carcass ${target ? "dimbooks" : ""}" style="width:${caseW + 16}px">${shelves.map((s) => shelfHTML(s, bc, caseW, sh, target)).join("")}</div></div>`;
}

function casesHTML(list, target, opts = {}) {
  return `<div class="cases">${list.map((bc) => caseHTML(bc, target, opts)).join("")}</div>`;
}

/** Rooms stacked down the canvas; clusters side by side within each room, set further apart than bookcases. */
function layoutHTML(target) {
  const rs = rooms();
  if (!rs.length) return casesHTML(cases(), target);
  const targetRoom = target ? roomOfCase(caseOf(shelfOf(target)))?.uid : null;
  const placed = new Set();
  const body = rs.map((r) => {
    const cl = clustersOf(r);
    return `<section class="room ${target && targetRoom !== r.uid ? "dim" : ""} ${targetRoom === r.uid ? "hot" : ""}">
      <h2 class="roomname">${esc(r.name)} <span>${cl.reduce((a, c) => a + casesIn(c).length, 0)} bookcases</span></h2>
      <div class="clusters">${cl.map((c) => {
        const list = casesIn(c); list.forEach((b) => placed.add(b.uid));
        const named = cl.length > 1 || c.name;
        return `<div class="cluster">${named ? `<div class="clustername">${esc(clusterName(c))}</div>` : ""}
          <div class="clustercases">${list.length ? list.map((bc) => caseHTML(bc, target)).join("") : `<div class="emptycluster">empty cluster</div>`}</div></div>`;
      }).join("")}</div></section>`;
  }).join("");
  const rest = all("bookcase").filter((b) => !placed.has(b.uid));
  return `<div class="layout">${body}${rest.length ? `<section class="room"><div class="clustercases">${rest.map((bc) => caseHTML(bc, target)).join("")}</div></section>` : ""}</div>`;
}

/** Pan and zoom with the cursor or fingers as the anchor. Content is laid out once; zoom is a GPU transform. */
function makeCanvas(canvas, stage, { min = 0.15, max = 6 } = {}) {
  const v = { s: 1, tx: 0, ty: 0 };
  const apply = (animate = false) => {
    stage.classList.toggle("animate", animate);
    stage.style.transform = `translate(${v.tx}px, ${v.ty}px) scale(${v.s})`;
    const lbl = canvas.querySelector("[data-zoomlabel]"); if (lbl) lbl.textContent = `${Math.round(v.s * 100)}%`;
  };
  const zoomAt = (x, y, factor, animate = false) => {
    const ns = Math.min(max, Math.max(min, v.s * factor));
    v.tx = x - (x - v.tx) * (ns / v.s); v.ty = y - (y - v.ty) * (ns / v.s); v.s = ns; apply(animate);
  };
  const fit = (animate = true) => {
    const w = stage.offsetWidth, h = stage.offsetHeight, cw = canvas.clientWidth, ch = canvas.clientHeight;
    v.s = Math.min(max, Math.max(min, Math.min(cw / w, ch / h) * 0.96));
    v.tx = (cw - w * v.s) / 2; v.ty = (ch - h * v.s) / 2; apply(animate);
  };
  /** Centers an element (inside the stage) at a comfortable zoom. */
  const focus = (el, zoom = null, animate = true) => {
    if (!el) return fit(animate);
    let x = 0, y = 0, n = el;
    while (n && n !== stage) { x += n.offsetLeft; y += n.offsetTop; n = n.offsetParent; }
    const ns = zoom ?? Math.max(v.s, Math.min(1.2, canvas.clientHeight / (el.offsetHeight * 1.15)));
    v.s = Math.min(max, Math.max(min, ns));
    v.tx = canvas.clientWidth / 2 - (x + el.offsetWidth / 2) * v.s;
    v.ty = canvas.clientHeight / 2 - (y + el.offsetHeight / 2) * v.s;
    apply(animate);
  };

  canvas.addEventListener("wheel", (e) => {
    e.preventDefault();
    const r = canvas.getBoundingClientRect();
    if (e.ctrlKey || e.metaKey) zoomAt(e.clientX - r.left, e.clientY - r.top, Math.exp(-e.deltaY * 0.012));   // trackpad pinch / ctrl+wheel
    else if (e.deltaMode === 1 || Math.abs(e.deltaY) >= 50 && e.deltaX === 0) zoomAt(e.clientX - r.left, e.clientY - r.top, Math.exp(-e.deltaY * 0.0025)); // mouse wheel
    else { v.tx -= e.deltaX; v.ty -= e.deltaY; apply(); }                                                         // trackpad scroll pans
  }, { passive: false });

  const pts = new Map(); let last = null, moved = 0;
  canvas.addEventListener("pointerdown", (e) => {
    if (e.target.closest(".zoomctl")) return;
    // Capture the pointer only once a drag starts, so plain clicks still reach spines and bookcase names.
    pts.set(e.pointerId, { x: e.clientX, y: e.clientY, captured: false }); moved = 0; last = null;
  });
  canvas.addEventListener("pointermove", (e) => {
    if (!pts.has(e.pointerId)) return;
    const prev = pts.get(e.pointerId);
    const cur = { x: e.clientX, y: e.clientY, captured: prev.captured };
    pts.set(e.pointerId, cur);
    const r = canvas.getBoundingClientRect();
    if (pts.size === 1) {
      moved += Math.abs(e.clientX - prev.x) + Math.abs(e.clientY - prev.y);
      if (moved > 4 && !cur.captured) { canvas.setPointerCapture(e.pointerId); cur.captured = true; canvas.classList.add("dragging"); }
      if (cur.captured) { v.tx += e.clientX - prev.x; v.ty += e.clientY - prev.y; apply(); }
    }
    else if (pts.size === 2) {
      const [a, b] = [...pts.values()];
      const d = Math.hypot(a.x - b.x, a.y - b.y), mx = (a.x + b.x) / 2 - r.left, my = (a.y + b.y) / 2 - r.top;
      if (last) { v.tx += mx - last.mx; v.ty += my - last.my; zoomAt(mx, my, d / last.d); }
      last = { d, mx, my }; moved = 99;
    }
  });
  const end = (e) => { pts.delete(e.pointerId); last = null; if (!pts.size) canvas.classList.remove("dragging"); };
  canvas.addEventListener("pointerup", end); canvas.addEventListener("pointercancel", end);
  // A drag shouldn't count as a click on a spine.
  canvas.addEventListener("click", (e) => { if (moved > 6) { e.stopPropagation(); e.preventDefault(); } }, true);
  canvas.addEventListener("dblclick", (e) => {
    if (e.target.closest(".zoomctl")) return;
    const r = canvas.getBoundingClientRect(); zoomAt(e.clientX - r.left, e.clientY - r.top, v.s < 1.6 ? 2.2 : 0.5, true);
  });
  canvas.querySelector("[data-zin]")?.addEventListener("click", () => zoomAt(canvas.clientWidth / 2, canvas.clientHeight / 2, 1.4, true));
  canvas.querySelector("[data-zout]")?.addEventListener("click", () => zoomAt(canvas.clientWidth / 2, canvas.clientHeight / 2, 1 / 1.4, true));
  canvas.querySelector("[data-zfit]")?.addEventListener("click", () => fit(true));
  return { v, apply, fit, focus, zoomAt };
}
const zoomCtl = `<div class="zoomctl"><button data-zin title="Zoom in">+</button><button data-zout title="Zoom out">−</button><button data-zfit title="Fit">⤢</button><span data-zoomlabel>100%</span></div>
  <div class="hint">Drag to move · pinch or ⌘-scroll to zoom · double-click to zoom in</div>`;

let finderCanvas = null, finderKey = "";
function viewFinder(main, arg) {
  const [targetUid, sub] = arg.split("/");
  const target = targetUid ? state.records.book[targetUid] : null;
  const mode = sub === "photo" ? "photo" : "plan";
  const key = `${targetUid}|${mode}`;
  const keepView = finderKey === key && finderCanvas && $(".canvas");
  const saved = keepView ? { ...finderCanvas.v } : null;
  finderKey = key;

  main.innerHTML = `<div class="page wide">
    <div class="finderbar">
      <div style="position:relative;flex:1;min-width:240px;max-width:520px"><form class="search" id="fform">${icon.search}<input id="fq" placeholder="Find a book…" autocomplete="off"></form><div id="fres"></div></div>
      ${target ? `<div class="target">${spine(target, 12, 46)}<div><div class="t">${esc(target.title || "Unidentified spine")}</div><div class="d">${esc(describe(target))}</div></div>${badge(address(target))}
        <a class="btn small ghost" href="#/book/${target.uid}">Record</a><a class="btn small ghost" href="#/review/${target.shelfUid}/${target.uid}">Review shelf</a><a class="muted" href="#/finder" title="Clear">✕</a></div>` : ""}
      <div class="spacer"></div>
      <div class="seg"><button data-fmode="plan" class="${mode === "plan" ? "on" : ""}">Elevation</button><button data-fmode="photo" class="${mode === "photo" ? "on" : ""}" ${target ? "" : "disabled"}>Photo</button></div>
    </div>
    ${mode === "plan" ? `<div class="canvas" id="canvas"><div class="stage" id="stage">${cases().length ? layoutHTML(target) : `<p class="muted" style="padding:60px">No bookcases yet.</p>`}</div>${zoomCtl}</div>`
      : `<div class="photoview">${photoFinderHTML(target)}</div>`}
  </div>`;

  wireFinderSearch((b) => go(`finder/${b.uid}${mode === "photo" ? "/photo" : ""}`));
  if (mode === "plan") {
    finderCanvas = makeCanvas($("#canvas"), $("#stage"));
    if (saved) { Object.assign(finderCanvas.v, saved); finderCanvas.apply(); }
    else requestAnimationFrame(() => {
      finderCanvas.fit(false);
      if (target) setTimeout(() => finderCanvas.focus($(`[data-case="${caseOf(shelfOf(target))?.uid}"]`)), 120);
    });
  } else hydratePhotos(main);
}

function photoFinderHTML(b) {
  if (!b) return `<p class="muted">Find a book to see it in its shelf photograph.</p>`;
  const p = photoOf(b);
  if (!p) return `<p class="muted">This book was added without a shelf photograph.</p>`;
  const H = Math.min(window.innerHeight * 0.62, 560), W = H * (p.pixelWidth / p.pixelHeight || 1);
  return `<div class="photowrap" data-photo-wrap><img data-photo="${p.uid}" style="height:${H}px;width:${W}px" alt="Shelf photograph">
    <div class="hole" style="left:${b.boxX0 * W - 4}px;top:${b.boxY0 * H - 4}px;width:${(b.boxX1 - b.boxX0) * W + 8}px;height:${(b.boxY1 - b.boxY0) * H + 8}px;box-shadow:0 0 0 3000px rgba(0,0,0,.7)"></div></div>
    <div style="margin-top:18px">${badge(address(b), true)}<p class="muted" style="margin-top:8px">${esc(describe(b))}</p></div>`;
}

function wireFinderSearch(onPick) {
  const input = $("#fq"), res = $("#fres");
  let hits = [], sel = 0;
  const draw = () => {
    res.innerHTML = hits.length ? `<div class="results">${hits.map((b, i) => `<div data-pick="${b.uid}" class="${i === sel ? "sel" : ""}">${spine(b, 8, 32)}<b>${esc(b.title || "Unidentified")}</b><span class="mono signal" style="font-size:11px">${address(b)}</span></div>`).join("")}</div>` : "";
  };
  input.addEventListener("input", () => {
    const terms = input.value.toLowerCase().split(/\s+/).filter(Boolean);
    hits = terms.length ? books().filter((b) => { const s = searchBlob(b); return terms.every((t) => s.includes(t)); }).slice(0, 12) : [];
    sel = 0; draw();
  });
  input.addEventListener("keydown", (e) => {
    if (e.key === "ArrowDown") { sel = Math.min(sel + 1, hits.length - 1); draw(); e.preventDefault(); }
    if (e.key === "ArrowUp") { sel = Math.max(sel - 1, 0); draw(); e.preventDefault(); }
    if (e.key === "Escape") { hits = []; draw(); }
  });
  $("#fform").addEventListener("submit", (e) => { e.preventDefault(); if (hits[sel]) onPick(hits[sel]); });
  res.addEventListener("click", (e) => { const p = e.target.closest("[data-pick]"); if (p) onPick(state.records.book[p.dataset.pick]); });
}

/* Full bookcase: one case large enough to read every title */
function viewBookcase(main, uid) {
  const bc = state.records.bookcase[uid];
  if (!bc) return go("finder");
  const n = shelvesOf(bc).reduce((a, s) => a + booksOn(s).length, 0);
  main.innerHTML = `<div class="page wide">
    <div class="topbar"><a class="signal" href="#/finder">‹ Finder</a><h2>${esc(bc.code)} · ${esc(bc.name)}</h2><span class="muted">${n} books${bc.room ? ` · ${esc(bc.room)}` : ""}</span><div class="spacer"></div></div>
    <div class="canvas" id="canvas"><div class="stage" id="stage">${casesHTML([bc], null, { caseW: 1100, shelfH: 190 })}</div>${zoomCtl}</div>
    <div class="card" style="margin-top:18px"><div class="label" style="margin-bottom:6px">Shelves</div>
      ${shelvesOf(bc).map((sh) => {
        const k = booksOn(sh).length;
        const photos = all("photo").filter((p) => p.shelfUid === sh.uid).length;
        const summary = sh.contentsNote ? esc(sh.contentsNote) : k ? `${k} book${k === 1 ? "" : "s"}` : "Empty";
        return `<div class="librow"><span>Shelf ${sh.number} <span class="muted">· ${summary}</span></span><span class="actions">
          ${k || photos || sh.contentsNote ? `<button class="btn ghost small" data-act="clear-shelf" data-shelf="${esc(sh.uid)}">Clear</button>` : ""}
          <button class="btn ghost small" style="color:var(--red)" data-act="delete-shelf" data-shelf="${esc(sh.uid)}">Delete</button></span></div>`;
      }).join("")}
      <p class="muted" style="font-size:13px;margin-top:10px">Clear moves a shelf's books to Not on shelf, removes its photos and keeps the shelf. Delete removes the shelf; the shelves below move up one number.</p></div></div>`;
  const cv = makeCanvas($("#canvas"), $("#stage"), { min: 0.1, max: 4 });
  requestAnimationFrame(() => cv.fit(false));
}

/** Moves a book to "Not on shelf": kept with its record, remembering where it was. */
function takeOffShelf(b) {
  update("book", b.uid, { lastAddress: address(b), shelfUid: "", photoUid: "", offShelfSince: Date.now() });
}

/** Empties a shelf, keeping the shelf: its books go to Not on shelf; photos and contents note are removed. */
function clearShelfRecords(shelf) {
  booksOn(shelf).forEach(takeOffShelf);
  all("photo").filter((p) => p.shelfUid === shelf.uid).forEach((p) => removeRecord("photo", p.uid));
  update("shelf", shelf.uid, { contentsNote: "", lastScanned: null });
}

function confirmClearShelf(uid) {
  const sh = state.records.shelf[uid]; if (!sh) return;
  const bc = caseOf(sh), k = booksOn(sh).length;
  modal(`<h3>Clear shelf ${esc(bc?.code)}-${sh.number}?</h3><p class="muted" style="margin-top:6px">Its ${k} book${k === 1 ? "" : "s"} move${k === 1 ? "s" : ""} to Not on shelf with their records, and its photos are removed. The empty shelf stays, ready to scan again.</p>
    <div class="foot"><button class="btn ghost" data-close>Cancel</button><button class="btn danger" id="go">Clear shelf</button></div>`, (m, close) => {
    m.querySelector("#go").addEventListener("click", () => { clearShelfRecords(sh); close(); toast(`Shelf ${bc?.code}-${sh.number} cleared`); });
  });
}

function confirmDeleteShelf(uid) {
  const sh = state.records.shelf[uid]; if (!sh) return;
  const bc = caseOf(sh); if (!bc) return;
  const shelves = shelvesOf(bc);
  if (shelves.length <= 1) {
    return modal(`<h3>Can't delete the only shelf</h3><p class="muted" style="margin-top:6px">A bookcase needs at least one shelf. To remove the bookcase, delete it on your iPhone under Settings › Library layout.</p>
      <div class="foot"><button class="btn" data-close>OK</button></div>`);
  }
  const k = booksOn(sh).length, below = shelves.filter((x) => x.number > sh.number).length;
  const msg = (k ? `Its ${k} book${k === 1 ? "" : "s"} move${k === 1 ? "s" : ""} to Not on shelf with their records, and its photos are removed.` : "The shelf is empty.")
    + (below ? ` The ${below} shelf${below === 1 ? "" : "s"} below move up one number, so their books' addresses change (${bc.code}-${sh.number + 1}-01 becomes ${bc.code}-${sh.number}-01).` : "");
  modal(`<h3>Delete shelf ${esc(bc.code)}-${sh.number}?</h3><p class="muted" style="margin-top:6px">${esc(msg)}</p>
    <div class="foot"><button class="btn ghost" data-close>Cancel</button><button class="btn danger" id="go">Delete shelf</button></div>`, (m, close) => {
    m.querySelector("#go").addEventListener("click", () => {
      const n = sh.number;
      booksOn(sh).forEach(takeOffShelf);
      all("photo").filter((p) => p.shelfUid === sh.uid).forEach((p) => removeRecord("photo", p.uid));
      removeRecord("shelf", sh.uid);
      shelves.filter((x) => x.number > n).forEach((x) => update("shelf", x.uid, { number: x.number - 1 }));
      update("bookcase", bc.uid, { shelfCount: shelves.length - 1 });
      close(); toast(`Shelf ${bc.code}-${n} deleted`);
    });
  });
}

/* ============================================================
   Review mode: one book at a time across a shelf
   ============================================================ */
function viewReview(main, arg) {
  const [shelfUid, startUid] = arg.split("/");
  const shelf = state.records.shelf[shelfUid];
  if (!shelf) return viewReviewPicker(main);
  const list = booksOn(shelf);
  const bc = caseOf(shelf);
  if (state.review.shelf !== shelfUid) {
    state.review.shelf = shelfUid;
    const startAt = list.findIndex((b) => b.uid === startUid);
    state.review.index = startAt >= 0 ? startAt : Math.max(list.findIndex((b) => !b.verified), 0);
  }
  if (!list.length) { main.innerHTML = `<div class="page"><h1 class="title">Shelf ${esc(bc?.code)}-${shelf.number}</h1><p class="muted">No books on this shelf.</p></div>`; return; }
  const verified = list.filter((b) => b.verified).length;
  const done = verified === list.length && state.review.index >= list.length;
  if (done) {
    main.innerHTML = `<div class="page" style="text-align:center;padding-top:80px"><div style="font-size:56px;color:var(--signal)">✔</div>
      <h1 class="title">Shelf ${esc(bc?.code)}-${shelf.number} confirmed</h1><p class="muted">All ${list.length} books have been checked.</p>
      <p style="margin-top:20px" class="actions" ><button class="btn ghost" data-act="review-restart" style="margin:auto">Review again</button><a class="btn" href="#/review" style="margin:auto">Another shelf</a></p></div>`;
    return;
  }
  const i = Math.min(state.review.index, list.length - 1);
  const b = list[i];
  const tot = list.reduce((a, x) => a + drawingWidth(x), 0) || 1;
  const imprint = [b.edition, b.publisher, b.year].filter(Boolean).join(" · ");
  main.innerHTML = `<div class="page">
    <div style="display:flex;align-items:baseline;gap:14px;flex-wrap:wrap"><h1 class="title" style="margin:0">Review ${esc(bc?.code)}-${shelf.number}</h1>
      <span class="display" style="font-size:22px">Book ${i + 1} of ${list.length}</span><div class="spacer"></div>
      <span class="mono signal" style="font-weight:700">${verified} confirmed</span></div>
    <div class="pb" style="margin:12px 0 4px"><i style="width:${verified / list.length * 100}%"></i></div>
    <div class="strip" id="strip">${list.map((x, j) => `<div data-jump="${j}" class="${j === i ? "cur" : ""}" style="opacity:${j === i ? 1 : .6}">${spine(x, Math.max(drawingWidth(x) / tot * Math.min(1000, window.innerWidth - 300), 3), j === i ? 56 : 42)}${x.verified ? '<i style="position:absolute;top:3px;left:50%;width:5px;height:5px;margin-left:-2.5px;border-radius:50%;background:var(--green)"></i>' : ""}</div>`).join("")}</div>
    <div class="review">
      <div>${photoOf(b) ? cropHTML(b, 300) : `<div class="card" style="display:grid;place-items:center;height:300px">${spine(b, 56, 260)}</div>`}</div>
      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:center">${badge(address(b))}${b.verified ? '<span class="confirmed">✔ CONFIRMED</span>' : statusDot(b)}</div>
        <div class="display" style="font-size:28px;line-height:1.08;margin-top:12px;${b.title ? "" : "color:var(--muted)"}">${esc(b.title || "Unidentified spine")}</div>
        ${b.subtitle ? `<p style="margin-top:4px">${esc(b.subtitle)}</p>` : ""}
        ${b.authorsText ? `<p class="muted" style="font-size:18px;margin-top:6px">${esc(b.authorsText)}</p>` : ""}
        ${imprint ? `<p style="margin-top:6px;font-size:14px">${esc(imprint)}</p>` : ""}
        ${b.lcCallNumber ? `<p style="margin-top:10px"><span class="mono signal" style="font-weight:700;font-size:18px">${esc(b.lcCallNumber)}</span> <span class="muted" style="font-size:12px">${esc(b.callNumberSource || "")}</span></p>` : ""}
        ${b.spineText ? `<p class="muted" style="font-style:italic;font-size:13px;margin-top:10px">Spine: “${esc(b.spineText)}”</p>` : ""}
        ${isUnidentified(b) ? `<p style="color:var(--yellow);font-size:13px;margin-top:10px">Not identified. Use Identify to upload the cover or type the title.</p>` : ""}
        ${b.unpublished ? `<p class="muted" style="font-size:13px;margin-top:10px">${esc(UNPUBLISHED_FORMS[unpublishedFormOf(b)].label)}, not published</p>`
          : canMarkUnpublished(b) ? `<p style="margin-top:10px"><a class="signal" href="javascript:void 0" data-act="unpublished" data-uid="${b.uid}" style="font-size:13px;font-weight:600">Never published? Catalog it from the item</a></p>` : ""}
        <button class="btn" style="width:100%;margin-top:16px" data-act="review-confirm" data-uid="${b.uid}">✓ ${isUnidentified(b) ? "Confirm as is" : "Correct"}</button>
        <div class="actions" style="margin-top:10px">
          <button class="btn ghost" data-act="review-prev">‹</button>
          <button class="btn ghost" data-act="identify" data-uid="${b.uid}" style="flex:1">Identify</button>
          <button class="btn ghost" data-act="edit" data-uid="${b.uid}" style="flex:1">Edit</button>
          <button class="btn danger" data-act="delete" data-uid="${b.uid}">🗑</button>
          <button class="btn ghost" data-act="review-next">›</button>
        </div>
        <p class="keys"><kbd>Enter</kbd> correct · <kbd>←</kbd><kbd>→</kbd> move · <kbd>E</kbd> edit · <kbd>I</kbd> identify · <kbd>Del</kbd> delete</p>
      </div>
    </div></div>`;
  hydratePhotos(main);
}

function viewReviewPicker(main) {
  const caseCard = (bc) => `<div class="card" style="margin-bottom:14px"><div style="display:flex;align-items:baseline;gap:10px;margin-bottom:10px"><span class="display signal" style="font-size:28px">${esc(bc.code)}</span><b>${esc(bc.name)}</b></div>
    ${shelvesOf(bc).filter((s) => booksOn(s).length).map((s) => {
      const l = booksOn(s), v = l.filter((b) => b.verified).length;
      return `<a class="brow" href="#/review/${s.uid}" style="margin-bottom:8px"><span class="mono" style="width:40px">${esc(bc.code)}-${s.number}</span>
        <div class="meta"><div class="pb"><i style="width:${v / l.length * 100}%"></i></div></div><span class="mono muted" style="font-size:12px">${v}/${l.length} confirmed</span></a>`;
    }).join("") || '<p class="muted">No scanned shelves.</p>'}</div>`;
  const rs = rooms();
  const grouped = rs.length > 1
    ? rs.map((r) => { const list = clustersOf(r).flatMap(casesIn); return list.length ? `<h2 class="display" style="font-size:26px;margin:22px 0 12px">${esc(r.name)}</h2>${list.map(caseCard).join("")}` : ""; }).join("")
    : cases().map(caseCard).join("");
  main.innerHTML = `<div class="page"><h1 class="title">Review</h1><p class="muted" style="margin-bottom:18px">Step across a shelf one book at a time and confirm each identification.</p>${grouped || '<p class="muted">No bookcases yet.</p>'}</div>`;
  state.review.shelf = null;
}

function reviewStep(delta) {
  const shelf = state.records.shelf[state.review.shelf]; if (!shelf) return;
  const n = booksOn(shelf).length;
  state.review.index = Math.min(Math.max((state.review.index ?? 0) + delta, 0), n - 1);
  render();
}
function reviewConfirm(uid) {
  update("book", uid, { verified: true });
  const list = booksOn(state.records.shelf[state.review.shelf]);
  const i = state.review.index;
  const next = list.findIndex((b, j) => j > i && !b.verified);
  const earlier = list.findIndex((b) => !b.verified);
  state.review.index = next >= 0 ? next : earlier >= 0 ? earlier : list.length;
  render();
}
document.addEventListener("keydown", (e) => {
  if (route().name !== "review" || $(".backdrop") || /input|textarea|select/i.test(document.activeElement?.tagName)) return;
  const list = state.review.shelf ? booksOn(state.records.shelf[state.review.shelf] || {}) : [];
  const b = list[Math.min(state.review.index ?? 0, list.length - 1)];
  if (!b) return;
  if (e.key === "ArrowRight") reviewStep(1);
  else if (e.key === "ArrowLeft") reviewStep(-1);
  else if (e.key === "Enter") reviewConfirm(b.uid);
  else if (e.key.toLowerCase() === "e") openEditor(b.uid);
  else if (e.key.toLowerCase() === "i") openIdentify(b.uid);
  else if (e.key === "Delete" || e.key === "Backspace") confirmDelete(b.uid);
  else return;
  e.preventDefault();
});

/* ============================================================
   Catalog check: records that don't match their spine
   ============================================================ */
const check = { running: false, done: 0, total: 0, results: [] };
function viewCheck(main) {
  const suspects = books().filter((b) => mismatch(b));
  main.innerHTML = `<div class="page"><p style="margin-bottom:16px"><a class="signal" href="#/settings">‹ Settings</a></p>
    <h1 class="title">Check catalog matches</h1>
    <p class="muted" style="max-width:720px;line-height:1.5">A book is listed when its catalog record names a different title or author from the one read on its spine. Fixing looks each one up again from the spine, matching title and author first and taking the Library of Congress number last. If no matching record is found, the wrong one is removed and the book keeps its spine title for you to identify. Books you've confirmed are never changed.</p>
    <div style="margin:20px 0">${check.running ? `<p><span class="spinner"></span>&nbsp; Checking ${check.done} of ${check.total}…</p>`
      : suspects.length ? `<button class="btn" data-act="fix-all">Fix ${suspects.length} book${suspects.length === 1 ? "" : "s"}</button>`
      : `<p class="confirmed" style="font-size:14px">✔ Every record matches its spine.</p>`}</div>
    ${check.results.length ? `<div class="label" style="margin:10px 0">Results</div><div class="rows" style="margin-bottom:24px">${check.results.map((r) => {
      const b = state.records.book[r.uid]; if (!b) return "";
      return `<div class="brow" data-open="${b.uid}">${spine(b, 20, 66)}<div class="meta"><div class="ti">${esc(b.title || "Unidentified spine")}</div>
        <div class="au">was “${esc(r.was)}”</div><div class="cn" style="color:${r.fixed ? "var(--signal)" : "var(--yellow)"}">${r.fixed ? esc(b.lcCallNumber || "No call number yet") : "No matching record found; identify it by cover"}</div></div>${badge(address(b))}</div>`;
    }).join("")}</div>` : ""}
    ${suspects.length && !check.running ? `<div class="label" style="margin:10px 0">Records that don't match the spine</div><div class="rows">${suspects.map((b) =>
      `<div class="brow" data-open="${b.uid}">${spine(b, 20, 66)}<div class="meta"><div class="ti">${esc(b.title)}</div><div class="au" style="color:var(--yellow)">${esc(mismatch(b))}</div></div>${badge(address(b))}</div>`).join("")}</div>` : ""}
  </div>`;
}
async function fixAll() {
  const list = books().filter((b) => mismatch(b));
  Object.assign(check, { running: true, done: 0, total: list.length, results: [] }); render();
  for (const b of list) {
    try { const r = await repairFromSpine(b.uid); if (r) check.results.push(r); } catch (e) { toast(e.message); }
    check.done++; if (route().name === "check") render();
  }
  check.running = false; render(); toast("Catalog check finished");
}

/* ============================================================
   Settings
   ============================================================ */
function viewSettings(main) {
  main.innerHTML = `<div class="page"><h1 class="title">Settings</h1>
    <div class="grid2">
      <div class="card"><div class="label" style="margin-bottom:10px">Library</div>
        <dl class="kv"><dt>NAME</dt><dd>${esc(state.library?.name || "")}</dd><dt>BOOKS</dt><dd>${books().length}</dd>
          <dt>ROOMS</dt><dd>${rooms().length || 1}</dd><dt>BOOKCASES</dt><dd>${cases().length}</dd><dt>SERVER</dt><dd>${esc(location.host)}</dd>
          <dt>SYNC</dt><dd>${state.syncError ? `Offline (${esc(state.syncError)})` : state.lastSync ? `Last synced ${state.lastSync.toLocaleTimeString()}` : "—"}</dd>
          <dt>AI FEATURES</dt><dd>${state.health.claude ? "On" : "Off: the server has no Claude API key"}</dd></dl>
        ${(() => { const n = books().filter((b) => mismatch(b)).length; return `<p style="margin-top:16px;font-size:14px">${n ? `<span style="color:var(--yellow)">${n} record${n === 1 ? "" : "s"} may not match the spine.</span>` : `<span class="confirmed">✔ All records match their spines.</span>`} <a class="signal" href="#/check">Check catalog matches ›</a></p>`; })()}
        <div class="actions" style="margin-top:18px"><button class="btn ghost" data-act="sync-now">Sync now</button><button class="btn ghost" data-act="export">Export catalog (JSON)</button></div>
        <div class="label" style="margin:18px 0 8px">Library records</div>
        <div class="actions"><button class="btn ghost small" data-act="export-marc" data-format="mrc">MARC records (.mrc)</button>
          <button class="btn ghost small" data-act="export-marc" data-format="marcxml">MARCXML</button>
          <button class="btn ghost small" data-act="export-marc" data-format="mods">MODS</button></div></div>
      <div class="card"><div class="label" style="margin-bottom:10px">How sync works</div>
        <p class="muted" style="font-size:14px;line-height:1.55">This browser is connected to the library on your iPhone through your Shelfback server. Scans saved on the iPhone appear here in seconds; confirmations and corrections made here appear on the iPhone the next time it syncs (when the app opens, and every minute while it's in use). If both change the same book, the most recent edit wins.</p>
        <p class="muted" style="font-size:14px;line-height:1.55;margin-top:10px">To connect another browser, open Shelfback on the iPhone, go to Settings › Web companion, and tap Sign in a browser.</p>
        <button class="btn danger" style="margin-top:16px" data-act="signout">Sign out of ${esc(state.library?.name || "this library")} on this browser</button></div>
      <div class="card"><div class="label" style="margin-bottom:10px">Libraries on this browser</div>
        ${accounts().map((a) => `<div class="librow"><span>${esc(a.name || "Library")}</span>${a.libraryId === state.library?.libraryId
          ? `<span class="muted">Current</span>` : `<button class="btn ghost small" data-act="switch-library" data-library="${esc(a.libraryId)}">Switch</button>`}</div>`).join("")}
        <p class="muted" style="font-size:14px;line-height:1.55;margin-top:12px">Each library on your iPhone is separate. To add one here, switch to it on the iPhone, tap Sign in a browser under Settings › Web companion, and enter the code.</p>
        <button class="btn ghost" style="margin-top:12px" data-act="add-library">Add a library</button></div>
      <div class="card" id="account-card"><div class="label" style="margin-bottom:10px">Shelfback account</div><div class="body"><p class="muted" style="font-size:14px">Loading…</p></div></div>
      <div class="card" id="usage-card"><div class="label" style="margin-bottom:10px">Claude usage</div><p class="muted" style="font-size:14px">Loading…</p></div>
      <div class="card"><div class="label" style="margin-bottom:10px">About</div>
        <p style="font-size:14px;line-height:1.55"><b>Shelfback</b>, a finding aid for a home library. Designed and created by Andrei Harwell.</p>
        <p style="font-size:14px;line-height:1.55;margin-top:8px">© 2026${new Date().getFullYear() > 2026 ? `–${new Date().getFullYear()}` : ""} Andrei Harwell. All rights reserved.</p>
        <p class="muted" style="font-size:13px;line-height:1.55;margin-top:8px">Shelfback, its iPhone app, web companion and server software may not be copied, modified or distributed without permission. Your catalog, photographs and notes belong to you. Catalog records come from the Library of Congress, Open Library, Google Books, HathiTrust and other library catalogs, under their own terms. Spine reading, catalog research and Ask use Claude, by Anthropic.</p></div>
    </div></div>`;
  loadUsage();
  loadAccountCard();
}

const USAGE_FEATURES = { scan: "Spine reading", research: "Catalog research", suggest: "Identify suggestions", cover: "Cover reading",
                         search: "Ask search", classNumber: "Call number suggestions", synopsis: "Bookcase descriptions" };
const usdApprox = (n) => (n == null ? "—" : n > 0 && n < 0.01 ? "<$0.01" : `$${n.toFixed(2)}`);
const tokenCount = (n) => (n >= 1e6 ? `${(n / 1e6).toFixed(1)}M` : n >= 1e3 ? `${Math.round(n / 1e3)}k` : String(n));

/** Fills the Usage card: tokens and approximate cost of the Claude calls made through this server for this library. */
async function loadUsage(period = "thisMonth") {
  const card = $("#usage-card"); if (!card) return;
  let u;
  try { u = await api("/api/usage"); } catch (e) { card.querySelector("p").textContent = `Couldn't load usage: ${e.message}`; return; }
  if (!$("#usage-card")) return;
  const p = u.periods[period];
  const rows = Object.entries(p.features).sort((a, b) => b[1].cost - a[1].cost);
  card.innerHTML = `<div class="label" style="margin-bottom:10px">Claude usage</div>
    <div class="seg" style="margin-bottom:12px">${[["thisMonth", "This month"], ["lastMonth", "Last month"], ["allTime", "All time"]]
      .map(([k, l]) => `<button data-period="${k}" class="${k === period ? "on" : ""}">${l}</button>`).join("")}</div>
    <dl class="kv"><dt>≈ COST</dt><dd><b>${usdApprox(p.total.cost)}</b></dd><dt>CALLS</dt><dd>${p.total.calls}</dd>
      <dt>TOKENS</dt><dd>${tokenCount(p.total.input + p.total.cacheRead + p.total.cacheWrite)} in · ${tokenCount(p.total.output)} out</dd>
      <dt>WEB SEARCHES</dt><dd>${p.total.searches}</dd><dt>PER LOOKUP</dt><dd>${usdApprox(p.perLookup)}</dd></dl>
    ${rows.length ? `<table class="usage">
      <tr><th>Feature</th><th>Calls</th><th>Tokens</th><th class="num">≈ Cost</th></tr>
      ${rows.map(([f, t]) => `<tr><td>${esc(USAGE_FEATURES[f] || f)}</td><td>${t.calls}</td><td>${tokenCount(t.input + t.cacheRead + t.cacheWrite + t.output)}</td><td class="num">${usdApprox(t.cost)}</td></tr>`).join("")}</table>`
      : `<p class="muted" style="font-size:14px;margin-top:12px">No Claude calls in this period.</p>`}
    <p class="muted" style="font-size:12px;line-height:1.5;margin-top:12px">Calls made through this server, at list prices; scans and lookups made on the iPhone are counted in the app. Costs are estimates, not a bill.</p>`;
  card.querySelectorAll("[data-period]").forEach((b) => b.addEventListener("click", () => loadUsage(b.dataset.period)));
}

/* ============================================================
   Modals: edit, identify, delete
   ============================================================ */
/** Opens a modal above any already open (the Assign sheet opens over the editor); Escape closes the top one. */
function modal(html, onMount) {
  const root = $("#modal-root");
  const back = document.createElement("div");
  back.className = "backdrop";
  back.innerHTML = `<div class="modal">${html}</div>`;
  root.appendChild(back);
  const close = () => { back.remove(); document.removeEventListener("keydown", esc_); };
  const esc_ = (e) => { if (e.key === "Escape" && root.lastElementChild === back) { e.stopImmediatePropagation(); close(); } };
  document.addEventListener("keydown", esc_);
  back.addEventListener("mousedown", (e) => { if (e.target === back) close(); });
  back.querySelectorAll("[data-close]").forEach((b) => b.addEventListener("click", close));
  onMount?.(back.querySelector(".modal"), close);
  return close;
}

function openEditor(uid) {
  const b = state.records.book[uid]; if (!b) return;
  const f = (k, label, ph = "") => `<div><label class="f">${label}</label><input class="field" name="${k}" value="${esc(b[k] || "")}" placeholder="${esc(ph)}"></div>`;
  const t = (k, label, rows, value, ph = "") => `<label class="f">${label}</label><textarea class="field" name="${k}" rows="${rows}" placeholder="${esc(ph)}">${esc(value || "")}</textarea>`;
  modal(`<h3>Edit book</h3><p class="muted" style="font-size:13px">${esc(address(b))}</p>
    <form id="edit">
      ${f("title", "Title")}${f("subtitle", "Subtitle")}
      <div class="two">${f("authorsText", "Authors (display form)")}${f("authorHeading", "Main entry", "Jacobs, Jane, 1916-2006")}</div>
      <label class="check" style="margin-top:12px"><input type="checkbox" name="unpublished" ${b.unpublished ? "checked" : ""}> Not published — one of a kind</label>
      <div id="unpub" ${b.unpublished ? "" : "hidden"}><div class="two"><div><label class="f">Kind</label><select class="field" name="unpublishedFormRaw">
        ${Object.entries(UNPUBLISHED_FORMS).map(([k, v]) => `<option value="${k}" ${(unpublishedFormOf(b) || "papers") === k ? "selected" : ""}>${esc(v.label)}</option>`).join("")}</select></div>
        <div><label class="check" style="margin-top:30px"><input type="checkbox" name="titleDevised" ${b.titleDevised ? "checked" : ""}> Title devised, not on the item</label></div></div>
        <p class="muted" style="font-size:12.5px;margin-top:6px">Cataloged from the item and never looked up. The record gives where and when it was made, not a publisher.</p></div>
      <div class="two">${f("edition", "Edition", "1st ed.")}${f("publicationPlace", b.unpublished ? "Place made" : "Place of publication")}</div>
      <div class="two">${f("publisher", b.unpublished ? "Producer, if any" : "Publisher")}${f("year", b.unpublished ? "Date made" : "Year")}</div>
      ${f("physicalDescription", "Description", "e.g. 24 pages : illustrations ; 38 cm")}
      <div class="two"><div>${f("lcCallNumber", "LC call number", "HT167.J3 1961")}
        <label class="check"><input type="checkbox" name="callNumberLocal" ${b.callNumberLocal ? "checked" : ""}> Assigned locally</label></div>
        <div>${f("isbn", "ISBN")}</div></div>
      ${f("lccn", "LCCN")}
      ${t("subjects", "Subjects (one per line; subdivisions with --)", 4, subjectsOf(b).join("\n"))}
      ${f("genresText", "Genre (separate with |)", "Exhibition catalogs")}
      <p style="margin-top:12px"><button type="button" class="btn ghost small" id="assign">Assign call number</button></p>
      <details class="more"><summary>More cataloging detail</summary>
        ${t("addedEntries", "Other names and roles (one per line, “Heading — role”)", 3, b.addedEntries, "Byard, Paul Spencer — author of introduction")}
        ${t("catalogNotes", "Catalog notes (one per line)", 2, b.catalogNotes)}
        ${t("tableOfContents", "Contents", 2, b.tableOfContents, "Introduction / Paul S. Byard -- Time and place / Peter Buchanan")}
        <div class="two"><div><label class="f">Record source</label><input class="field" name="recordSource" list="record-sources" value="${esc(b.recordSource || "")}">
          <datalist id="record-sources">${["Library of Congress", "Avery Library (Columbia)", "WorldCat", "Other library", "Publisher", "From the item"].map((x) => `<option value="${x}">`).join("")}</datalist></div>
          <div>${f("oclcNumber", "OCLC number")}</div></div>
      </details>
      ${t("notes", "Your notes: condition, provenance, loans…", 2, b.notes)}
      <div class="foot"><button type="button" class="btn ghost" data-close>Cancel</button><button class="btn">Save</button></div>
    </form>`, (m, close) => {
    const form = m.querySelector("#edit");
    form.unpublished.addEventListener("change", () => { m.querySelector("#unpub").hidden = !form.unpublished.checked; });
    m.querySelector("#assign").addEventListener("click", () => {
      // The sheet works from what's in the editor now, and fills its result back in.
      const d = Object.fromEntries(new FormData(form).entries());
      const draft = { title: d.title.trim(), subtitle: d.subtitle.trim(), year: d.year.trim(), authorHeading: d.authorHeading.trim(), unpublished: !!d.unpublished,
        subjectsText: normalizeSubjects(d.subjects.split(/\n|\|/)).join(" | "), genresText: splitList(d.genresText).join(" | ") };
      openAssign(uid, { draft, onDone: (p) => {
        form.lcCallNumber.value = p.lcCallNumber; form.callNumberLocal.checked = true;
        form.subjects.value = subjectsOf(p).join("\n");
        if (p.recordSource) form.recordSource.value = p.recordSource;
      } });
    });
    form.addEventListener("submit", (e) => {
      e.preventDefault();
      const d = Object.fromEntries(new FormData(e.target).entries());
      const call = normalizeCallNumber(d.lcCallNumber);
      const local = !!d.callNumberLocal;
      const patch = { title: d.title.trim(), subtitle: d.subtitle.trim(), authorsText: d.authorsText.trim(), authorHeading: d.authorHeading.trim(),
        edition: d.edition.trim(), publicationPlace: d.publicationPlace.trim(), publisher: d.publisher.trim(), year: d.year.trim(),
        lcCallNumber: call, lcClass: classLetters(call), isbn: d.isbn.replace(/[^0-9Xx]/g, ""), lccn: d.lccn.replace(/\s/g, ""),
        subjectsText: normalizeSubjects(d.subjects.split(/\n|\|/)).join(" | "), notes: d.notes,
        physicalDescription: d.physicalDescription.trim(), genresText: splitList(d.genresText).join(" | "),
        addedEntries: normalizeAddedEntries(d.addedEntries), catalogNotes: splitLines(d.catalogNotes).join("\n"),
        tableOfContents: d.tableOfContents.trim(), recordSource: d.recordSource.trim(), oclcNumber: d.oclcNumber.replace(/\D/g, ""),
        callNumberLocal: local, unpublished: !!d.unpublished, titleDevised: !!d.titleDevised };
      if (local) patch.callNumberSource = "Assigned locally";
      else if (b.callNumberLocal) Object.assign(patch, { callNumberSource: call ? "Entered by hand" : "", callNumberBasis: "" });
      else if (call && call !== b.lcCallNumber && !b.callNumberSource) patch.callNumberSource = "Entered by hand";
      if (call) patch.catalogStatusRaw = "matched";
      if (patch.unpublished) Object.assign(patch, unpublishedPatch({ ...b, ...patch }, d.unpublishedFormRaw));
      update("book", uid, patch); close(); toast("Saved");
    });
  });
}

/**
 * Assign call number: one option per subject with the number its LC (and library) precedent suggests,
 * the shelf neighbors of the chosen number, and an editable number. `accept` records that no LC record exists.
 */
function openAssign(uid, { accept = false, draft = null, onDone = null } = {}) {
  const b0 = state.records.book[uid]; if (!b0) return;
  const book = { ...clean(b0), uid, ...(draft || {}) };
  let options = [], sel = -1, basis = "";
  modal(`<h3>Assign call number</h3><p class="muted" style="font-size:13px">${esc([book.title, book.subtitle].filter(Boolean).join(" : "))}</p>
    ${book.unpublished ? `<div class="label" style="margin-top:16px">Local series</div>
    <label class="opt" id="localopt" style="margin-top:6px"><input type="radio" name="opt"><span class="os"><i>Next in the series</i></span>
      <span class="mono signal">→ ${esc(nextLocalNumber(books().filter((x) => x.uid !== uid)))}</span><span class="muted oc">shelved after the LC classes</span></label>` : ""}
    <div class="label" style="margin-top:16px">Main subject</div>
    <div id="opts" style="margin-top:6px"><p class="muted" style="font-size:13.5px"><span class="spinner"></span>&nbsp; Searching Library of Congress records for each subject…</p></div>
    <div class="label" style="margin-top:16px">Shelf neighbors</div>
    <p id="nbrs" class="muted" style="font-size:13.5px;margin-top:6px">—</p>
    <label class="f">Call number</label><input class="field mono" id="callno" placeholder="e.g. NA1123.P47 A4 1992" autocomplete="off">
    <p id="basis" class="muted" style="font-size:12.5px;margin-top:6px;min-height:16px"></p>
    <div class="foot"><button type="button" class="btn ghost" data-close>Cancel</button><button class="btn" id="confirm" disabled>Confirm</button></div>`, (m, close) => {
    const input = m.querySelector("#callno"), confirmBtn = m.querySelector("#confirm");
    const short = (o) => o.source === "lc" ? `${o.lcCount} LC record${o.lcCount === 1 ? "" : "s"}` : o.source === "local" ? `${o.localCount} in your library`
      : o.source === "suggested" ? "suggested" : "no number found";
    const refresh = () => {
      const call = normalizeCallNumber(input.value);
      confirmBtn.disabled = !call;
      m.querySelector("#basis").textContent = call ? basis : "";
      if (!call) { m.querySelector("#nbrs").textContent = "—"; return; }
      const { before, after } = shelfNeighbors(call, uid, books());
      const name = (x) => `${shortTitle(x.title)} (${x.lcCallNumber})`;
      m.querySelector("#nbrs").innerHTML = `Between <b>${esc(before ? name(before) : "the start of your catalog")}</b> and <b>${esc(after ? name(after) : "the end of your catalog")}</b>`;
    };
    const choose = (i) => {
      sel = i; const o = options[i];
      if (o) { input.value = o.number || ""; basis = o.number ? o.basis : ""; }
      m.querySelectorAll("[data-opt]").forEach((r) => r.classList.toggle("on", Number(r.dataset.opt) === i));
      refresh();
    };
    const draw = (note = "") => {
      m.querySelector("#opts").innerHTML = (note ? `<p class="warn" style="font-size:13px;padding:10px 12px;margin-bottom:8px">${esc(note)}</p>` : "")
        + (options.length ? options.map((o, i) => `<label class="opt" data-opt="${i}"><input type="radio" name="opt" ${i === sel ? "checked" : ""}>
          <span class="os"><i>${esc(o.subject)}</i></span><span class="mono signal">${o.number ? `→ ${esc(o.number)}` : ""}</span><span class="muted oc">${esc(short(o))}</span></label>`).join("")
        : `<p class="muted" style="font-size:13.5px">This book has no subjects or main entry to base a number on. Type one below.</p>`);
      m.querySelectorAll("[data-opt]").forEach((r) => r.addEventListener("change", () => choose(Number(r.dataset.opt))));
    };
    input.addEventListener("input", () => { basis = isLocalSeries(input.value) ? LOCAL_BASIS : "Entered by hand"; refresh(); });
    m.querySelector("#localopt")?.addEventListener("change", () => {
      sel = -1; m.querySelectorAll("[data-opt]").forEach((r) => r.classList.remove("on"));
      input.value = nextLocalNumber(books().filter((x) => x.uid !== uid)); basis = LOCAL_BASIS; refresh();
    });
    confirmBtn.addEventListener("click", () => {
      const call = normalizeCallNumber(input.value); if (!call) return;
      const chosen = options[sel]?.subject;
      const subjects = subjectsOf(book);
      if (chosen && subjects.includes(chosen)) subjects.splice(subjects.indexOf(chosen), 1), subjects.unshift(chosen);
      const patch = { lcCallNumber: call, lcClass: classLetters(call), callNumberLocal: true, callNumberSource: "Assigned locally",
                      callNumberBasis: basis || "Entered by hand", subjectsText: subjects.join(" | "), verified: true };
      if (accept) Object.assign(patch, { noLCRecord: true, catalogStatusRaw: "matched" });
      if (!book.recordSource) patch.recordSource = "From the item";
      update("book", uid, patch); close(); toast("Call number assigned");
      onDone?.(patch);
    });
    api("/api/call-number-options", { method: "POST", body: { book } })
      .then((r) => { options = r.options || []; draw(); if (options.length && !isLocalSeries(input.value)) choose(r.proposed ?? 0); })
      .catch((e) => {
        const subjects = subjectsOf(book).slice(0, 5);
        options = (subjects.length ? subjects : book.authorHeading ? [book.authorHeading] : [])
          .map((s) => ({ subject: s, number: "", basis: "", source: "none" }));
        draw(`Couldn't search for precedent (${e.message}). Type a call number.`);
        if (options.length && !isLocalSeries(input.value)) choose(0);
      });
  });
}

/**
 * "Not published — one of a kind": catalogs a binder, typescript or other unpublished item from the item
 * itself, with a call number from the local series or by subject (the iPhone app's UnpublishedItemView).
 */
function openUnpublished(uid) {
  const b = state.records.book[uid]; if (!b) return;
  const current = unpublishedFormOf(b) || "papers";
  const next = nextLocalNumber(books().filter((x) => x.uid !== uid));
  const numbering = [
    ...(b.lcCallNumber ? [["keep", `Keep ${b.lcCallNumber}`, "The item keeps the call number it has."]] : []),
    ...(isLocalSeries(b.lcCallNumber) ? [] : [["local", `Local series: ${next}`, "Unpublished items in the local series shelve together, in order, after every Library of Congress class."]]),
    ["subject", "By subject, LC-style…", "Shelves it among published books on the same subject. Add a subject on the next screen, or type a number."],
  ];
  const f = (k, label, value, ph = "") => `<div><label class="f">${label}</label><input class="field" name="${k}" value="${esc(value || "")}" placeholder="${esc(ph)}"></div>`;
  modal(`<h3>Not published</h3><p class="muted" style="font-size:13px">${esc(address(b))}</p>
    <form id="unpub-form">
      <div class="label" style="margin-top:16px">What it is</div>
      ${Object.entries(UNPUBLISHED_FORMS).map(([k, v]) => `<label class="opt" style="margin-top:6px"><input type="radio" name="form" value="${k}" ${k === current ? "checked" : ""}>
        <span class="os"><b style="font-weight:600">${esc(v.label)}</b><br><span class="muted" style="font-size:12.5px">${esc(v.detail)}</span></span></label>`).join("")}
      ${f("title", "Title", b.title)}
      <label class="check"><input type="checkbox" name="titleDevised" ${b.titleDevised ? "checked" : ""}> I made up this title</label>
      <p class="muted" style="font-size:12.5px;margin-top:4px">Use the title on the spine, cover or first page if there is one. If there isn't, give it a short descriptive title and tick this; the record notes that the title was devised.</p>
      <div class="two">${f("authorsText", "Made or compiled by", b.authorsText)}${f("publicationPlace", "Place", b.publicationPlace)}</div>
      <div class="two">${f("year", "Date", b.year, "2019 or 2015-2019")}${f("physicalDescription", "Description", b.physicalDescription, "1 binder (120 leaves) ; 30 cm")}</div>
      <div class="label" style="margin-top:16px">Call number</div>
      ${numbering.map(([k, label], i) => `<label class="opt" style="margin-top:6px"><input type="radio" name="numbering" value="${k}" ${i === 0 ? "checked" : ""}><span class="os">${esc(label)}</span></label>`).join("")}
      <p id="numnote" class="muted" style="font-size:12.5px;margin-top:6px">${esc(numbering[0][2])}</p>
      <div class="foot"><button type="button" class="btn ghost" data-close>Cancel</button><button class="btn" id="save">Save</button></div>
    </form>`, (m, close) => {
    const form = m.querySelector("#unpub-form"), save = m.querySelector("#save");
    const refresh = () => {
      const n = form.numbering.value;
      m.querySelector("#numnote").textContent = numbering.find(([k]) => k === n)?.[2] || "";
      save.textContent = n === "subject" ? "Next" : "Save";
      save.disabled = !form.title.value.trim();
    };
    form.addEventListener("input", refresh); form.addEventListener("change", refresh); refresh();
    form.addEventListener("submit", (e) => {
      e.preventDefault();
      const d = Object.fromEntries(new FormData(form).entries());
      const title = d.title.trim(); if (!title) return;
      const patch = { title, titleDevised: !!d.titleDevised, authorsText: d.authorsText.trim(), publicationPlace: d.publicationPlace.trim(),
        year: d.year.trim(), physicalDescription: d.physicalDescription.trim(), verified: true };
      Object.assign(patch, unpublishedPatch({ ...b, ...patch }, d.form));
      if (d.numbering === "local") Object.assign(patch, { lcCallNumber: next, lcClass: "", callNumberLocal: true,
        callNumberSource: "Assigned locally", callNumberBasis: LOCAL_BASIS });
      update("book", uid, patch); close();
      if (d.numbering === "subject") openAssign(uid);
      else toast("Cataloged as unpublished");
    });
  });
}

function recordSummary(r) {
  return `<div class="card" style="margin-top:14px"><b>${esc([r.title, r.subtitle].filter(Boolean).join(" : "))}</b>
    ${r.authors?.length ? `<p>${esc(r.authors.join(", "))}</p>` : ""}
    <p class="muted" style="font-size:13px">${esc([r.edition, r.publisher, r.year].filter(Boolean).join(" · "))}</p>
    ${r.lcCallNumber ? `<p class="mono signal" style="font-weight:700;margin-top:6px">${esc(r.lcCallNumber)} <span class="muted" style="font-weight:400;font-size:12px">${esc(r.callNumberSource || "")}</span></p>` : ""}</div>`;
}

function openIdentify(uid) {
  const b = state.records.book[uid]; if (!b) return;
  let record = null, typed = null;
  modal(`<h3>Identify book</h3><p class="muted" style="font-size:13px">${esc(address(b))}</p>
    ${b.title ? `<p class="muted" style="font-size:13px;margin-top:6px">Currently identified as “${esc(b.title)}”${b.authorsText ? ` by ${esc(b.authorsText)}` : ""}. This isn’t used in the search; choosing a new record replaces it entirely.</p>` : ""}
    <label class="drop" id="drop" style="display:block;margin-top:16px"><input type="file" id="cover" accept="image/*" hidden>
      <b>Upload a photo of the cover</b><br><span style="font-size:13px">or the title page, or the copyright page with the ISBN (best for identifying the edition). Drag a file here or click.</span></label>
    <form id="typed" style="margin-top:6px"><div class="label" style="margin-top:16px">Or describe it</div>
      <div class="two"><div><label class="f">Title, or part of it</label><input class="field" name="title" placeholder="e.g. Renzo Piano Building Workshop"></div>
      <div><label class="f">Author, editor or institution</label><input class="field" name="authors" placeholder="e.g. Carnegie Museum of Art"></div>
      <div><label class="f">Publisher (optional)</label><input class="field" name="publisher"></div>
      <div><label class="f">ISBN (optional)</label><input class="field" name="isbn"></div></div>
      <label class="f">Other details (optional)</label><input class="field" name="keywords" placeholder="e.g. exhibition catalogue, 1990s, first edition, Italian text">
      <div class="foot" style="justify-content:flex-start"><button class="btn ghost">Find possible matches</button></div></form>
    <div id="idstatus" class="muted" style="font-size:13px;margin-top:10px"></div><div id="idlist"></div><div id="idresult"></div>
    <div class="foot"><button type="button" class="btn ghost" data-close>Cancel</button><button class="btn" id="use" disabled>Use this record</button></div>`, (m, close) => {
    const status = (t, spin) => { m.querySelector("#idstatus").innerHTML = (spin ? '<span class="spinner"></span>&nbsp; ' : "") + esc(t); };
    const useBtn = m.querySelector("#use");
    const show = (r) => {
      record = r;
      m.querySelector("#idresult").innerHTML = r ? recordSummary(r) : "";
      useBtn.disabled = !r && !typed?.title; useBtn.textContent = r ? "Use this record" : "Save what I typed";
    };
    const form = m.querySelector("#typed");
    const read = () => { const d = Object.fromEntries(new FormData(form).entries()); typed = d; return d; };

    /** Search with what the user gave and list the possible books. */
    const search = async () => {
      const d = read();
      if (!d.title && !d.authors && !d.keywords && !d.isbn) return;
      show(null); m.querySelector("#idlist").innerHTML = "";
      status(state.health.claude ? "Searching library catalogs, booksellers and the web…" : "Searching library catalogs…", true);
      try {
        const res = await api("/api/candidates", { method: "POST", body: { title: d.title, authors: d.authors.split(",").map((x) => x.trim()).filter(Boolean),
          publisher: d.publisher, isbn: d.isbn.replace(/\D/g, ""), keywords: d.keywords } });
        const list = res.candidates || [];
        status(list.length ? "Choose the book you have:" : "Nothing found. Try fewer or different words, or save what you typed.");
        m.querySelector("#idlist").innerHTML = list.length ? `<div class="rows" style="margin-top:6px">${list.map((c, i) => `
          <div class="brow" data-cand="${i}" style="padding:10px 12px"><div class="meta"><div class="ti" style="font-size:14.5px">${esc([c.title, c.subtitle].filter(Boolean).join(" : "))}</div>
          <div class="au">${esc([c.authors.join(", "), c.publisher, c.year].filter(Boolean).join(" · "))}</div>
          ${c.isbn ? `<div class="cn">ISBN ${esc(c.isbn)}</div>` : ""}</div></div>`).join("")}</div>` : "";
        m.querySelectorAll("[data-cand]").forEach((row) => row.addEventListener("click", () => choose(list[Number(row.dataset.cand)], row)));
        useBtn.disabled = !d.title; useBtn.textContent = "Save what I typed";
      } catch (e) { status(e.message); }
    };

    /** The user picked a book: fetch its Library of Congress record (verified), or use the match as found. */
    const choose = async (c, row) => {
      m.querySelectorAll("[data-cand]").forEach((r) => (r.style.outline = ""));
      row.style.outline = "2px solid var(--signal)";
      status("Getting the Library of Congress record for this book…", true);
      try {
        const res = await api("/api/lookup", { method: "POST", body: { title: c.title, authors: c.authors, publisher: c.publisher, isbn: c.isbn } });
        const r = res.record || { ...c, sources: c.sources?.length ? c.sources : ["Google Books"] };
        status(res.record?.lcCallNumber ? "Found the Library of Congress record." : "No Library of Congress record yet; you can still use this and look it up again later.");
        show(r);
      } catch (e) { status(e.message); show(c); }
    };

    const upload = async (file) => {
      if (!file) return;
      // An ISBN barcode on the back cover identifies the book without Claude (in browsers that can read barcodes).
      const isbn = await isbnFromBarcode(file);
      if (isbn) {
        form.isbn.value = isbn; form.title.value = ""; form.authors.value = ""; form.publisher.value = ""; form.keywords.value = "";
        status(`Read ISBN ${isbn} from the barcode.`);
        await search();
        if (m.querySelector("[data-cand]")) return;
      }
      status("Reading the cover… this can take up to a minute.", true);
      try {
        const res = await api("/api/identify-cover", { method: "POST", body: file, raw: true });
        const c = res.cover || {};
        form.title.value = [c.title, c.subtitle].filter(Boolean).join(": "); form.authors.value = (c.authors || []).join(", ");
        form.publisher.value = c.publisher || ""; form.isbn.value = c.isbn || ""; form.keywords.value = [c.edition, c.year].filter(Boolean).join(", ");
        await search();
      } catch (e) { status(e.message); }
    };
    m.querySelector("#cover").addEventListener("change", (e) => upload(e.target.files[0]));
    const drop = m.querySelector("#drop");
    drop.addEventListener("dragover", (e) => { e.preventDefault(); drop.classList.add("over"); });
    drop.addEventListener("dragleave", () => drop.classList.remove("over"));
    drop.addEventListener("drop", (e) => { e.preventDefault(); drop.classList.remove("over"); upload(e.dataTransfer.files[0]); });
    form.addEventListener("submit", (e) => { e.preventDefault(); search(); });
    useBtn.addEventListener("click", () => {
      // Replace the earlier identification entirely, then mark it confirmed (the owner identified it).
      if (record) {
        const r = applyRecord({ ...b, ...BLANK }, record);
        update("book", uid, { ...BLANK, ...r, verified: true });
      } else if (typed?.title) {
        update("book", uid, { ...BLANK, title: typed.title, authorsText: typed.authors || "", publisher: typed.publisher || "",
                              isbn: (typed.isbn || "").replace(/\D/g, ""), catalogStatusRaw: "notFound", verified: true });
      }
      close(); toast("Book updated");
    });
  });
}

/** The ISBN in a photo's EAN-13 barcode (978/979…), using the browser's barcode reader where there is one. */
async function isbnFromBarcode(file) {
  if (!("BarcodeDetector" in window)) return "";
  try {
    const formats = await BarcodeDetector.getSupportedFormats();
    if (!formats.includes("ean_13")) return "";
    const bitmap = await createImageBitmap(file);
    const codes = await new BarcodeDetector({ formats: ["ean_13"] }).detect(bitmap);
    return codes.map((c) => c.rawValue).find((v) => /^97[89]\d{10}$/.test(v)) || "";
  } catch { return ""; }
}

function confirmDelete(uid) {
  const b = state.records.book[uid]; if (!b) return;
  modal(`<h3>Delete this book?</h3><p class="muted" style="margin-top:6px">“${esc(b.title || "Unidentified spine")}” at ${esc(address(b))} will be removed from the catalog on every device. The rest of the shelf is renumbered so addresses stay continuous.</p>
    <div class="foot"><button class="btn ghost" data-close>Cancel</button><button class="btn danger" id="del">Delete</button></div>`, (m, close) => {
    m.querySelector("#del").addEventListener("click", () => {
      const shelfUid = b.shelfUid, pos = b.position;
      removeRecord("book", uid);
      for (const o of books().filter((x) => x.shelfUid === shelfUid && x.position > pos)) update("book", o.uid, { position: o.position - 1 });
      close(); toast("Deleted");
      if (route().name === "book") history.back();
    });
  });
}

async function relookup(uid, deep) {
  const b = state.records.book[uid]; if (!b) return;
  const msg = $("#lookup-msg");
  if (msg) msg.innerHTML = `<span class="spinner"></span>&nbsp; ${deep ? "Claude is searching library catalogs and publisher records. This can take a minute." : "Searching the Library of Congress and other catalogs…"}`;
  try {
    const res = await api("/api/lookup", { method: "POST", body: { title: b.title, authors: String(b.authorsText || "").split(",").map((s) => s.trim()).filter(Boolean),
      publisher: b.publisher, spineText: b.spineText, designNotes: b.graphicNotes, isbn: b.isbn, deep } });
    const r = res.record;
    if (r && b.callNumberLocal && isAuthoritative(r) && r.callNumberSource === "Library of Congress" && normalizeCallNumber(r.lcCallNumber) !== b.lcCallNumber) {
      // The owner decides whether LC's number replaces the one they assigned.
      modal(`<h3>Library of Congress record found</h3><p style="margin-top:8px">The Library of Congress now has a record: <b class="mono signal">${esc(normalizeCallNumber(r.lcCallNumber))}</b>. Replace your locally assigned number?</p>
        <div class="foot"><button class="btn ghost" id="keep">Keep mine</button><button class="btn" id="replace">Replace</button></div>`, (m, close) => {
        m.querySelector("#keep").addEventListener("click", () => { update("book", uid, applyRecord(b, r, { keepLocal: true })); close(); toast("Record updated; your call number kept"); });
        m.querySelector("#replace").addEventListener("click", () => { update("book", uid, applyRecord(b, r)); close(); toast("Catalog record updated"); });
      });
      if ($("#lookup-msg")) $("#lookup-msg").textContent = "";
    }
    else if (r) { update("book", uid, applyRecord(b, r)); toast("Catalog record updated"); }
    else { if (!b.lcCallNumber) update("book", uid, { catalogStatusRaw: "notFound" }); if ($("#lookup-msg")) $("#lookup-msg").textContent = "No catalog record found."; }
  } catch (e) { if ($("#lookup-msg")) $("#lookup-msg").textContent = e.message; }
}

/** Downloads the catalog as MARC (ISO 2709), MARCXML or MODS from the server. */
async function exportRecords(format, btn) {
  btn.disabled = true;
  try {
    const blob = await api(`/api/export?format=${encodeURIComponent(format)}`);
    const ext = { mrc: "mrc", marcxml: "xml", mods: "mods.xml" }[format];
    const a = Object.assign(document.createElement("a"), { href: URL.createObjectURL(blob), download: `shelfback-${new Date().toISOString().slice(0, 10)}.${ext}` });
    a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 5000);
  } catch (e) { toast(e.message); }
  btn.disabled = false;
}

/* ============================================================
   Event delegation
   ============================================================ */
document.addEventListener("click", (e) => {
  const t = e.target.closest("[data-act],[data-open],[data-mode],[data-sort],[data-layout],[data-more],[data-example],[data-fmode],[data-fullcase],[data-jump],.shelf .sw");
  if (!t) return;
  const c = state.catalog;
  if (t.dataset.open) return go(`book/${t.dataset.open}`);
  if (t.dataset.mode) { c.mode = t.dataset.mode; return render(); }
  if (t.dataset.sort) { c.sort = t.dataset.sort; return renderResults() || render(); }
  if (t.dataset.layout) { c.layout = t.dataset.layout; return render(); }
  if (t.hasAttribute("data-more")) { c.limit += 300; return renderResults(); }
  if (t.dataset.example) { e.preventDefault(); c.q = t.dataset.example; $("#q").value = c.q; return askAI(); }
  if (t.dataset.fmode) { const [uid] = route().arg.split("/"); return go(`finder/${uid || ""}${t.dataset.fmode === "photo" ? "/photo" : ""}`); }
  if (t.dataset.fullcase) return go(`bookcase/${t.dataset.fullcase}`);
  if (t.dataset.jump) { state.review.index = Number(t.dataset.jump); return render(); }
  if (t.matches(".shelf .sw")) return go(`book/${t.dataset.book}`);
  const uid = t.dataset.uid;
  switch (t.dataset.act) {
    case "edit": return openEditor(uid);
    case "identify": return openIdentify(uid);
    case "delete": return confirmDelete(uid);
    case "verify": update("book", uid, { verified: !state.records.book[uid].verified }); return toast(state.records.book[uid].verified ? "Confirmed" : "Marked unconfirmed");
    case "fix-all": return fixAll();
    case "fix-one": t.disabled = true; t.textContent = "Looking up…";
      return repairFromSpine(uid).then((r) => toast(r?.fixed ? "Record replaced" : "No matching record; identify it by cover")).catch((err) => toast(err.message));
    case "accept-nolc": return openAssign(uid, { accept: true });
    case "unpublished": return openUnpublished(uid);
    case "export-marc": return exportRecords(t.dataset.format, t);
    case "lookup": return relookup(uid, false);
    case "research": return relookup(uid, true);
    case "review-confirm": return reviewConfirm(uid);
    case "review-next": return reviewStep(1);
    case "review-prev": return reviewStep(-1);
    case "review-restart": state.review.index = 0; return render();
    case "sync-now": return sync().then(() => toast("Synced"));
    case "signout": return signOut();
    case "switch-library": return switchLibrary(t.dataset.library);
    case "clear-shelf": return confirmClearShelf(t.dataset.shelf);
    case "delete-shelf": return confirmDeleteShelf(t.dataset.shelf);
    case "add-library": return go("login");
    case "add-passkey": return createPasskey().then(() => { toast("Passkey added"); loadAccountCard(); }).catch((err) => err.name !== "NotAllowedError" && toast(err.message));
    case "remove-passkey": return accountAPI(`/api/passkeys/${t.dataset.passkey}`, { method: "DELETE" }).then(() => { toast("Passkey removed"); loadAccountCard(); }).catch((err) => toast(err.message));
    case "sync-account": return syncAccountLibraries().catch((err) => toast(err.message));
    case "signout-all": return signOutEverywhere();
    case "export": {
      const blob = new Blob([JSON.stringify({ exportedAt: new Date().toISOString(), library: state.library?.name, records: state.records }, null, 2)], { type: "application/json" });
      const a = Object.assign(document.createElement("a"), { href: URL.createObjectURL(blob), download: `Shelfback catalog ${new Date().toISOString().slice(0, 10)}.json` });
      return a.click();
    }
  }
});

/* ============================================================
   Start
   ============================================================ */
fetch("/api/health").then((r) => r.json()).then((h) => { state.health = h; if (state.token || (h.appleWeb && !$("#code")?.value)) render(); }).catch(() => {});
render();
if (state.token) { sync(); refreshLibraryName(); }
