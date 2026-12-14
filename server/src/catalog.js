// Library of Congress cataloging, ported from the iPhone app (CatalogService.swift) so that
// records found from the web companion follow exactly the same conventions.
import { XMLParser } from "fast-xml-parser";
import { researchBook } from "./claude.js";

const UA = { "User-Agent": "Shelfback/0.2 (personal library cataloging app)" };

// MARK: LC conventions

import { normalizeCallNumber } from "./marc.js";
export { normalizeCallNumber };

export function classLetters(call) {
  return (String(call || "").trim().match(/^[A-Za-z]+/) || [""])[0].toUpperCase();
}

/** Open Library's normalized LCC ("HT-0123.00000000.J3 1961") → display form. */
export function fromOpenLibraryLCC(n) {
  const m = String(n).match(/^([A-Z]+)-(\d+)(?:\.(\d+))?(.*)$/);
  if (!m) return normalizeCallNumber(n);
  const frac = (m[3] || "").replace(/0+$/, "");
  return normalizeCallNumber(`${m[1]}${parseInt(m[2], 10)}${frac ? "." + frac : ""}${m[4]}`);
}

/** Sortable key placing call numbers in shelf order. */
export function callSortKey(call) {
  const s = normalizeCallNumber(call);
  if (!s) return "~";
  const m = s.match(/^([A-Z]+)(\d+(?:\.\d+)?)?(.*)$/);
  if (!m) return s;
  return m[1].padEnd(3, " ") + (parseFloat(m[2] || "0").toFixed(4)).padStart(10, "0") + m[3].replace(/\s/g, "");
}

export function normalizeSubjects(list) {
  const seen = new Set();
  return (list || []).map((h) => String(h)
    .replace(/[—–]/g, " -- ").replace(/\s*--\s*/g, " -- ").replace(/^[\s.;,]+|[\s.;,]+$/g, ""))
    .filter((h) => h && !seen.has(h.toLowerCase()) && seen.add(h.toLowerCase()));
}

export const nameDisplay = (heading) => {
  const p = String(heading).split(",").map((x) => x.trim());
  return p.length >= 2 && p[1] && !/^\d/.test(p[1]) ? `${p[1]} ${p[0]}` : p[0] || heading;
};
export const nameHeading = (display) => {
  if (display.includes(",")) return display;
  const w = display.split(" ").filter(Boolean);
  return w.length >= 2 ? `${w.at(-1)}, ${w.slice(0, -1).join(" ")}` : display;
};
const year = (s) => (String(s || "").match(/(1[5-9]|20)\d{2}/) || [String(s || "").trim()])[0];
const trimPunct = (s, chars) => String(s || "").trim().replace(new RegExp(`^[${chars}\\s]+|[${chars}\\s]+$`, "g"), "");

export function normalizeRecord(r) {
  r.lcCallNumber = normalizeCallNumber(r.lcCallNumber);
  r.subjects = normalizeSubjects(r.subjects);
  r.title = trimPunct(r.title, "/:;,.");
  r.subtitle = trimPunct(r.subtitle, "/:;,.");
  r.authorHeading = trimPunct(r.authorHeading, ",.");
  if (!r.authors?.length && r.authorHeading) r.authors = [nameDisplay(r.authorHeading)];
  if (!r.authorHeading && r.authors?.length) r.authorHeading = nameHeading(r.authors[0]);
  r.publisher = trimPunct(r.publisher, ",:;");
  r.place = trimPunct(r.place, "\\[\\]:;,");
  r.year = year(r.year);
  r.isbn = String(r.isbn || "").replace(/-/g, "").trim();
  r.lccn = String(r.lccn || "").replace(/\s/g, "");
  r.lcClass = classLetters(r.lcCallNumber);
  r.oclcNumber = String(r.oclcNumber || "").replace(/\D/g, "");
  for (const k of TEXT_FIELDS) r[k] = String(r[k] || "").trim();
  for (const k of LIST_FIELDS) r[k] = (r[k] || []).map((x) => String(x).trim()).filter(Boolean);
  r.genres = [...new Set(r.genres.map((g) => g.replace(/\.$/, "")))];
  return r;
}

const emptyRecord = () => ({ title: "", subtitle: "", authors: [], authorHeading: "", edition: "", place: "", publisher: "",
  year: "", isbn: "", lccn: "", lcCallNumber: "", callNumberSource: "", subjects: [], sources: [], catalogURL: "",
  physicalDescription: "", genres: [], tableOfContents: "", catalogNotes: [], addedEntries: [], recordSource: "", oclcNumber: "" });

