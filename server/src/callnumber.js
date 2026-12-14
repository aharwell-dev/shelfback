// Locally assigned call numbers: for each of a book's subjects, the class number and first cutter that
// Library of Congress records (and the owner's own LC-numbered books) use for that subject, then the
// work's cutter, the year, and a workmark if the number is already taken in the library.
import { XMLParser } from "fast-xml-parser";
import { subjectPrecedent } from "./catalog.js";
import { suggestClassNumbers } from "./claude.js";
import { splitList, mainHeadingOf, fold, classKey, secondCutter, normalizeCallNumber, proposedSubjectIndex,
         isExhibitionCatalog, assembleCallNumber, withWorkmark, isPersonalName, looksCorporate } from "./marc.js";

export const SUGGESTED_BASIS = "Suggested from the LC classification schedules; no LC precedent found";

// MARK: LC authority records (MARC 053: the LC classification number for a subject or name)

const authXml = new XMLParser({ ignoreAttributes: false, attributeNamePrefix: "@", removeNSPrefix: true, textNodeName: "#text",
                                parseTagValue: false, isArray: (n) => ["datafield", "subfield", "record"].includes(n) });

/** The first 053 in a MARCXML authority record: { classNumber, rangeEnd, caption } or null. */
export function parse053(text) {
  let doc; try { doc = authXml.parse(text); } catch { return null; }
  const rec = (doc.collection?.record || doc.record || [])[0];
  const f = (rec?.datafield || []).find((d) => d["@tag"] === "053");
  if (!f) return null;
  const sub = (c) => String((f.subfield || []).find((x) => x["@code"] === c)?.["#text"] ?? "").trim();
  const classNumber = sub("a").replace(/\s+/g, "");
  return classNumber ? { classNumber, rangeEnd: sub("b").replace(/\s+/g, ""), caption: sub("c") } : null;
}

async function defaultFetch(url, { redirect = "follow" } = {}) {
  try {
    const res = await fetch(url, { redirect, headers: { "User-Agent": "Shelfback/0.2 (personal library cataloging app)" }, signal: AbortSignal.timeout(15000) });
    return { status: res.status, headers: res.headers, text: res.ok ? await res.text() : "" };
  } catch { return null; }
}

/**
 * The class number LC's own authority record gives for a heading, from id.loc.gov (subjects, then names).
 * Returns { classNumber, rangeEnd, caption, uri } or null. `fetchURL` can be replaced in tests; it returns
 * { status, headers, text } like `defaultFetch`.
 */
