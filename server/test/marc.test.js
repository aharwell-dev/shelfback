import { test } from "node:test";
import assert from "node:assert/strict";
import { XMLValidator, XMLParser } from "fast-xml-parser";
import { cutter, titleCutter, classKey, secondCutter, splitCallNumber, buildRecord, toISO2709, toMARCXML, toMODS, marcText,
         parseAddedEntry, normalizeAddedEntries, isPersonalName, assembleCallNumber, withWorkmark, proposedSubjectIndex,
         shelfNeighbors, callSortKey, nextLocalNumber, isLocalSeries } from "../src/marc.js";

test("LC cutter table", () => {
  const cases = { Buchanan: "B83", Piano: "P53", Smith: "S65", Queen: "Q44", Adams: "A33", Vision: "V57" };
  for (const [name, want] of Object.entries(cases)) assert.equal(cutter(name), want, name);
  assert.equal(cutter("Schmidt"), "S36");
  assert.equal(cutter("Ångström"), "A54");
  assert.equal(titleCutter("The Vision of the city"), "V57");
  assert.equal(titleCutter("L'architettura"), titleCutter("architettura"));
});

test("call number pieces", () => {
  assert.equal(classKey("NA1123 .P47 A4 1989"), "NA1123.P47");
  assert.equal(classKey("NA680 1990"), "NA680");
  assert.equal(secondCutter("NA1123.P47 A4 1989"), "A4");
  assert.equal(secondCutter("NA680.F72 2005"), "");
  assert.deepEqual(splitCallNumber("NA1123.P47 A4 1992"), { a: "NA1123.P47", b: "A4 1992" });
  assert.deepEqual(splitCallNumber("NA680 1990"), { a: "NA680", b: "1990" });
});

test("added entries and names", () => {
  assert.deepEqual(parseAddedEntry("Byard, Paul Spencer - author of introduction"), { heading: "Byard, Paul Spencer", relator: "author of introduction" });
  assert.deepEqual(parseAddedEntry("Architectural League of New York"), { heading: "Architectural League of New York", relator: "" });
  assert.equal(normalizeAddedEntries("A, B | editor\n\nC – host institution"), "A, B — editor\nC — host institution");
  assert.ok(isPersonalName("Piano, Renzo"));
  assert.ok(isPersonalName("Piano, Renzo, 1937-"));
  assert.ok(!isPersonalName("Architecture, Modern"));
  assert.ok(!isPersonalName("Renzo Piano Building Workshop"));
});

test("assembling a local call number", () => {
  const book = { uid: "x", title: "Renzo Piano Building Workshop", year: "1992", authorHeading: "" };
  assert.equal(assembleCallNumber(book, "NA1123.P47", "Piano, Renzo", "A4"), "NA1123.P47 A4 1992");
  assert.equal(assembleCallNumber(book, "NA1123.P47", "Piano, Renzo", ""), "NA1123.P47 R46 1992");
  assert.equal(assembleCallNumber({ ...book, authorHeading: "Buchanan, Peter" }, "NA680", "Architecture, Modern"), "NA680.B83 1992");
  const library = [{ uid: "a", lcCallNumber: "NA1123.P47 A4 1992" }, { uid: "b", lcCallNumber: "NA1123.P47 A4 1992a" }];
  assert.equal(withWorkmark("NA1123.P47 A4 1992", "x", library), "NA1123.P47 A4 1992b");
  assert.equal(withWorkmark("NA1123.P47 A4 1992", "a", library), "NA1123.P47 A4 1992");
  assert.equal(proposedSubjectIndex(["Architecture, Modern -- 20th century", "Piano, Renzo -- Exhibitions"], "Renzo Piano Building Workshop", ""), 1);
  const n = shelfNeighbors("NA1123.P47 A4 1992", "x", [{ uid: "c", lcCallNumber: "NA2500 .B8 1980" }, ...library]);
  assert.equal(n.before.uid, "a"); assert.equal(n.after.uid, "b");
});

// MARK: MARC writer

const sample = {
  uid: "6F1C2A0E-0000-4000-8000-000000000001",
  title: "Renzo Piano Building Workshop", subtitle: "selected projects",
  authorsText: "introduction: Paul S. Byard ; essay: Peter Buchanan", authorHeading: "",
  publisher: "The Architectural League of New York", publicationPlace: "New York, NY", year: "1992",
  subjectsText: "Piano, Renzo -- Exhibitions|Renzo Piano Building Workshop -- Exhibitions|Architecture, Modern -- 20th century -- Exhibitions",
  genresText: "Exhibition catalogs",
  addedEntries: "Buchanan, Peter, 1942- — author of introduction\nByard, Paul Spencer — author of introduction\nArchitectural League of New York — issuing body",
  catalogNotes: "Catalog of an exhibition held at the Istituto italiano di cultura, New York.\nIncludes texts by Peter Buchanan and Paul Spencer Byard.",
  physicalDescription: "24 pages : illustrations ; 38 cm",
  callNumberLocal: true, lcCallNumber: "NA1123.P47 A4 1992", callNumberSource: "Assigned locally",
};
const now = new Date(Date.UTC(2026, 11, 11, 9, 5, 7));