const TEXT_FIELDS = ["physicalDescription", "tableOfContents", "recordSource", "oclcNumber"];
const LIST_FIELDS = ["genres", "catalogNotes", "addedEntries"];

function fillGaps(r, o) {
  for (const k of ["title", "subtitle", "authorHeading", "edition", "place", "publisher", "year", "isbn", "lccn", "catalogURL", ...TEXT_FIELDS]) if (!r[k]) r[k] = o[k] || "";
  if (!r.authors?.length) r.authors = o.authors || [];
  if (!r.subjects?.length) r.subjects = o.subjects || [];
  for (const k of LIST_FIELDS) if (!r[k]?.length) r[k] = o[k] || [];
  if (!r.lcCallNumber && o.lcCallNumber) { r.lcCallNumber = o.lcCallNumber; r.callNumberSource = o.callNumberSource; }
  for (const s of o.sources || []) if (!r.sources.includes(s)) r.sources.push(s);
  return r;
}

export const hasAuthoritativeCall = (r) => !!r.lcCallNumber && !/proposed/i.test(r.callNumberSource || "");

// MARK: Matching

const STOP = new Set(["the", "a", "an", "of", "and", "in", "on", "to", "for"]);
const tokens = (s) => new Set(String(s || "").toLowerCase().normalize("NFD").replace(/[̀-ͯ]/g, "")
  .split(/[^a-z0-9]+/).filter((t) => t.length > 1 && !STOP.has(t)));
export function titleScore(q, c) {
  const a = tokens(q), b = tokens(c);
  if (!a.size || !b.size) return 0;
  let inter = 0; for (const t of a) if (b.has(t)) inter++;
  return 0.75 * inter / a.size + 0.25 * inter / b.size;
}

// MARK: Verifying a match: the title must match and, when both sides name authors, so must a surname.

const fold = (s) => String(s || "").toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "");
export const surnameOf = (name) => { const n = String(name || "").trim(); return n.includes(",") ? n.split(",")[0].trim() : n.split(/\s+/).at(-1) || n; };

/** true / false when both sides name authors; null when either has none to compare. */
export function authorsMatch(wanted, c) {
  const want = (wanted || []).map((a) => fold(surnameOf(a))).filter((w) => w.length > 1);
  const names = fold([...(c.authors || []), c.authorHeading || ""].join(" "));
  if (!want.length || !names.trim()) return null;
  const words = new Set(names.split(/[^a-z]+/));
  return want.some((w) => words.has(w) || names.includes(w));
}

/** Share of the title's significant words that appear in `text` (e.g. printed on the spine). */
export function coverage(title, text) {
  const t = tokens(title), x = tokens(text);
  if (!t.size) return 0;
  let n = 0; for (const w of t) if (x.has(w)) n++;
  return n / t.size;
}

export function verifies(c, clues) {
  const full = `${c.title || ""} ${c.subtitle || ""}`;
  if (clues.title) { if (titleScore(clues.title, full) < 0.5) return false; }
  else if (clues.spineText) { if (!c.title || coverage(c.title, clues.spineText) < 0.6) return false; }
  else if (clues.isbn) { if (c.isbn !== clues.isbn) return false; }
  if (clues.authors?.length) { if (authorsMatch(clues.authors, c) === false) return false; }
  else if (!clues.title && clues.spineText && c.authors?.length) {
    // Repairing from a spine: if the spine shows an author, it has to be this one.
    const spine = tokens(clues.spineText);
    const theirs = c.authors.some((a) => spine.has(fold(surnameOf(a))));
    if (!theirs && coverage(c.title, clues.spineText) < 0.9) return false;
  }
  return true;
}

const searchTextFromSpine = (spine) => String(spine).replace(/[^\p{L}\p{N}\s]/gu, " ").split(/\s+/).filter((w) => w.length > 1).slice(0, 14).join(" ");

function score(c, clues) {
  let s = clues.title ? titleScore(clues.title, `${c.title} ${c.subtitle}`) : coverage(c.title, clues.spineText);
  if (authorsMatch(clues.authors, c) === true) s += 0.3;
  if (clues.publisher && titleScore(clues.publisher, c.publisher) > 0.5) s += 0.2;
  if (clues.isbn && c.isbn === clues.isbn) s += 0.5;
  if (c.isbn) s += 0.05;
  return s;
}

// MARK: Sources

async function getText(url) {
  try {
    const res = await fetch(url, { headers: UA, signal: AbortSignal.timeout(20000) });
    return res.ok ? await res.text() : null;
  } catch { return null; }
}
async function getJSON(url) {
  const t = await getText(url);
  try { return t ? JSON.parse(t) : null; } catch { return null; }
}

