// RDA/MARC records for Shelfback books: the LC cutter table, call-number pieces, and MARC 21
// (ISO 2709 and MARCXML), MODS and a tagged text display. No dependencies, so the web companion
// loads this same file (served as /marc.js) and both sides produce identical records.

// MARK: Text helpers

export const fold = (s) => String(s ?? "").toLowerCase().normalize("NFD").replace(/[̀-ͯ]/g, "").trim();
const stripDiacritics = (s) => String(s ?? "").normalize("NFD").replace(/[̀-ͯ]/g, "");
export const splitList = (s) => String(s || "").split("|").map((x) => x.trim()).filter(Boolean);
export const splitLines = (s) => String(s || "").split(/\r?\n/).map((x) => x.trim()).filter(Boolean);

// MARK: Call numbers

/** "HT167 .J3 1961" → "HT167.J3 1961" (same rules as the iPhone app's LCCallNumber.normalize). */
export function normalizeCallNumber(raw) {
  let s = String(raw || "").toUpperCase().trim().replace(/\s+/g, " ");
  if (!s) return "";
  s = s.replace(/^([A-Z]{1,3})\s+(\d)/, "$1$2");
  s = s.replace(/^([A-Z]{1,3}\d+(?:\.\d+)?)\s*\.?\s*([A-Z]\d)/, "$1.$2");
  s = s.replace(/\s\.([A-Z]\d)/g, " $1");
  s = s.replace(/(\s\d{4})([A-Z])(?=\s|$)/g, (_, y, w) => y + w.toLowerCase());   // workmark: "1992a"
  return s.trim();
}

/** Sortable key placing call numbers in shelf order (equivalent to LCCallNumber.sortKey). */
export function callSortKey(call) {
  const s = normalizeCallNumber(call);
  if (!s) return "~";
  const m = s.match(/^([A-Z]+)\s*(\d+(?:\.\d+)?)?(.*)$/);
  if (!m) return s;
  return m[1].padEnd(3, " ") + parseFloat(m[2] || "0").toFixed(4).padStart(10, "0") + m[3].replace(/\s/g, "");
}

const CLASS_RE = /^([A-Z]{1,3}\d+(?:\.\d+)?)(\.[A-Z]\d+)?(.*)$/;

/** Class letters + number + first cutter if present: "NA1123.P47 A4 1989" → "NA1123.P47". */
export function classKey(call) {
  const m = normalizeCallNumber(call).match(CLASS_RE);
  return m ? m[1] + (m[2] || "") : "";
}
export const keyHasCutter = (key) => /\.[A-Z]\d/.test(String(key || ""));

/** The second cutter after the class key: "NA1123.P47 A4 1989" → "A4". */
export function secondCutter(call) {
  const m = normalizeCallNumber(call).match(CLASS_RE);
  if (!m || !m[2]) return "";
  const next = m[3].trim().split(" ")[0] || "";
  return /^[A-Z]\d+[A-Z]?$/.test(next) ? next : "";
}

/** MARC 050: $a class number and first cutter, $b the rest. Without a first cutter, $a is everything before the first space. */
export function splitCallNumber(call) {
  const s = normalizeCallNumber(call);
  const m = s.match(CLASS_RE);
  if (m && m[2]) return { a: m[1] + m[2], b: m[3].trim() };
  const i = s.indexOf(" ");
  return i < 0 ? { a: s, b: "" } : { a: s.slice(0, i), b: s.slice(i + 1).trim() };
}

// MARK: LC cutter table

// The LC Cutter table, deterministic. Rows for second letters the table doesn't list (e.g. "Bl", "Sd")
// use the nearest lower listed letter; this is an approximation of a cataloger's judgment.
const vowelDigit = (c) => ({ b: 2, d: 3, l: 4, m: 4, n: 5, p: 6, r: 7, s: 8, t: 8, u: 9, v: 9, w: 9, x: 9, y: 9,
  a: 2, c: 2, e: 3, f: 3, g: 3, h: 3, i: 3, j: 3, k: 3, o: 5, q: 6, z: 9 })[c];