/** A small ISO 2709 reader that checks every length and offset. */
function readISO2709(bytes) {
  const records = [];
  let off = 0;
  const dec = new TextDecoder("utf-8", { fatal: true });
  while (off < bytes.length) {
    const leader = dec.decode(bytes.subarray(off, off + 24));
    const length = Number(leader.slice(0, 5)), base = Number(leader.slice(12, 17));
    assert.equal(leader[9], "a", "UTF-8 flag");
    const rec = bytes.subarray(off, off + length);
    assert.equal(rec.length, length, "record length");
    assert.equal(rec[length - 1], 0x1d, "record terminator");
    assert.equal(rec[base - 1], 0x1e, "directory terminator at base address - 1");
    const dir = dec.decode(rec.subarray(24, base - 1));
    assert.equal(dir.length % 12, 0, "directory entries are 12 bytes");
    const fields = [];
    let expectedStart = 0;
    for (let i = 0; i < dir.length; i += 12) {
      const tag = dir.slice(i, i + 3), len = Number(dir.slice(i + 3, i + 7)), start = Number(dir.slice(i + 7, i + 12));
      assert.equal(start, expectedStart, `start of ${tag}`);
      expectedStart += len;
      const data = rec.subarray(base + start, base + start + len);
      assert.equal(data[len - 1], 0x1e, `field terminator of ${tag}`);
      const text = dec.decode(data.subarray(0, len - 1));
      if (tag < "010") fields.push({ tag, value: text });
      else fields.push({ tag, ind: text.slice(0, 2), subfields: text.slice(3).split("\x1f").map((s) => [s[0], s.slice(1)]) });
    }
    assert.equal(base + expectedStart + 1, length, "fields fill the record");
    records.push({ leader, fields });
    off += length;
  }
  return records;
}

test("MARC record for an exhibition catalog", () => {
  const rec = buildRecord(sample, { now });
  const text = marcText(rec);
  const line = (tag) => text.split("\n").filter((l) => l.startsWith(tag + " "));
  assert.match(line("LDR")[0], /^LDR \d{5}nam a22\d{5}7i 4500$/);
  assert.equal(line("005")[0], "005 20261211090507.0");
  const f008 = rec.fields.find((f) => f.tag === "008").value;
  assert.equal(f008.length, 40);
  assert.equal(f008, `261211s1992    xx ${"|".repeat(17)}und d`);
  assert.deepEqual(line("050"), ["050 _4 $a NA1123.P47 $b A4 1992"]);
  assert.equal(line("100").length + line("110").length, 0);
  assert.deepEqual(line("245"), ["245 00 $a Renzo Piano Building Workshop : $b selected projects / $c introduction: Paul S. Byard ; essay: Peter Buchanan."]);
  assert.deepEqual(line("264"), ["264 _1 $a New York, NY : $b The Architectural League of New York, $c 1992."]);
  assert.deepEqual(line("300"), ["300 __ $a 24 pages : illustrations ; 38 cm"]);
  assert.equal(line("500").length, 2);
  assert.deepEqual(line("600"), ["600 10 $a Piano, Renzo $v Exhibitions."]);
  assert.deepEqual(line("610"), ["610 20 $a Renzo Piano Building Workshop $v Exhibitions."]);
  assert.deepEqual(line("650"), ["650 _0 $a Architecture, Modern $y 20th century $v Exhibitions."]);
  assert.deepEqual(line("655"), ["655 _7 $a Exhibition catalogs. $2 lcgft"]);
  assert.deepEqual(line("700"), ["700 1_ $a Buchanan, Peter, 1942-, $e author of introduction.", "700 1_ $a Byard, Paul Spencer, $e author of introduction."]);
  assert.deepEqual(line("710"), ["710 2_ $a Architectural League of New York, $e issuing body."]);
  assert.deepEqual(rec.fields.map((f) => f.tag), [...rec.fields.map((f) => f.tag)].sort());
});

test("ISO 2709 output parses, with byte lengths for UTF-8", () => {
  const accented = { ...sample, uid: "two", title: "Città e architettura", authorHeading: "Gregotti, Vittorio, 1927-2020",
    addedEntries: "Müller-Šćepanović, Zoë — photographer", publicationPlace: "Milano", publisher: "Electa", year: "1991",
    recordSource: "Library of Congress", callNumberLocal: false, callNumberSource: "Library of Congress", lcCallNumber: "NA1118 .G74 1991", oclcNumber: "ocm12345678" };
  const bytes = toISO2709([buildRecord(sample, { now }), buildRecord(accented, { now })]);
  const [a, b] = readISO2709(bytes);
  assert.equal(a.fields.find((f) => f.tag === "001").value, sample.uid);
  assert.ok(a.fields.find((f) => f.tag === "500").subfields[0][1].includes("Istituto italiano di cultura"));
  assert.equal(b.leader[17], " ", "LC record: full encoding level");
  assert.equal(b.fields.find((f) => f.tag === "100").subfields[0][1], "Gregotti, Vittorio, 1927-2020");
  assert.equal(b.fields.find((f) => f.tag === "245").ind, "10");
  assert.equal(b.fields.find((f) => f.tag === "245").subfields[0][1].startsWith("Città"), true);
  assert.equal(b.fields.find((f) => f.tag === "700").subfields[0][1], "Müller-Šćepanović, Zoë,");
  assert.deepEqual(b.fields.find((f) => f.tag === "035").subfields, [["a", "(OCoLC)12345678"]]);
  assert.deepEqual(b.fields.find((f) => f.tag === "050"), { tag: "050", ind: " 0", subfields: [["a", "NA1118.G74"], ["b", "1991"]] });
});