async function googleBooks(title, author, isbn, freeText) {
  const byIsbn = isbn && !title && !freeText;
  let q = freeText || (byIsbn ? `isbn:${isbn}` : `intitle:${title}`);
  if (!freeText && !byIsbn && author) q += ` inauthor:${surnameOf(author)}`;
  const json = await getJSON(`https://www.googleapis.com/books/v1/volumes?q=${encodeURIComponent(q)}&maxResults=10&printType=books`);
  return (json?.items || []).map(({ volumeInfo: v = {} }) => {
    const ids = v.industryIdentifiers || [];
    return { ...emptyRecord(), title: v.title || "", subtitle: v.subtitle || "", authors: v.authors || [], publisher: v.publisher || "",
      year: v.publishedDate || "", isbn: (ids.find((i) => i.type === "ISBN_13") || ids.find((i) => i.type === "ISBN_10") || {}).identifier || "",
      sources: ["Google Books"] };
  });
}

async function openLibrarySearch(title, author, freeText) {
  if (!title && !freeText) return [];
  const p = new URLSearchParams({ limit: "8", fields: "title,subtitle,author_name,lcc,lccn,isbn,first_publish_year,publisher,subject" });
  if (freeText) p.set("q", freeText); else p.set("title", title);
  if (!freeText && author) p.set("author", author);
  const json = await getJSON(`https://openlibrary.org/search.json?${p}`);
  return (json?.docs || []).map((d) => {
    const isbns = d.isbn || [];
    const lcc = d.lcc?.[0];
    return { ...emptyRecord(), title: d.title || "", subtitle: d.subtitle || "", authors: d.author_name || [], publisher: d.publisher?.[0] || "",
      year: d.first_publish_year ? String(d.first_publish_year) : "", isbn: isbns.find((i) => i.length === 13) || isbns[0] || "",
      lccn: d.lccn?.[0] || "", lcCallNumber: lcc ? fromOpenLibraryLCC(lcc) : "", callNumberSource: lcc ? "Open Library" : "",
      sources: ["Open Library"] };
  });
}

async function openLibraryEdition(isbn) {
  const e = await getJSON(`https://openlibrary.org/isbn/${isbn}.json`);
  if (!e) return null;
  const lcc = (e.lc_classifications || []).find(Boolean);
  return { ...emptyRecord(), title: e.title || "", subtitle: e.subtitle || "", edition: e.edition_name || "", publisher: e.publishers?.[0] || "",
    place: e.publish_places?.[0] || "", year: e.publish_date || "", lccn: e.lccn?.[0] || "", isbn,
    lcCallNumber: lcc || "", callNumberSource: lcc ? "Open Library" : "", sources: ["Open Library"],
    catalogURL: `https://openlibrary.org/isbn/${isbn}` };
}

// MODS (from LC's SRU server and lccn.loc.gov)
const xml = new XMLParser({ ignoreAttributes: false, attributeNamePrefix: "@", removeNSPrefix: true, textNodeName: "#text", trimValues: true });
const arr = (x) => (x === undefined || x === null ? [] : Array.isArray(x) ? x : [x]);
const txt = (x) => (x === undefined || x === null ? "" : typeof x === "object" ? String(x["#text"] ?? "") : String(x));

function findMods(node, out = []) {
  if (!node || typeof node !== "object") return out;
  for (const [k, v] of Object.entries(node)) {
    if (k === "mods") arr(v).forEach((m) => out.push(m));
    else if (typeof v === "object") arr(v).forEach((child) => findMods(child, out));
  }
  return out;
}

const RELATOR_CODES = { aut: "author", edt: "editor", ill: "illustrator", trl: "translator", pht: "photographer", ctb: "contributor",
  isb: "issuing body", his: "host institution", aui: "author of introduction" };

/** A MODS name as an LC heading: "Buchanan, Peter, 1942-" (personal) or "Parent. Subordinate" (corporate). */
function modsNameParts(n) {
  const parts = arr(n.namePart);
  const typed = (t) => parts.filter((p) => typeof p === "object" && p["@type"] === t).map(txt).filter(Boolean);
  const plain = parts.filter((p) => typeof p !== "object" || !p["@type"]).map(txt).filter(Boolean);
  const date = typed("date")[0] || "";
  const corporate = n["@type"] === "corporate" || n["@type"] === "conference";
  let base;
  if (typed("family").length) base = [typed("family").join(" "), typed("given").join(" ")].filter(Boolean).join(", ");
  else base = corporate ? plain.map((p) => p.replace(/\.$/, "")).join(". ") : [...plain, ...typed("given")].join(" ");
  base = base.replace(/[\s,]+$/, "");
  const terms = typed("termsOfAddress").join(" ");
  if (terms) base = `${base}, ${terms}`;
  if (!corporate) base = base.replace(/\.$/, "");
  return { base, heading: date ? `${base}, ${date}` : base, corporate };
}

