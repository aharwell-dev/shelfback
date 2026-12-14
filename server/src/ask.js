// Local ranking for Ask: scores every book against the question with weighted keyword matching and
// subject expansion, so Claude only has to read the most likely hundred books instead of the whole catalog.
import { fold } from "./marc.js";

export const ASK_LIMIT = 100;

const STOP = new Set(("a an and are about any as at be book books by do does for from have i in is it me my of on or " +
  "show that the their them this to what where which who with written find all some any something everything").split(" "));

const stem = (w) => w.length > 4 ? w.replace(/(ings?|ies|es|s|ed|al|ly)$/, "") : w;
const CJK = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\u1100-\u11ff\u3130-\u318f\uac00-\ud7af\uf900-\ufaff]/u;
// Chinese, Japanese and Korean are written without spaces between words, so runs of those
// characters are matched by overlapping pairs ("中国建筑" → 中国, 国建, 建筑).
const cjkPairs = (run) => run.length < 2 ? [run] : Array.from({ length: run.length - 1 }, (_, i) => run.slice(i, i + 2));
export const words = (s) => fold(s).normalize("NFC").replace(/[^\p{L}\p{N}]+/gu, " ").split(" ").filter((w) => w && !STOP.has(w))
  .flatMap((w) => CJK.test(w) ? (w.match(/[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\u1100-\u11ff\u3130-\u318f\uac00-\ud7af\uf900-\ufaff]+|[^\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\u1100-\u11ff\u3130-\u318f\uac00-\ud7af\uf900-\ufaff]+/gu) || [])
    .flatMap((part) => CJK.test(part) ? cjkPairs(Array.from(part).join("")) : [stem(part)]) : [stem(w)]);

// How much a match in each field counts.
const FIELDS = [["title", 3], ["authors", 3], ["subjects", 2.5], ["genres", 1.5], ["publisher", 1], ["call", 1],
                ["address", 1], ["spine", 1], ["notes", 1], ["year", 2]];

function fieldWords(b) {
  return {
    title: words([b.title, b.subtitle, b.titleOriginal].join(" ")),
    authors: words([b.authorsText, b.authorHeading, b.authorsOriginal].join(" ")),
    subjects: words(b.subjectsText),
    genres: words(b.genresText),
    publisher: words([b.publisher, b.edition, b.publicationPlace].join(" ")),
    call: words(String(b.lcCallNumber || "").replace(/([A-Z]+)(\d)/, "$1 $2")),
    address: words(b._address || ""),
    spine: words([b.graphicNotes, b.spineText].join(" ")),
    notes: words(b.notes),
    year: String(b.year || "").match(/\d{4}/g) || [],
  };
}

/** Score of one book for the query words (exact word, or prefix of 4+ letters at a lower weight). */
function scoreBook(q, fw) {
  let s = 0;
  for (const w of q) {
    let best = 0;
    for (const [f, weight] of FIELDS) {
      const list = fw[f];
      if (list.includes(w)) best = Math.max(best, weight);
      else if (w.length >= 4 && list.some((x) => x.length >= 4 && (x.startsWith(w) || w.startsWith(x)))) best = Math.max(best, weight * 0.6);
    }
    s += best;
  }
  return s;
}

const mainHeadings = (b) => String(b.subjectsText || "").split("|").map((x) => fold(x.split(" -- ")[0])).filter(Boolean);

/**
 * The books to send to Claude, in their original (stable) order, at most `limit`. With no more than `limit` books,
 * all of them. Otherwise the best-scoring ones, where books sharing a main subject heading with the strongest
 * keyword matches get credit too ("housing" also brings books under the same headings without the word).
 */
export function rankForAsk(query, books, limit = ASK_LIMIT) {
  if (books.length <= limit) return books.slice();
  const q = [...new Set(words(query))];
  const scored = books.map((b, i) => ({ b, i, s: q.length ? scoreBook(q, fieldWords(b)) : 0 }));
  const top = scored.filter((x) => x.s > 0).sort((a, b) => b.s - a.s || a.i - b.i).slice(0, 10);
  const headings = new Map();
  for (const x of top) for (const h of mainHeadings(x.b)) headings.set(h, (headings.get(h) || 0) + 1);
  for (const x of scored) {
    const shared = mainHeadings(x.b).reduce((n, h) => n + (headings.get(h) || 0), 0);
    x.s += Math.min(shared, 3) * 0.5;
  }
  const chosen = scored.slice().sort((a, b) => b.s - a.s || a.i - b.i).slice(0, limit);
  return chosen.sort((a, b) => a.i - b.i).map((x) => x.b);
}