const sDigit = (c) => (c <= "b" ? 2 : c === "c" ? 2 : c <= "g" ? 4 : c <= "l" ? 5 : c <= "p" ? 6 : c <= "t" ? 7 : c <= "v" ? 8 : 9);
const quDigit = (c) => ({ a: 3, e: 4, i: 5, o: 6, r: 7, t: 8, y: 9 })[c] ?? (c <= "d" ? 3 : c <= "h" ? 4 : c <= "n" ? 5 : c <= "q" ? 6 : c <= "s" ? 7 : c <= "x" ? 8 : 9);
const consonantDigit = (c) => ({ a: 3, e: 4, i: 5, o: 6, r: 7, u: 8, y: 9 })[c] ?? (c <= "d" ? 3 : c <= "h" ? 4 : c <= "n" ? 5 : c <= "q" ? 6 : c <= "t" ? 7 : c <= "x" ? 8 : 9);
const expansionDigit = (c) => (c <= "d" ? 3 : c <= "h" ? 4 : c <= "l" ? 5 : c <= "o" ? 6 : c <= "s" ? 7 : c <= "v" ? 8 : 9);

/** "Buchanan" → "B83", "Smith" → "S65", "Queen" → "Q44", "Adams" → "A33". */
export function cutter(name) {
  const s = stripDiacritics(name).toLowerCase().replace(/[^a-z]/g, "");
  if (!s) return "";
  const first = s[0];
  let digit, next;
  if (s.length === 1) return first.toUpperCase();
  if ("aeiou".includes(first)) { digit = vowelDigit(s[1]); next = 2; }
  else if (first === "s") {
    if (s[1] === "c" && s[2] === "h") { digit = 3; next = 3; } else { digit = sDigit(s[1]); next = 2; }
  } else if (first === "q") {
    if (s[1] === "u") { digit = s[2] ? quDigit(s[2]) : 2; next = 3; } else { digit = 2; next = 1; }
  } else { digit = consonantDigit(s[1]); next = 2; }
  return first.toUpperCase() + digit + (s[next] ? expansionDigit(s[next]) : "");
}