function modsRole(n) {
  const terms = arr(n.role).flatMap((r) => arr(r.roleTerm));
  const text = terms.find((t) => typeof t !== "object" || t["@type"] !== "code");
  if (text && txt(text)) return txt(text).replace(/[.,;\s]+$/, "");
  const code = terms.find((t) => typeof t === "object" && t["@type"] === "code");
  return RELATOR_CODES[txt(code).toLowerCase()] || "";
}

const orderedXml = new XMLParser({ ignoreAttributes: true, removeNSPrefix: true, preserveOrder: true });

/** For each <mods> record, for each <subject>, the child element names in document order
 * (e.g. ["topic","geographic","topic","temporal"]), so subdivisions keep LC's order. */
function subjectSequences(xmlText) {
  let doc; try { doc = orderedXml.parse(xmlText); } catch { return []; }
  const out = [];
  const tagOf = (node) => Object.keys(node).find((k) => k !== ":@" && k !== "#text");
  const walk = (nodes) => {
    for (const node of nodes || []) {
      const tag = tagOf(node);
      if (!tag) continue;
      if (tag === "mods") {
        out.push((node.mods || []).filter((c) => tagOf(c) === "subject").map((c) => (c.subject || []).map(tagOf).filter(Boolean)));
      } else if (Array.isArray(node[tag])) walk(node[tag]);
    }
  };
  walk(doc);
  return out;
}

export function parseMODS(xmlText) {
  let doc; try { doc = xml.parse(xmlText); } catch { return []; }
  const sequences = subjectSequences(xmlText);
  return findMods(doc).map((m, recordIndex) => {
    const r = { ...emptyRecord(), genres: [], catalogNotes: [], addedEntries: [] };
    const ti = arr(m.titleInfo).find((t) => !t["@type"]) || arr(m.titleInfo)[0] || {};
    r.title = `${txt(ti.nonSort)}${txt(ti.nonSort) && !txt(ti.nonSort).endsWith(" ") ? " " : ""}${txt(ti.title)}`.trim();
    r.subtitle = txt(ti.subTitle);
    const names = arr(m.name).map((n) => ({ n, ...modsNameParts(n) })).filter((x) => x.base);
    let primary = names.findIndex((x) => x.n["@usage"] === "primary");
    if (primary < 0 && names.length) primary = 0;
    names.forEach((x, i) => {
      if (i === primary) r.authorHeading = x.heading;
      else { const role = modsRole(x.n); r.addedEntries.push(role ? `${x.heading} — ${role}` : x.heading); }
      r.authors.push(x.corporate ? x.base : nameDisplay(x.base));
    });
    for (const p of arr(m.physicalDescription)) for (const e of arr(p.extent)) if (txt(e)) r.physicalDescription = r.physicalDescription ? `${r.physicalDescription} ; ${txt(e)}` : txt(e);
    for (const n of arr(m.note)) {
      if (typeof n === "object" && n["@type"] === "statement of responsibility") continue;
      if (txt(n)) r.catalogNotes.push(txt(n));
    }
    r.tableOfContents = arr(m.tableOfContents).map(txt).filter(Boolean).join(" -- ");
    for (const g of arr(m.genre)) if (typeof g === "object" && g["@authority"] === "lcgft" && txt(g)) r.genres.push(txt(g).replace(/\.$/, ""));
    for (const id of arr(m.identifier)) if (typeof id === "object" && id["@type"] === "oclc" && !r.oclcNumber) r.oclcNumber = txt(id).replace(/\D/g, "");
    for (const ri of arr(m.recordInfo)) for (const id of arr(ri.recordIdentifier)) {
      if (!r.oclcNumber && typeof id === "object" && /ocolc/i.test(id["@source"] || "")) r.oclcNumber = txt(id).replace(/\D/g, "");
    }
    for (const o of arr(m.originInfo)) {
      if (!r.edition) r.edition = txt(arr(o.edition)[0]);
      if (!r.publisher) r.publisher = txt(arr(o.publisher)[0]);
      if (!r.year) r.year = txt(arr(o.dateIssued)[0]);
      if (!r.place) {
        for (const pl of arr(o.place)) for (const pt of arr(pl.placeTerm)) if (typeof pt === "object" && pt["@type"] === "text" && !r.place) r.place = txt(pt);
      }
    }
    arr(m.subject).forEach((s, subjectIndex) => {
      const auth = s["@authority"] || "";
      if (auth && auth !== "lcsh") return;
      // Values of each kind, consumed in the order the elements appear in the document.
      const queues = {
        name: arr(s.name).map((n) => modsNameParts(n).heading),
        titleInfo: arr(s.titleInfo).map((t) => txt(t.title)),
      };
      for (const key of ["topic", "geographic", "temporal", "genre"]) queues[key] = arr(s[key]).map(txt);
      const order = sequences[recordIndex]?.[subjectIndex]
        || ["name", "titleInfo", "topic", "geographic", "temporal", "genre"].flatMap((k) => queues[k].map(() => k));
      const parts = [];
      for (const k of order) { const v = queues[k]?.shift(); if (v) parts.push(v); }
      if (parts.length) r.subjects.push(parts.join(" -- "));
    });
    const lcc = arr(m.classification).find((c) => typeof c === "object" && c["@authority"] === "lcc");
    if (lcc) { r.lcCallNumber = txt(lcc); r.callNumberSource = "Library of Congress"; }
    for (const id of arr(m.identifier)) {
      if (typeof id !== "object") continue;
      if (id["@type"] === "isbn" && !r.isbn) r.isbn = txt(id).split(" ")[0];
      if (id["@type"] === "lccn" && !r.lccn) r.lccn = txt(id);
    }
    r.sources = ["Library of Congress"];
    r.recordSource = "Library of Congress";
    if (r.lccn) r.catalogURL = `https://lccn.loc.gov/${r.lccn.replace(/\s/g, "")}`;
    return r;
  });
}