export async function authorityClassNumber(heading, { fetchURL = defaultFetch } = {}) {
  const h = String(heading || "").trim().replace(/\.$/, "");
  if (!h) return null;
  for (const scheme of ["subjects", "names"]) {
    const res = await fetchURL(`https://id.loc.gov/authorities/${scheme}/label/${encodeURIComponent(h)}`, { redirect: "manual" });
    const uri = res?.headers?.get?.("x-uri") || res?.headers?.get?.("location") || "";
    if (!uri || !/^https?:\/\/id\.loc\.gov\//.test(uri)) continue;
    const rec = await fetchURL(`${uri.replace(/\.html$/, "")}.marcxml.xml`);
    const c = rec?.text && parse053(rec.text);
    if (c) return { ...c, uri };
  }
  return null;
}
const plural = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;

const isExhibitionRecord = (r) => (r.subjects || []).some((s) => s.split(" -- ").slice(1).some((p) => p.trim().toLowerCase() === "exhibitions"))
  || (r.genres || []).some((g) => /exhibition catalogs/i.test(g));

function mostFrequent(values) {
  const counts = new Map();
  for (const v of values) if (v) counts.set(v, (counts.get(v) || 0) + 1);
  return [...counts.entries()].sort((a, b) => b[1] - a[1] || (a[0] < b[0] ? -1 : 1))[0]?.[0] || "";
}

/**
 * The winning class key among precedent call numbers, and the option built from it.
 * `precedent` items are { call, subjects, genres, local }.
 */
export function tallyOption(book, row, precedent, library) {
  const recs = precedent.map((p) => ({ ...p, key: classKey(p.call) })).filter((p) => p.key);
  const base = { subject: row.subject, mainHeading: row.mainHeading, classKey: "", number: "", basis: "", count: 0, total: recs.length,
                 lcCount: 0, localCount: 0, source: "none" };
  if (!recs.length) return base;
  // Most frequent; ties: the one in the owner's library, then the shorter key.
  const top = (keyOf) => {
    const tally = new Map();
    for (const r of recs) {
      const k = keyOf(r);
      const t = tally.get(k) || { key: k, n: 0, local: false };
      t.n++; t.local ||= !!r.local;
      tally.set(k, t);
    }
    return [...tally.values()].sort((a, b) => b.n - a.n || Number(b.local) - Number(a.local) || a.key.length - b.key.length || (a.key < b.key ? -1 : 1))[0];
  };
  // A first cutter shared by enough precedent is the subject's own (e.g. a person: NA1123.P47); otherwise the
  // records' first cutters are their own authors', so take the class number alone and cutter this work.
  // For a person or body (or the main-entry fallback) the first cutter is the subject's, even from one record.
  const nameShaped = row.fallback || isPersonalName(row.mainHeading) || looksCorporate(row.mainHeading);
  let win = top((r) => r.key);
  let match = (r) => r.key === win.key;
  if (!nameShaped && !(win.n >= 2 && win.n >= 0.4 * recs.length)) {
    win = top((r) => r.key.replace(/\.[A-Z]\d+$/, ""));
    const k = win.key;
    match = (r) => r.key.replace(/\.[A-Z]\d+$/, "") === k;
  }
  const formCutter = isExhibitionCatalog(book)
    ? mostFrequent(recs.filter((r) => match(r) && isExhibitionRecord(r)).map((r) => secondCutter(r.call))) : "";
  const lcN = recs.filter((r) => !r.local).length, localN = recs.length - lcN;
  const basis = lcN ? `Based on ${plural(lcN, "LC record")} for ${row.mainHeading}${localN ? ` and ${localN} in your library` : ""}`
                    : `Based on ${plural(localN, "book")} in your library with ${row.mainHeading}`;
  return { ...base, classKey: win.key, number: withWorkmark(assembleCallNumber(book, win.key, row.mainHeading, formCutter), book.uid, library),
           basis, count: win.n, lcCount: lcN, localCount: localN, source: lcN ? "lc" : "local" };
}

/** Books in the library (other than this one) with an LC (not local) call number under the main heading. */
function localPrecedent(book, mainHeading, library) {
  const want = fold(mainHeading);
  return library.filter((b) => b.uid !== book.uid && b.lcCallNumber && !b.callNumberLocal
                             && splitList(b.subjectsText).some((s) => fold(mainHeadingOf(s)) === want))
    .map((b) => ({ call: normalizeCallNumber(b.lcCallNumber), subjects: splitList(b.subjectsText), genres: splitList(b.genresText), local: true }));
}

/**
 * Options for a book: one per subject heading (at most five), or the main entry when it has no subjects.
 * Returns { options, proposed }. `precedent` and `suggest` can be replaced in tests.
 */
export async function callNumberOptions(book, library, { precedent = subjectPrecedent, suggest = suggestClassNumbers,
                                                        authority = authorityClassNumber } = {}) {
  const subjects = splitList(book.subjectsText).slice(0, 5);
  const rows = subjects.length ? subjects.map((s) => ({ subject: s, mainHeading: mainHeadingOf(s) }))
    : book.authorHeading ? [{ subject: book.authorHeading, mainHeading: book.authorHeading, fallback: true }] : [];
  const proposed = subjects.length ? proposedSubjectIndex(subjects, book.title, book.subtitle) : 0;

  const options = await Promise.all(rows.map(async (row) => {
    let lc = [];
    try { lc = await precedent(row.mainHeading); } catch (e) { console.warn("precedent search failed:", e.message); }
    return tallyOption(book, row, [...lc.map((r) => ({ ...r, local: false })), ...localPrecedent(book, row.mainHeading, library)], library);
  }));

  // LC's authority record for the heading (free) before asking Claude.
  await Promise.all(options.filter((o) => !o.classKey).map(async (o) => {
    let a = null;
    try { a = await authority(o.mainHeading); } catch (e) { console.warn("authority lookup failed:", e.message); }
    const key = a ? classKey(a.classNumber) : "";
    if (!key) return;
    const range = a.rangeEnd ? ` (start of the range ${a.classNumber}–${a.rangeEnd})` : "";
    Object.assign(o, { classKey: key, number: withWorkmark(assembleCallNumber(book, key, o.mainHeading, ""), book.uid, library),
                       basis: `From the LC authority record for ${o.mainHeading}${range}`, source: "authority" });
  }));

  // One Claude call for every option still without a class number; without it the owner types a number.
  const missing = options.filter((o) => !o.classKey);
  if (missing.length) {
    let suggested = [];
    try { suggested = await suggest(book, missing.map((o) => o.subject)); } catch (e) { console.warn("class number suggestion failed:", e.message); }
    missing.forEach((o, i) => {
      const s = suggested.find((x) => fold(x.subject) === fold(o.subject)) || (suggested.length === missing.length ? suggested[i] : null);
      const key = s ? classKey(s.classNumber) : "";
      if (!key) return;
      Object.assign(o, { classKey: key, number: withWorkmark(assembleCallNumber(book, key, o.mainHeading, ""), book.uid, library),
                         basis: SUGGESTED_BASIS, source: "suggested", rationale: s.rationale || "" });
    });
  }
  return { options, proposed };
}