const ARTICLES = ["a", "an", "the", "le", "la", "les", "der", "die", "das", "el", "il", "lo", "gli", "i"];
/** Cutter for a title, skipping an initial article. */
export function titleCutter(title) {
  let t = String(title || "").trim().replace(/^[^\p{L}\p{N}]+/u, "");
  const lower = t.toLowerCase();
  if (/^l['’]/.test(lower)) t = t.slice(2);
  else {
    const w = lower.split(/\s+/)[0];
    if (ARTICLES.includes(w) && t.split(/\s+/).length > 1) t = t.slice(w.length).trim();
  }
  return cutter(t);
}

// MARK: Names

// Inverted topical headings ("Architecture, Modern") look like personal names; these qualifiers mark them.
const QUALIFIERS = new Set(["modern", "medieval", "ancient", "early", "primitive", "gothic", "baroque", "romanesque", "renaissance",
  "classical", "domestic", "industrial", "public", "commercial", "ecclesiastical", "vernacular", "colonial", "postmodern",
  "international", "municipal", "military", "religious", "rural", "urban", "comparative", "prehistoric", "byzantine", "islamic", "oriental"]);
const looksLikeQualifier = (w) => QUALIFIERS.has(w) || (w.length >= 5 && /(ian|ese|ish|ic|al|ern)$/.test(w));
const DATE_RE = /,\s*(?:approximately |active |born |died |b\. |d\. |fl\. )?\d{3,4}\??-?(?:\d{3,4})?\??\.?$/i;

/** Personal-name shape: "Surname, Forename[, dates]", or a heading ending with dates. */
export function isPersonalName(heading) {
  const h = String(heading || "").trim();
  if (!h) return false;
  if (DATE_RE.test(h)) return true;
  const comma = h.indexOf(","), paren = h.indexOf("(");
  if (comma < 0 || (paren >= 0 && paren < comma)) return false;
  if (h.slice(0, comma).trim().split(/\s+/).length > 3) return false;
  const after = fold(h.slice(comma + 1)).split(/[\s,]+/)[0] || "";
  return !!after && !looksLikeQualifier(after);
}

// Words that mark a corporate name when they end it, or come before "of" or a parenthetical qualifier.
const CORPORATE = ["workshop", "associates", "architects", "inc", "museum", "gallery", "galleries", "university", "institute",
  "college", "society", "company", "corporation", "foundation", "league", "library", "partnership", "studio", "studios",
  "department", "council", "commission", "association", "biennale", "firm", "ltd", "academy", "center", "centre"];
export function looksCorporate(heading) {
  const h = fold(heading);
  if (/\((firm|organization|society)\)/.test(h)) return true;
  return CORPORATE.some((w) => new RegExp(`\\b${w}\\.?(\\s*$|\\s+of\\b|\\s*\\()`).test(h));
}

/** One "Heading — relator" line; accepts " — ", " – ", " - " or " | " as the separator. */
export function parseAddedEntry(line) {
  const s = String(line || "").trim();
  if (!s) return null;
  let best = -1, sep = "";
  for (const x of [" — ", " – ", " - ", " | "]) {
    const i = s.indexOf(x);
    if (i > 0 && (best < 0 || i < best)) { best = i; sep = x; }
  }
  if (best < 0) return { heading: s, relator: "" };
  return { heading: s.slice(0, best).trim(), relator: s.slice(best + sep.length).trim() };
}
export const formatAddedEntry = ({ heading, relator }) => (relator ? `${heading} — ${relator}` : heading);
/** Normalizes an added-entries text to one "Heading — relator" per line. */
export const normalizeAddedEntries = (text) => splitLines(text).map(parseAddedEntry).filter((e) => e && e.heading).map(formatAddedEntry).join("\n");
export const addedEntriesOf = (b) => splitLines(b.addedEntries).map(parseAddedEntry).filter((e) => e && e.heading);

// MARK: Building a record

const FORM_SUBDIVISIONS = new Set(["exhibitions", "catalogs", "biography", "pictorial works", "periodicals", "bibliography", "dictionaries",
  "guidebooks", "juvenile literature", "maps", "drawings", "designs and plans", "interviews", "congresses", "exhibitions catalogs",
  "sources", "handbooks, manuals, etc."]);
const isChronological = (s) => /^\d{1,2}(st|nd|rd|th) century/i.test(s) || /^\d{3,4}(-\d{0,4})?$/.test(s) || /^to \d{3,4}$/i.test(s)
  || /^(ca\. )?\d{3,4}-\d{3,4}$/.test(s);
const endPeriod = (s) => (/[-).?!]$/.test(s) ? s : `${s}.`);
const yearOf = (y) => (String(y || "").match(/\d{4}/) || [""])[0];

const field = (tag, ind1, ind2, subfields) => ({ tag, ind1: ind1 || " ", ind2: ind2 || " ", subfields: subfields.filter(([, v]) => v !== "") });
const control = (tag, value) => ({ tag, value });
/** Adds terminal punctuation to the last subfield. */
function finish(subs) {
  if (subs.length) subs[subs.length - 1][1] = endPeriod(subs[subs.length - 1][1]);
  return subs;
}

const pad2 = (n) => String(n).padStart(2, "0");
const stamp = (d) => `${d.getUTCFullYear()}${pad2(d.getUTCMonth() + 1)}${pad2(d.getUTCDate())}${pad2(d.getUTCHours())}${pad2(d.getUTCMinutes())}${pad2(d.getUTCSeconds())}.0`;

/** A MARC record ({ leader, fields }) for one book, following RDA and LC practice. */
export function buildRecord(b, { now = new Date() } = {}) {
  const fields = [];
  const fromLC = String(b.recordSource || "") === "Library of Congress";
  const leader = `00000nam a2200000${fromLC ? " " : "7"}i 4500`;
  fields.push(control("001", String(b.uid || "")));
  fields.push(control("005", stamp(now)));
  const y = yearOf(b.year);
  const yymmdd = stamp(now).slice(2, 8);
  fields.push(control("008", `${yymmdd}${y ? "s" : "n"}${y || "uuuu"}    xx ${"|".repeat(17)}und d`));

  if (b.lccn) fields.push(field("010", " ", " ", [["a", String(b.lccn)]]));
  if (b.isbn) fields.push(field("020", " ", " ", [["a", String(b.isbn)]]));
  const oclc = String(b.oclcNumber || "").replace(/\D/g, "");
  if (oclc) fields.push(field("035", " ", " ", [["a", `(OCoLC)${oclc}`]]));
  fields.push(field("040", " ", " ", [["b", "eng"], ["e", "rda"]]));

  if (b.lcCallNumber) {
    const { a, b: rest } = splitCallNumber(b.lcCallNumber);
    // 050 _0 only for a number the Library of Congress assigned; anything else is _4.
    const local = !!b.callNumberLocal || !/library of congress/i.test(b.callNumberSource || "");
    fields.push(field("050", " ", local ? "4" : "0", [["a", a], ["b", rest]]));
  }

  const main = String(b.authorHeading || "").trim();
  if (main) fields.push(isPersonalName(main) ? field("100", "1", " ", [["a", main]]) : field("110", "2", " ", [["a", main]]));

  const title = String(b.title || "").trim() || "[Untitled]";
  const lt = title.toLowerCase();
  const nonfiling = lt.startsWith("the ") ? "4" : lt.startsWith("an ") ? "3" : lt.startsWith("a ") ? "2" : "0";
  const t = [["a", title]];
  if (b.subtitle) { t[t.length - 1][1] += " :"; t.push(["b", String(b.subtitle).trim()]); }
  if (b.authorsText) { t[t.length - 1][1] += " /"; t.push(["c", String(b.authorsText).trim()]); }
  fields.push(field("245", main ? "1" : "0", nonfiling, finish(t)));

  if (b.edition) fields.push(field("250", " ", " ", [["a", String(b.edition).trim()]]));
  const imprint = [];
  if (b.publicationPlace) imprint.push(["a", String(b.publicationPlace).trim()]);
  if (b.publisher) { if (imprint.length) imprint.at(-1)[1] += " :"; imprint.push(["b", String(b.publisher).trim()]); }
  if (y || b.year) { if (imprint.length) imprint.at(-1)[1] += ","; imprint.push(["c", String(b.year).trim()]); }
  if (imprint.length) fields.push(field("264", " ", "1", finish(imprint)));

  if (b.physicalDescription) fields.push(field("300", " ", " ", [["a", String(b.physicalDescription).trim()]]));
  fields.push(field("336", " ", " ", [["a", "text"], ["b", "txt"], ["2", "rdacontent"]]));
  fields.push(field("337", " ", " ", [["a", "unmediated"], ["b", "n"], ["2", "rdamedia"]]));
  fields.push(field("338", " ", " ", [["a", "volume"], ["b", "nc"], ["2", "rdacarrier"]]));
  for (const n of splitLines(b.catalogNotes)) fields.push(field("500", " ", " ", [["a", n]]));
  if (b.tableOfContents) fields.push(field("505", "0", " ", [["a", String(b.tableOfContents).trim()]]));

  const added = addedEntriesOf(b);
  const corporate = new Set([...added.filter((e) => !isPersonalName(e.heading)).map((e) => fold(e.heading)),
                             ...(main && !isPersonalName(main) ? [fold(main)] : [])]);
  for (const s of splitList(b.subjectsText)) {
    const [head, ...subs] = s.split(" -- ").map((x) => x.trim()).filter(Boolean);
    if (!head) continue;
    const sf = [["a", head], ...subs.map((x) => [FORM_SUBDIVISIONS.has(x.toLowerCase()) ? "v" : isChronological(x) ? "y" : "x", x])];
    if (isPersonalName(head)) fields.push(field("600", "1", "0", finish(sf)));
    else if (corporate.has(fold(head)) || looksCorporate(head)) fields.push(field("610", "2", "0", finish(sf)));
    else fields.push(field("650", " ", "0", finish(sf)));
  }
  for (const g of splitList(b.genresText)) fields.push(field("655", " ", "7", [["a", endPeriod(g)], ["2", "lcgft"]]));
  for (const e of added) {
    const sf = e.relator ? [["a", `${e.heading},`], ["e", e.relator]] : [["a", e.heading]];
    fields.push(isPersonalName(e.heading) ? field("700", "1", " ", finish(sf)) : field("710", "2", " ", finish(sf)));
  }
  if (b.catalogURL) fields.push(field("856", "4", " ", [["u", String(b.catalogURL)]]));
  return { leader, fields };
}

// MARK: ISO 2709

const FT = 0x1e, SF = 0x1f, RT = 0x1d;
const enc = new TextEncoder();
const clean = (s) => String(s).replace(/[\x1d\x1e\x1f]/g, " ");

function fieldBytes(f) {
  const parts = [];
  if (f.value !== undefined) parts.push(enc.encode(clean(f.value)));
  else {
    parts.push(enc.encode(f.ind1 + f.ind2));
    for (const [code, value] of f.subfields) { parts.push(Uint8Array.of(SF), enc.encode(code + clean(value))); }
  }
  parts.push(Uint8Array.of(FT));
  let bytes = concat(parts);
  if (bytes.length > 9999) bytes = Uint8Array.of(...truncateUTF8(bytes.subarray(0, bytes.length - 1), 9998), FT);
  return bytes;
}
function truncateUTF8(bytes, max) {
  let n = Math.min(bytes.length, max);
  while (n > 0 && (bytes[n] & 0xc0) === 0x80) n--;      // don't split a character
  return bytes.subarray(0, n);
}
function concat(parts) {
  const out = new Uint8Array(parts.reduce((a, p) => a + p.length, 0));
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

/** One record as ISO 2709 bytes (UTF-8), with the leader's lengths and base address filled in. */
export function recordToISO2709(rec) {
  const bodies = rec.fields.map(fieldBytes);
  let dir = "", pos = 0;
  rec.fields.forEach((f, i) => { dir += f.tag + String(bodies[i].length).padStart(4, "0") + String(pos).padStart(5, "0"); pos += bodies[i].length; });
  const base = 24 + dir.length + 1;
  const length = base + pos + 1;
  const leader = String(length).padStart(5, "0") + rec.leader.slice(5, 12) + String(base).padStart(5, "0") + rec.leader.slice(17);
  return concat([enc.encode(leader + dir), Uint8Array.of(FT), ...bodies, Uint8Array.of(RT)]);
}
export const toISO2709 = (records) => concat(records.map(recordToISO2709));

/** The leader with lengths computed (for MARCXML and the text display). */
export const finalLeader = (rec) => new TextDecoder().decode(recordToISO2709(rec).subarray(0, 24));

// MARK: MARCXML, MODS, text

const x = (s) => String(s ?? "").replace(/[\x00-\x08\x0b\x0c\x0e-\x1f]/g, " ")
  .replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

export function toMARCXML(records) {
  const out = ['<?xml version="1.0" encoding="UTF-8"?>', '<collection xmlns="http://www.loc.gov/MARC21/slim">'];
  for (const r of records) {
    out.push("  <record>", `    <leader>${x(finalLeader(r))}</leader>`);
    for (const f of r.fields) {
      if (f.value !== undefined) out.push(`    <controlfield tag="${f.tag}">${x(f.value)}</controlfield>`);
      else out.push(`    <datafield tag="${f.tag}" ind1="${x(f.ind1)}" ind2="${x(f.ind2)}">` +
        f.subfields.map(([c, v]) => `<subfield code="${x(c)}">${x(v)}</subfield>`).join("") + "</datafield>");
    }
    out.push("  </record>");
  }
  out.push("</collection>", "");
  return out.join("\n");
}

/** Tagged display: "LDR …", "001 …", "245 00 $a … $b …" with "_" for blank indicators. */
export function marcText(rec) {
  const lines = [`LDR ${finalLeader(rec)}`];
  for (const f of rec.fields) {
    if (f.value !== undefined) lines.push(`${f.tag} ${f.value}`);
    else lines.push(`${f.tag} ${f.ind1.replace(" ", "_")}${f.ind2.replace(" ", "_")} ${f.subfields.map(([c, v]) => `$${c} ${v}`).join(" ")}`);
  }
  return lines.join("\n");
}

const nameXML = (heading, role, primary, indent) => {
  const personal = isPersonalName(heading);
  return `${indent}<name type="${personal ? "personal" : "corporate"}"${primary ? ' usage="primary"' : ""}><namePart>${x(heading)}</namePart>` +
    (role ? `<role><roleTerm type="text" authority="marcrelator">${x(role)}</roleTerm></role>` : "") + "</name>";
};

function modsRecord(b) {
  const i = "    ";
  const out = ['  <mods version="3.7">'];
  const title = String(b.title || "").trim() || "[Untitled]";
  const ns = title.match(/^(The |An |A )(.+)$/);
  out.push(`${i}<titleInfo>${ns ? `<nonSort>${x(ns[1])}</nonSort><title>${x(ns[2])}</title>` : `<title>${x(title)}</title>`}` +
    `${b.subtitle ? `<subTitle>${x(b.subtitle)}</subTitle>` : ""}</titleInfo>`);
  if (b.authorHeading) out.push(nameXML(b.authorHeading, "", true, i));
  for (const e of addedEntriesOf(b)) out.push(nameXML(e.heading, e.relator, false, i));
  out.push(`${i}<typeOfResource>text</typeOfResource>`);
  for (const g of splitList(b.genresText)) out.push(`${i}<genre authority="lcgft">${x(g)}</genre>`);
  const origin = [b.publicationPlace && `<place><placeTerm type="text">${x(b.publicationPlace)}</placeTerm></place>`,
    b.publisher && `<publisher>${x(b.publisher)}</publisher>`, b.year && `<dateIssued>${x(b.year)}</dateIssued>`,
    b.edition && `<edition>${x(b.edition)}</edition>`, "<issuance>monographic</issuance>"].filter(Boolean);
  out.push(`${i}<originInfo>${origin.join("")}</originInfo>`);
  out.push(`${i}<physicalDescription><form authority="marcform">print</form>${b.physicalDescription ? `<extent>${x(b.physicalDescription)}</extent>` : ""}</physicalDescription>`);
  if (b.tableOfContents) out.push(`${i}<tableOfContents>${x(b.tableOfContents)}</tableOfContents>`);
  if (b.authorsText) out.push(`${i}<note type="statement of responsibility">${x(b.authorsText)}</note>`);
  for (const n of splitLines(b.catalogNotes)) out.push(`${i}<note>${x(n)}</note>`);
  for (const s of splitList(b.subjectsText)) {
    const [head, ...subs] = s.split(" -- ").map((p) => p.trim()).filter(Boolean);
    if (!head) continue;
    const first = isPersonalName(head) ? `<name type="personal"><namePart>${x(head)}</namePart></name>`
      : looksCorporate(head) ? `<name type="corporate"><namePart>${x(head)}</namePart></name>` : `<topic>${x(head)}</topic>`;
    const rest = subs.map((p) => (FORM_SUBDIVISIONS.has(p.toLowerCase()) ? `<genre>${x(p)}</genre>` : isChronological(p) ? `<temporal>${x(p)}</temporal>` : `<topic>${x(p)}</topic>`));
    out.push(`${i}<subject authority="lcsh">${first}${rest.join("")}</subject>`);
  }
  if (b.lcCallNumber) out.push(`${i}<classification authority="lcc">${x(normalizeCallNumber(b.lcCallNumber))}</classification>`);
  if (b.isbn) out.push(`${i}<identifier type="isbn">${x(b.isbn)}</identifier>`);
  if (b.lccn) out.push(`${i}<identifier type="lccn">${x(b.lccn)}</identifier>`);
  const oclc = String(b.oclcNumber || "").replace(/\D/g, "");
  if (oclc) out.push(`${i}<identifier type="oclc">${oclc}</identifier>`);
  if (b.catalogURL) out.push(`${i}<location><url>${x(b.catalogURL)}</url></location>`);
  out.push(`${i}<recordInfo><descriptionStandard>rda</descriptionStandard>${b.recordSource ? `<recordOrigin>${x(b.recordSource)}</recordOrigin>` : ""}` +
    `${b.uid ? `<recordIdentifier>${x(b.uid)}</recordIdentifier>` : ""}</recordInfo>`);
  out.push("  </mods>");
  return out.join("\n");
}

export function toMODS(books) {
  return ['<?xml version="1.0" encoding="UTF-8"?>',
    '<modsCollection xmlns="http://www.loc.gov/mods/v3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" ' +
    'xsi:schemaLocation="http://www.loc.gov/mods/v3 http://www.loc.gov/standards/mods/v3/mods-3-7.xsd">',
    ...books.map(modsRecord), "</modsCollection>", ""].join("\n");
}

// MARK: Locally assigned call numbers (pure parts shared with the web companion)

/** Main heading of a subject: text before the first " -- ". */
export const mainHeadingOf = (subject) => String(subject || "").split(" -- ")[0].trim();
const significant = (s) => new Set(fold(s).split(/[^a-z0-9]+/).filter((w) => w.length >= 4));

/** Index of the proposed main subject: the first whose main heading shares a significant word with the title. */
export function proposedSubjectIndex(subjects, title, subtitle) {
  const t = significant(`${title || ""} ${subtitle || ""}`);
  const i = subjects.findIndex((s) => [...significant(mainHeadingOf(s))].some((w) => t.has(w)));
  return i >= 0 ? i : 0;
}

export const isExhibitionCatalog = (b) => /exhibition catalogs/i.test(String(b.genresText || ""))
  || splitList(b.subjectsText).some((s) => s.split(" -- ").slice(1).some((p) => p.trim().toLowerCase() === "exhibitions"));

/** Surname of a main entry: the heading before the first comma. */
export const mainEntrySurname = (heading) => String(heading || "").split(",")[0].trim();

/** Assembles class key + second cutter + year; `formCutter` is from exhibition-catalog precedent, if any. */
export function assembleCallNumber(book, key, mainHeading, formCutter = "") {
  if (!key) return "";
  const main = String(book.authorHeading || "").trim();
  const useMain = main && fold(main) !== fold(mainHeading);
  const workCutter = useMain ? cutter(mainEntrySurname(main)) : titleCutter(book.title);
  let k = key, second = "";
  if (formCutter) second = formCutter;
  else if (keyHasCutter(key)) second = workCutter;
  else if (workCutter) k = `${key}.${workCutter}`;
  return normalizeCallNumber([k, second, yearOf(book.year)].filter(Boolean).join(" "));
}

/** Appends a workmark to the year ("1992a", "1992b", …) until no other book has the same number. */
export function withWorkmark(call, uid, library) {
  const taken = new Set(library.filter((o) => o.uid !== uid && o.lcCallNumber).map((o) => normalizeCallNumber(o.lcCallNumber)));
  const base = normalizeCallNumber(call);
  if (!base || !taken.has(base)) return base;
  for (const letter of "abcdefghijklmnopqrstuvwxyz") {
    const next = /\d{4}$/.test(base) ? base + letter : `${base}${letter}`;
    if (!taken.has(next)) return next;
  }
  return base;
}

/** The books immediately before and after `call` in shelf order (excluding `uid`). */
export function shelfNeighbors(call, uid, library) {
  const key = callSortKey(call);
  const list = library.filter((b) => b.uid !== uid && b.lcCallNumber).sort((a, b) => (callSortKey(a.lcCallNumber) < callSortKey(b.lcCallNumber) ? -1 : 1));
  let before = null, after = null;
  for (const b of list) { if (callSortKey(b.lcCallNumber) <= key) before = b; else { after = b; break; } }
  return { before, after };
}