async function lcSRU(query, anchor) {
  const p = new URLSearchParams({ version: "1.1", operation: "searchRetrieve", query, maximumRecords: "5", recordSchema: "mods" });
  const t = await getText(`http://lx2.loc.gov:210/lcdb?${p}`);
  if (!t) return null;
  const matching = parseMODS(t).filter((r) => verifies(r, anchor));
  if (!matching.length) return null;
  return matching.reduce((a, b) => (titleScore(anchor.title, b.title) > titleScore(anchor.title, a.title) ? b : a));
}

/** LC permalink record by LCCN; an LCCN taken from another source must lead to the same book. */
async function lcByLCCN(lccn, anchor) {
  const clean = lccn.replace(/\s/g, "");
  const t = await getText(`https://lccn.loc.gov/${clean}/mods`);
  const r = t ? parseMODS(t)[0] : null;
  if (!r || !verifies(r, anchor)) return null;
  r.lccn ||= clean; r.catalogURL = `https://lccn.loc.gov/${clean}`;
  return r;
}

async function locSearch(anchor) {
  const author = anchor.authors?.[0] ? surnameOf(anchor.authors[0]) : "";
  const p = new URLSearchParams({ q: [anchor.title, author].filter(Boolean).join(" "), fo: "json", c: "8", at: "results" });
  const json = await getJSON(`https://www.loc.gov/books/?${p}`);
  const first = (x) => (Array.isArray(x) ? x[0] : x) || "";
  for (const item of json?.results || []) {
    if (!first(item.call_number)) continue;
    const r = { ...emptyRecord(), title: item.title || "", authors: arr(item.contributor), lcCallNumber: first(item.call_number),
      callNumberSource: "Library of Congress", lccn: first(item.number_lccn), subjects: arr(item.subject).slice(0, 8),
      year: first(item.date), sources: ["Library of Congress"], catalogURL: item.id || "" };
    if (verifies(r, anchor)) return r;
  }
  return null;
}

// MARK: Pipeline

/**
 * Same order as the iPhone app, so a record for a different book can never slip in:
 * 1. Identify the book: candidate editions (Google Books, Open Library, or Claude research when
 *    neither finds it) must match both title and author; the best fixes the book's identity.
 * 2. Library of Congress data last, for exactly that book (ISBN, LCCN, title and author); every LC
 *    record must match the identified title and author before its call number is used.
 * 3. Verify the finished record against the original clues.
 * With no title (repairing from a spine), the spine text is searched and a candidate's title must
 * be printed on the spine.
 */