test("MARCXML and MODS are well-formed", () => {
  const nasty = { ...sample, title: "A <b>&</b> \"quoted\" title", uid: "3" };
  const xml = toMARCXML([buildRecord(sample, { now }), buildRecord(nasty, { now })]);
  assert.equal(XMLValidator.validate(xml), true);
  const doc = new XMLParser({ ignoreAttributes: false }).parse(xml);
  assert.equal(doc.collection.record.length, 2);
  assert.match(doc.collection.record[0].leader, /^\d{5}nam a22\d{5}7i 4500$/);
  const mods = toMODS([sample, nasty]);
  assert.equal(XMLValidator.validate(mods), true);
  const m = new XMLParser({ ignoreAttributes: false }).parse(mods).modsCollection.mods;
  assert.equal(m.length, 2);
  assert.ok(mods.includes("<nonSort>A </nonSort><title>&lt;b&gt;&amp;&lt;/b&gt; &quot;quoted&quot; title</title>"));
  assert.equal(m[0].genre["#text"], "Exhibition catalogs");
  assert.equal(m[0].classification["#text"], "NA1123.P47 A4 1992");
});

test("an unpublished binder: production statement, mixed materials, local series, devised title", () => {
  const binder = { uid: "u1", title: "Design development drawings", titleDevised: true, authorsText: "Yale Urban Design Workshop",
    publicationPlace: "New Haven, Connecticut", year: "2022", physicalDescription: "1 binder (86 leaves) : illustrations ; 30 cm",
    lcCallNumber: "local 3", callNumberLocal: true, recordSource: "From the item", unpublished: true, unpublishedFormRaw: "papers" };
  const rec = buildRecord(binder, { now });
  const text = marcText(rec);
  const line = (tag) => text.split("\n").filter((l) => l.startsWith(tag + " "));
  assert.match(line("LDR")[0], /^LDR \d{5}npc a22\d{5}7i 4500$/);
  assert.deepEqual(line("099"), ["099 __ $a LOCAL 3"]);
  assert.equal(line("050").length, 0);
  assert.deepEqual(line("264"), ["264 _0 $a New Haven, Connecticut, $c 2022."]);
  assert.deepEqual(line("500"), ["500 __ $a Title devised by cataloger."]);
  assert.deepEqual(rec.fields.map((f) => f.tag), [...rec.fields.map((f) => f.tag)].sort());

  assert.match(marcText(buildRecord({ ...binder, unpublishedFormRaw: "manuscript" }, { now })), /^LDR \d{5}ntm /);
  assert.match(marcText(buildRecord({ ...binder, unpublishedFormRaw: "printed" }, { now })), /^LDR \d{5}nam /);
  assert.match(marcText(buildRecord({ ...binder, unpublished: false }, { now })), /264 _1 /);

  const mods = toMODS([binder]);
  assert.equal(XMLValidator.validate(mods), true);
  const m = new XMLParser({ ignoreAttributes: false }).parse(mods).modsCollection.mods;
  assert.equal(m.typeOfResource["#text"], "mixed material");
  assert.equal(m.originInfo["@_eventType"], "production");
  assert.equal(m.originInfo.dateCreated, 2022);
  assert.equal(m.location.shelfLocator, "LOCAL 3");
  assert.equal(m.classification, undefined);
});

test("the local series shelves after every LC class, in number order", () => {
  assert.ok(isLocalSeries("LOCAL 12") && isLocalSeries(" local 2") && !isLocalSeries("LC5215.P5") && !isLocalSeries("LOCALE"));
  const calls = ["LOCAL 10", "ZA3075.R6 2001", "LOCAL 2", "", "NA2500.A1 1990"];
  assert.deepEqual([...calls].sort((a, b) => (callSortKey(a) < callSortKey(b) ? -1 : 1)), ["NA2500.A1 1990", "ZA3075.R6 2001", "LOCAL 2", "LOCAL 10", ""]);
  assert.equal(nextLocalNumber([{ lcCallNumber: "LOCAL 2" }, { lcCallNumber: "LOCAL 10" }, { lcCallNumber: "NA2500" }]), "LOCAL 11");
  assert.equal(nextLocalNumber([]), "LOCAL 1");
});