export async function lookup(clues, { deep = true } = {}) {
  clues = { ...clues, title: String(clues.title || "").trim(), authors: clues.authors || [] };
  const title = clues.title;
  const spineMode = !title && !!String(clues.spineText || "").trim();
  if (!title && !clues.isbn && !spineMode) return null;
  const author = clues.authors[0] || "";
  const freeText = spineMode ? searchTextFromSpine(clues.spineText) : null;

  // 1. Identify the book.
  const [gb, ol] = await Promise.all([googleBooks(title, author, clues.isbn, freeText), openLibrarySearch(title, author, freeText)]);
  const cands = [...gb, ...ol].filter((c) => verifies(c, clues)).sort((a, b) => score(b, clues) - score(a, clues));
  if (title && clues.isbn && !cands.some((c) => c.isbn === clues.isbn)) clues = { ...clues, isbn: "" };   // stale ISBN

  let identity = cands[0] ? { ...cands[0], sources: [...cands[0].sources] } : null, researched = null;
  if (!identity && deep) {
    try { const r = await cachedResearch(clues, {}); if (r && verifies(r, clues)) identity = researched = r; }
    catch (e) { console.warn("research failed:", e.message); }
  }
  if (!identity) return null;
  let record = identity;

  // From here on, everything must match this identified book.
  const anchor = { title: record.title, authors: record.authors.length ? record.authors : clues.authors, publisher: record.publisher, isbn: record.isbn };
  const same = cands.filter((c) => verifies(c, anchor));
  const uniq = (a) => [...new Set(a.filter(Boolean))];
  const isbns = uniq([record.isbn, ...same.slice(0, 4).map((c) => c.isbn)]);
  const lccns = uniq([record.lccn, ...same.slice(0, 4).map((c) => c.lccn)]);

  // 2. Library of Congress data, last.
  let lc = null;
  for (const i of isbns.slice(0, 3)) if (!lc) lc = await lcSRU(`bath.isbn=${i}`, anchor);
  for (const l of lccns.slice(0, 3)) if (!lc) lc = await lcByLCCN(l, anchor);
  if (!lc) {
    let q = `dc.title="${anchor.title.replace(/"/g, "")}"`;
    if (anchor.authors[0]) q += ` and dc.creator="${surnameOf(anchor.authors[0])}"`;
    lc = await lcSRU(q, anchor);
  }
  if (lc) {
    if (lc.title) { record.title = lc.title; record.subtitle = lc.subtitle; }
    if (lc.lcCallNumber) { record.lcCallNumber = lc.lcCallNumber; record.callNumberSource = "Library of Congress"; }
    if (lc.subjects.length) record.subjects = lc.subjects;
    if (lc.authorHeading) record.authorHeading = lc.authorHeading;
    if (lc.lccn) record.lccn = lc.lccn;
    if (lc.catalogURL) record.catalogURL = lc.catalogURL;
    for (const k of ["edition", "place", "publisher", "year"]) if (!record[k]) record[k] = lc[k];
    for (const k of TEXT_FIELDS) if (lc[k]) record[k] = lc[k];
    for (const k of LIST_FIELDS) if (lc[k]?.length) record[k] = lc[k];
    record.recordSource = "Library of Congress";
    if (!record.sources.includes("Library of Congress")) record.sources.push("Library of Congress");
  }
  if (!hasAuthoritativeCall(record)) for (const i of isbns.slice(0, 3)) {
    if (record.lcCallNumber) break;
    const ed = await openLibraryEdition(i);
    if (ed && verifies(ed, anchor)) fillGaps(record, ed);
  }
  if (!record.lcCallNumber) { const l = await locSearch(anchor); if (l) fillGaps(record, l); }
  // HathiTrust (free) before any Claude research.
  if (!hasAuthoritativeCall(record) || !record.subjects.length) {
    const h = await hathiTrust({ isbns, lccns, oclc: record.oclcNumber }, anchor);
    if (h) {
      if (!hasAuthoritativeCall(record) && h.lcCallNumber) { record.lcCallNumber = h.lcCallNumber; record.callNumberSource = h.callNumberSource; }
      if (!record.subjects.length) record.subjects = h.subjects;
      fillGaps(record, h);
      if (!record.sources.includes("HathiTrust")) record.sources.push("HathiTrust");
    }
  }

  if (deep && (!hasAuthoritativeCall(record) || !record.subjects.length)) {
    try {
      const r = researched || await cachedResearch(anchor, record);
      if (r && verifies(r, anchor)) {
        if (!hasAuthoritativeCall(record) && r.lcCallNumber) { record.lcCallNumber = r.lcCallNumber; record.callNumberSource = r.callNumberSource; }
        fillGaps(record, r);
      }
    } catch (e) { console.warn("research failed:", e.message); }
  }

  // 3. Final verification.
  if (!verifies(record, clues)) return null;
  if (!record.authors.length) record.authors = clues.authors;
  return normalizeRecord(record);
}

// MARK: Possible matches (for Identify)

/**
 * Possible books for what the user knows: an exact or partial title, author or editor, and any other
 * details ("exhibition catalogue, Carnegie Museum of Art, 1990s"). Searches Google Books and Open
 * Library by title and by free text, and, when that finds little or details were given, asks Claude
 * to search the web. Returns up to 8 distinct editions, best first. The user picks one, and
 * `lookup` then fetches its Library of Congress record.
 */
export async function findCandidates(clues, { deep = true } = {}) {
  const title = String(clues.title || "").trim();
  const authors = clues.authors || [];
  const keywords = String(clues.keywords || "").trim();
  const free = [title, ...authors, clues.publisher || "", keywords].filter(Boolean).join(" ");
  if (!free) return [];

  const searches = [googleBooks("", "", "", free), openLibrarySearch("", "", free)];
  if (title) searches.push(googleBooks(title, authors[0] || "", "", null), openLibrarySearch(title, authors[0] || "", null));
  if (clues.isbn) searches.push(googleBooks("", "", clues.isbn, null));
  let found = (await Promise.all(searches)).flat().filter((c) => c.title);

  const wanted = tokens(free);
  const rank = (c) => {
    const text = `${c.title} ${c.subtitle} ${c.authors.join(" ")} ${c.publisher} ${c.year}`;
    const have = tokens(text);
    let hit = 0; for (const w of wanted) if (have.has(w)) hit++;
    let s = wanted.size ? hit / wanted.size : 0;
    if (title) s += titleScore(title, `${c.title} ${c.subtitle}`);
    if (authorsMatch(authors, c) === true) s += 0.4;
    if (authorsMatch(authors, c) === false) s -= 0.4;
    if (clues.isbn && c.isbn === clues.isbn) s += 1;
    return s;
  };
  found = found.map((c) => ({ ...c, _score: rank(c) })).filter((c) => c._score > 0.25);

  if (deep && (found.length < 3 || keywords)) {
    try {
      const { suggestBooks } = await import("./claude.js");
      const ai = await suggestBooks({ title, authors, publisher: clues.publisher || "", keywords, isbn: clues.isbn || "" });
      found.push(...ai.map((c) => ({ ...emptyRecord(), ...c, sources: ["Claude research (web)"], _score: rank({ ...emptyRecord(), ...c }) + 0.3 })));
    } catch (e) { console.warn("suggest failed:", e.message); }
  }

  // One entry per edition (same title, year and publisher), best first.
  const seen = new Map();
  for (const c of found.sort((a, b) => b._score - a._score)) {
    const key = [fold(c.title), String(c.year).slice(0, 4), fold(c.publisher).split(" ")[0]].join("|");
    if (!seen.has(key)) seen.set(key, c);
  }
  return [...seen.values()].slice(0, 8).map(({ _score, ...c }) => normalizeRecord({ ...c, subjects: c.subjects || [], sources: c.sources || [] }));
}

// MARK: HathiTrust (free; MARC records from research libraries, often with LC's own 050)

const marcXml = new XMLParser({ ignoreAttributes: false, attributeNamePrefix: "@", removeNSPrefix: true, textNodeName: "#text",
                                trimValues: true, parseTagValue: false, isArray: (name) => ["record", "datafield", "subfield", "controlfield"].includes(name) });

/** Parses MARCXML (one or more records) into catalog records. */
export function parseMARCXML(text) {
  let doc; try { doc = marcXml.parse(text); } catch { return []; }
  const recs = doc.collection?.record || doc.record || [];
  return recs.map((rec) => {
    const fields = rec.datafield || [];
    const sub = (f, codes) => (f.subfield || []).filter((x) => codes.includes(x["@code"])).map((x) => String(x["#text"] ?? "").trim()).filter(Boolean);
    const all = (tag) => fields.filter((f) => f["@tag"] === tag);
    const one = (tag, codes) => { const f = all(tag)[0]; return f ? sub(f, codes).join(" ") : ""; };
    const strip = (x) => x.replace(/\s*[/:;,.]\s*$/, "").trim();
    const r = emptyRecord();
    r.title = strip(one("245", ["a"])); r.subtitle = strip(one("245", ["b"]));
    r.authorHeading = strip(one("100", ["a", "d"]) || one("110", ["a", "b"]));
    if (r.authorHeading) r.authors = [nameDisplay(r.authorHeading.replace(/,\s*[\d-]+$/, ""))];
    r.edition = strip(one("250", ["a"]));
    const pub = all("264").find((f) => f["@ind2"] === "1") || all("260")[0];
    if (pub) { r.place = strip(sub(pub, ["a"])[0] || ""); r.publisher = strip(sub(pub, ["b"])[0] || ""); r.year = (sub(pub, ["c"])[0] || "").match(/\d{4}/)?.[0] || ""; }
    r.physicalDescription = strip(all("300")[0] ? sub(all("300")[0], ["a", "b", "c"]).join(" ") : "");
    r.isbn = (one("020", ["a"]).match(/\d{13}|\d{9}[\dXx]/) || [""])[0];
    r.lccn = one("010", ["a"]).replace(/\s/g, "");
    r.oclcNumber = (all("035").flatMap((f) => sub(f, ["a"])).find((x) => /\(OCoLC\)/.test(x)) || "").replace(/\D/g, "");
    const lc = all("050")[0], local = all("090")[0];
    const call = lc || local;
    if (call) {
      r.lcCallNumber = normalizeCallNumber(sub(call, ["a", "b"]).join(" "));
      r.callNumberSource = lc && lc["@ind2"] === "0" ? "Library of Congress" : "Other library catalog";
    }
    r.subjects = normalizeSubjects([...all("600"), ...all("610"), ...all("650"), ...all("651")]
      .filter((f) => f["@ind2"] === "0")
      .map((f) => (f.subfield || []).filter((x) => "abcdqtvxyz".includes(x["@code"]))
        .reduce((acc, x) => "vxyz".includes(x["@code"]) ? `${acc} -- ${String(x["#text"]).trim()}` : `${acc}${acc ? " " : ""}${String(x["#text"]).trim()}`, "")));
    r.genres = all("655").map((f) => strip(sub(f, ["a"]).join(" "))).filter(Boolean);
    r.sources = ["HathiTrust"];
    r.recordSource = "Other library";
    return r;
  });
}

/**
 * HathiTrust's catalog API by ISBN, LCCN or OCLC number; returns the first record that matches the identified book.
 * `fetchText` can be replaced in tests.
 */
export async function hathiTrust({ isbns = [], lccns = [], oclc = "" }, anchor, { fetchText = getText } = {}) {
  const ids = [...isbns.slice(0, 2).map((i) => `isbn/${i}`), ...lccns.slice(0, 1).map((l) => `lccn/${l}`), ...(oclc ? [`oclc/${oclc}`] : [])];
  for (const id of ids) {
    const t = await fetchText(`https://catalog.hathitrust.org/api/volumes/full/${id}.json`);
    let json; try { json = t ? JSON.parse(t) : null; } catch { json = null; }
    for (const rec of Object.values(json?.records || {})) {
      for (const r of parseMARCXML(rec["marc-xml"] || "")) {
        if (verifies(r, anchor)) { r.catalogURL = rec.recordURL || ""; return r; }
      }
    }
  }
  return null;
}

// MARK: Research cache (shared by every library on the server)

/** The server replaces these with its database; by default nothing is cached. */
export const researchCache = { get: () => null, put: () => {} };

/** `isbn:<digits>` when the ISBN is known, otherwise `t:<folded title>|<folded first-author surname>`. */
export function researchKey(clues) {
  const isbn = String(clues.isbn || "").replace(/[^\dXx]/g, "");
  if (isbn) return `isbn:${isbn.toUpperCase()}`;
  const norm = (x) => fold(x).replace(/[^a-z0-9]+/g, " ").trim();
  const title = norm(clues.title);
  return title ? `t:${title}|${norm(surnameOf(clues.authors?.[0] || ""))}` : "";
}

/** Claude research, reusing any earlier research of the same book on this server. */
export async function cachedResearch(clues, partial = {}, research = researchBook) {
  const key = researchKey(clues);
  const hit = key && researchCache.get(key);
  if (hit) return hit;
  const r = await research(clues, partial);
  if (r && key) {
    researchCache.put(key, r);
    const byIsbn = r.isbn && researchKey({ isbn: r.isbn });
    if (byIsbn && byIsbn !== key) researchCache.put(byIsbn, r);
  }
  return r;
}

// MARK: Subject precedent (for locally assigned call numbers)

/**
 * LC records catalogued under a subject's main heading that carry an LC call number:
 * [{ call, subjects, genres }]. `fetchText` can be replaced in tests.
 */
export async function subjectPrecedent(mainHeading, { fetchText = getText } = {}) {
  const heading = String(mainHeading || "").trim();
  if (!heading) return [];
  const p = new URLSearchParams({ version: "1.1", operation: "searchRetrieve", query: `dc.subject="${heading.replace(/(["\\])/g, "\\$1")}"`,
                                  maximumRecords: "50", recordSchema: "mods" });
  const t = await fetchText(`http://lx2.loc.gov:210/lcdb?${p}`);
  if (!t) return [];
  return parseMODS(t).filter((r) => r.lcCallNumber)
    .map((r) => ({ call: normalizeCallNumber(r.lcCallNumber), subjects: r.subjects, genres: r.genres }));
}
