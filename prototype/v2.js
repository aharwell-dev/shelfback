/* Shelfback prototype v2 — screens matching the current app.
   Loaded after the original script; redefines a few functions and adds new screens. */

(function addStyles(){
  const css = `
  .sw::before,.sw::after{display:none}
  .sw{background-blend-mode:normal}
  .sw .vt span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .lccard{display:grid;grid-template-columns:auto 1fr;gap:6px 16px;align-items:start}
  .lcstack{font:700 17px/1.18 var(--mono);color:var(--signal);min-width:66px}
  .entry{font-size:14px;line-height:1.4}
  .entry b{font-weight:600}
  .subj{display:flex;gap:6px;align-items:baseline;padding:5px 0;cursor:pointer;font-size:14px}
  .subj i{font:500 11px var(--mono);color:var(--muted);font-style:normal;width:18px}
  .subj span{color:var(--signal);flex:1}
  .subj em{color:var(--muted);font-style:normal;font-size:11px}
  .btnrow{display:flex;gap:10px}
  .btnrow .btn{flex:1}
  .chip2{display:inline-flex;align-items:center;gap:6px;font:700 11px var(--mono)}
  .live{display:inline-flex;align-items:center;gap:6px;font:700 11px var(--mono);color:#34c759}
  .live i{width:8px;height:8px;border-radius:50%;background:#34c759;animation:blink 1s infinite}
  @keyframes blink{50%{opacity:.35}}
  .qcard{display:flex;gap:12px;background:var(--panel);border-radius:14px;padding:12px;margin-bottom:10px}
  .qcard.ready{background:var(--signal-soft);outline:1px solid rgba(255,90,31,.6)}
  .qthumb{width:64px;height:48px;border-radius:8px;overflow:hidden;flex:none;position:relative;background:#2a1f16}
  .pb{height:6px;border-radius:3px;background:var(--raised);overflow:hidden}
  .pb i{display:block;height:100%;background:var(--signal);border-radius:3px}
  .smallbtn{font:700 13px var(--sans);padding:6px 14px;border-radius:20px;border:0;background:var(--raised);color:var(--ink)}
  .smallbtn.f{background:var(--signal);color:#000}
  .steps{background:var(--panel);border-radius:14px;padding:2px 14px}
  .step2{display:flex;align-items:center;gap:12px;padding:10px 0;font-size:15px}
  .step2+.step2{border-top:1px solid var(--line)}
  .step2 .ic{width:22px;text-align:center}
  .step2 small{margin-left:auto;font:500 11px var(--mono);color:var(--muted)}
  .tile{background:var(--panel);border-radius:12px;padding:12px;margin-bottom:10px}
  .tline{display:flex;gap:6px;align-items:center;font-size:12.5px;margin-top:4px}
  .tline::before{content:"";width:3px;height:12px;background:var(--signal);flex:none}
  .log{background:rgba(28,28,32,.6);border-radius:12px;padding:12px;font-size:12px}
  .log div{display:flex;gap:10px;margin-top:5px}
  .log b{font:500 10px var(--mono);color:var(--muted);width:34px;flex:none}
  .frameimg{position:relative;overflow:hidden;border-radius:6px}
  .handle{position:absolute;background:var(--signal);border-radius:6px;box-shadow:0 0 0 1px rgba(0,0,0,.4)}
  .hatch{position:absolute;inset:0;background:repeating-linear-gradient(45deg,rgba(255,255,255,.07) 0 1px,transparent 1px 10px);display:grid;place-items:center}
  .hatch span{font:700 11px var(--mono);color:var(--muted);background:rgba(14,14,16,.7);padding:4px 10px;border-radius:20px}
  .seg3{display:flex;background:var(--panel);border-radius:9px;padding:2px;gap:2px;margin:0 16px 14px}
  .seg3 button{flex:1;background:none;border:0;color:var(--ink);font:500 13px var(--sans);padding:7px;border-radius:7px}
  .seg3 button.on{background:var(--raised);font-weight:700}
  .reason{font-size:12px;color:var(--muted);margin:-4px 0 0;padding:0 14px 10px}
  .hitwrap{background:var(--panel);border-radius:14px;margin-bottom:9px}
  .hitwrap .row{margin-bottom:0;background:none}
  body.capture{background:transparent!important;padding:0;display:block}
  body.capture .caption{display:none}
  body.capture .phone{box-shadow:0 0 0 11px #111,0 0 0 13px #3a3a3e;margin:16px}
  `;
  const el = document.createElement("style"); el.textContent = css; document.head.appendChild(el);
  if (location.search.includes("capture")) document.body.classList.add("capture");
})();

/* ---------- Data: normalize to the app's LC conventions ---------- */
const lifeDates = {"Jane Jacobs":"1916-2006","Kevin Lynch":"1918-1984","Robert Venturi":"1925-2018","Christopher Alexander":"1936-2022",
  "Rem Koolhaas":"1944-","Colin Rowe":"1920-1999","Aldo Rossi":"1931-1997","Le Corbusier":"1887-1965","Italo Calvino":"1923-1985",
  "Robert A. Caro":"1935-","John Berger":"1926-2017","Gaston Bachelard":"1884-1962","Jan Gehl":"1936-","Kenneth T. Jackson":"1939-",
  "Richard Rothstein":"1941-","Herman Melville":"1819-1891","Vitruvius":""};
const places = {"Random House":"New York","MIT Press":"Cambridge, Mass.","Museum of Modern Art":"New York","Oxford University Press":"New York",
  "Monacelli Press":"New York","Dover":"New York","Harcourt":"New York","Knopf":"New York","Penguin":"London","Beacon Press":"Boston",
  "Island Press":"Washington, DC","Liveright":"New York","Penguin Classics":"New York","Wiley":"Chichester","University of Pennsylvania Press":"Philadelphia",
  "Yale University Press":"New Haven","Princeton Architectural Press":"New York","Rizzoli":"New York","Phaidon":"London"};
const editions = {"The Death and Life of Great American Cities":"1st ed.","Learning from Las Vegas":"Rev. ed.","Moby-Dick":"Penguin Classics ed.",
  "The Poetics of Space":"Beacon Press ed.","Towards a New Architecture":"Dover ed."};
function normCall(c){
  return c.toUpperCase().trim().replace(/^([A-Z]+\d+(?:\.\d+)?)\s*\.?\s*([A-Z]\d)/,"$1.$2").replace(/\s\.([A-Z]\d)/g," $1");
}
function heading(name){
  if (name==="Le Corbusier"||name==="Vitruvius") return name + (lifeDates[name]?`, ${lifeDates[name]}`:"");
  const parts = name.replace(/\s*\(ed\.\)/,"").split(" "); const last = parts.pop();
  const d = lifeDates[name];
  return `${last}, ${parts.join(" ")}${d?`, ${d}`:""}`;
}
function shortTitle(t){
  let s = t || "Unidentified"; const c = s.search(/[:;]/); if (c>0) s = s.slice(0,c);
  for (const a of ["The ","A ","An "]) if (s.startsWith(a) && s.length > a.length+3) s = s.slice(a.length);
  return s.trim();
}
const surname = a => (a||"").split(",")[0].replace(/\s*\(ed\.\)/,"").split(" ").pop();
let vseed = 3; const vr = () => (vseed = (vseed*16807)%2147483647)/2147483647;
books.forEach(b => {
  b.call = normCall(b.call);
  b.subjects = b.subjects.map(x => x.replace(/\s+—\s+/g," -- "));
  if (b.subjects.length===1 && b.subjects[0]==="Architecture") b.subjects = [pick(["Architecture -- United States","Architecture, Domestic","City planning","Housing -- United States","Historic preservation","Urban design"])];
  b.head = heading(b.authors.split(",")[0]);
  b.place = places[b.publisher] || "";
  b.edition = editions[b.title] || "";
  b.source = b.featured ? "Library of Congress" : (vr()<0.82 ? "Library of Congress" : (vr()<0.6 ? "WorldCat" : "Proposed (LC-style)"));
  b.verified = b.case==="A" && b.shelf===1 && b.pos<=3;
});
newShelfBooks.forEach(b => { if (b.call) b.call = normCall(b.call); });
// One shelf holds records rather than books.
const nonBook = {"C-4":"Records"};

/* ---------- Spines with titles, reading top to bottom ---------- */
spine = function(b, w, h, title=true, extra=""){
  const natural = Math.min(w*0.5, 13, h*0.1);
  const fs = natural >= 3 ? natural : Math.min(3, w*0.9);
  const ink = inkFor(b);
  const showTitle = title && b.title !== undefined && fs >= 2.5;
  const showAuthor = showTitle && h >= 70 && natural >= 5 && b.authors;
  const label = showTitle ? `<span class="vt" style="font-size:${fs}px;color:${ink};padding:${Math.max(h*0.05,2)}px 0"><span>${esc(shortTitle(b.title))}</span>${showAuthor?`<span style="font-size:${fs*0.8}px;font-weight:500;opacity:.9">${esc(surname(b.authors))}</span>`:""}</span>` : "";
  return `<div class="sw ${extra}" data-id="${b.id??""}" style="width:${w}px;height:${h}px;background:linear-gradient(90deg,rgba(255,255,255,.10),transparent 45%,rgba(0,0,0,.18)),${b.color}">${label}</div>`;
};
function inkFor(b){
  if (!b.accent) return lum(b.color||"#888888") > .6 ? "#111" : "#fff";
  return Math.abs(lum(b.accent) - lum(b.color)) > .35 ? b.accent : (lum(b.color) > .6 ? "#111" : "#fff");
}

/* ---------- Book record: LC catalog card ---------- */
function labelLines(c){
  const m = c.match(/^([A-Z]+)(\d+(?:\.\d+)?)(\.[A-Z]\d+)?\s*(.*)$/); if (!m) return [c];
  return [m[1], m[2], m[3]||"", ...m[4].split(" ")].filter(Boolean);
}
detailView = function(){
  const b = books.find(x=>x.id===S.detail);
  const titleStmt = `${esc(b.title)} / ${esc(b.authors)}.`;
  const imprint = [b.edition, [b.place && `${b.place} :`, b.publisher].filter(Boolean).join(" ") + `, ${b.year}.`].filter(Boolean).join(" — ");
  return `
  <div class="navbar"><button class="link" data-back>‹ Catalog</button><span></span><button class="link">Edit</button></div>
  <div class="pad">
    <div style="display:flex;gap:18px;align-items:flex-start;margin:6px 0 18px">
      ${spine(b,46,196)}
      <div style="flex:1">
        <div class="display" style="font-size:29px;line-height:1.05">${esc(b.title)}</div>
        <div class="muted" style="font-size:17px;margin:8px 0 6px">${esc(b.authors)}</div>
        ${b.verified?`<div class="chip2" style="color:#34c759;margin-bottom:8px">✔ CONFIRMED</div>`:'<div style="height:8px"></div>'}
        ${badge(addr(b),true)}
        <div class="muted" style="font-size:12.5px;margin-top:8px;line-height:1.35">${esc(describe(b))}</div>
      </div>
    </div>
    <div class="btnrow"><button class="btn" data-find="${b.id}">${icons.scope} Show on shelf</button><button class="btn ghost" data-reviewmode="${b.case}-${b.shelf}">✓ Review shelf</button></div>
    <div class="card" style="margin-top:22px">
      <div style="display:flex;justify-content:space-between;margin-bottom:12px"><span class="label">Catalog record</span><span class="dot"><i></i>LC record</span></div>
      <div class="lccard">
        <div class="lcstack">${labelLines(b.call).map(l=>`<div>${esc(l)}</div>`).join("")}</div>
        <div class="entry"><b>${esc(b.head)}</b><br>${titleStmt}<br>${esc(imprint)}</div>
      </div>
      <div class="muted" style="font-size:12px;margin:12px 0 10px">Call number: ${esc(b.source)}</div>
      <div style="height:1px;background:var(--line);margin-bottom:12px"></div>
      <dl class="kv"><dt>ISBN</dt><dd class="mono" style="font-size:13px">${b.isbn||"—"}</dd><dt>LCCN</dt><dd class="mono" style="font-size:13px">${b.lccn||"—"}</dd><dt>SOURCES</dt><dd>Library of Congress + Google Books</dd></dl>
      <div class="label" style="margin:16px 0 4px">Subjects</div>
      ${b.subjects.map((x,i)=>`<div class="subj" data-subject="${esc(x)}"><i>${i+1}.</i><span>${esc(x)}</span><em>›</em></div>`).join("")}
    </div>
    <div class="btnrow" style="margin:18px 0 10px"><button class="btn ghost">↻ Look up again</button><button class="btn ghost">◍ Research online</button></div>
    <button class="btn ghost" style="color:#ff6b5e;margin-bottom:30px">Delete from catalog</button>
  </div>`;
};
books.forEach((b,i) => { if (b.featured) { b.isbn = ["9780679741954","9780262620017","9780262720069","9780870702822","9780195019193"][i%5]; b.lccn = ["61006240","60007362","77012411","66027600","74022874"][i%5]; } });

/* ---------- Finder plan: titles on every spine, non-book shelves ---------- */
planView = function(t){
  const z = S.zoom, shelfH = 74*z, caseW = 260*z;
  return `<div class="plan" id="plan" style="gap:${26*z}px">${cases.map(c=>{
    const shelfBooks = s => books.filter(b=>b.case===c.code&&b.shelf===s).sort((a,b)=>a.pos-b.pos);
    const fullest = Math.max(...Array.from({length:c.shelves},(_,i)=>shelfBooks(i+1).reduce((a,b)=>a+b.w,0)),1);
    const k = (caseW-4)/fullest;
    const hot = t && t.case===c.code, dim = t && !hot;
    return `<div class="case ${hot?"hot":""} ${dim?"dim":""}" id="case-${c.code}">
      <h3><span class="code display" style="font-size:${34*Math.min(z,1.4)}px">${c.code}</span><div><small>${esc(c.name)}</small><em>${esc(c.room)}</em></div><span class="muted" style="font-size:12px;margin-left:4px">⤢</span></h3>
      <div class="carcass ${t?"dimbooks":""}" style="width:${caseW+16}px;outline-width:${6*z}px">
      ${Array.from({length:c.shelves},(_,i)=>{const s=i+1, list=shelfBooks(s), isHot=t&&hot&&t.shelf===s, nb=nonBook[`${c.code}-${s}`];
        return `<div class="shelf ${isHot?"hot":""}" style="height:${shelfH}px;margin-bottom:${13*z}px">
          <span class="num">${s}</span>
          ${nb?`<div class="hatch"><span>${nb.toUpperCase()}</span></div>`:(list.length?"":`<div class="empty">shelf ${s} · not scanned</div>`)}
          ${list.map(b=>{const hit=t&&b.id===t.id; const w=Math.max(b.w*k,2), h=shelfH*(0.62+0.36*b.h);
            return `<div style="position:relative;display:flex;align-items:flex-end;${hit?"z-index:4":""}">${spine(b,w,h,true,hit?"hit":"")}${hit?`<div class="ring"></div><div class="flag" style="bottom:${h+6}px"><b>${addr(b)}</b><i></i><u></u></div>`:""}</div>`}).join("")}
        </div>`}).join("")}
      </div></div>`}).join("")}</div>`;
};

/* ---------- New screens ---------- */
const SP = {};   // special-screen state

function navbar(left, title, right=""){
  return `<div class="navbar"><span class="link" data-close>${left}</span><span class="t">${title}</span><span class="link">${right}</span></div>`;
}

function askView(){
  const q = SP.ask || "books about public housing and how American cities were segregated";
  const picks = [
    ["The Color of Law","Shows how federal, state and local housing policy created and enforced residential segregation."],
    ["Housing Without Houses","Edited volume on the history of public housing programs in the United States."],
    ["Crabgrass Frontier","History of American suburbanization, including redlining and FHA lending."],
    ["Public Housing in America","Survey of public housing design and policy; subject heading Public housing -- United States."],
    ["The Death and Life of Great American Cities","Critiques urban renewal and the public housing projects of the 1950s."],
    ["The Two-Family House","Covers the two-family house as an affordable housing type in American cities."],
    ["Shelter and Society","Social history of housing; related subject Housing policy."],
  ];
  const hits = picks.map(([t,r])=>({b:books.find(x=>x.title===t),r})).filter(h=>h.b);
  return `
  <div class="navtitle">Catalog</div>
  <div class="search">${icons.search}<input value="${esc(q)}"></div>
  <div class="seg3"><button>Keyword</button><button class="on">✦ Ask</button></div>
  <div class="pad">
    <div style="display:flex;gap:8px;align-items:center;margin-bottom:4px"><span style="color:var(--signal)">✦</span><b style="font-size:14px">Books on public housing and residential segregation in the US</b></div>
    <div class="mono muted" style="font-size:11px;margin-bottom:12px">${hits.length} matches</div>
    ${hits.map(h=>`<div class="hitwrap"><div class="row">${spine(h.b,18,64)}<div class="meta"><div class="ti">${esc(h.b.title)}</div><div class="au">${esc(h.b.authors)}</div><div class="cn">${esc(h.b.call)}</div></div>${badge(addr(h.b))}</div><p class="reason">${esc(h.r)}</p></div>`).join("")}
  </div>`;
}

function subjectView(){
  const heading = SP.subject || "City planning";
  const list = books.filter(b=>b.subjects.some(s=>s.toLowerCase()===heading.toLowerCase()));
  const related = books.filter(b=>!list.includes(b) && b.subjects.some(s=>s.split(" -- ")[0].toLowerCase()===heading.split(" -- ")[0].toLowerCase()));
  return `${navbar("‹ Back", esc(heading))}
  <div class="pad">
    <div class="label" style="margin:8px 0 10px">${list.length} books</div>
    ${list.map(b=>`<div class="row">${spine(b,18,64)}<div class="meta"><div class="ti">${esc(b.title)}</div><div class="au">${esc(b.authors)}</div><div class="cn">${esc(b.call)}</div></div>${badge(addr(b))}</div>`).join("")}
    ${related.length?`<div class="label" style="margin:16px 0 10px">Also under “${esc(heading.split(" -- ")[0])}”</div>${related.slice(0,6).map(b=>`<div class="row">${spine(b,18,64)}<div class="meta"><div class="ti">${esc(b.title)}</div><div class="au">${esc(b.subjects.find(s=>s.startsWith(heading.split(" -- ")[0])))}</div></div>${badge(addr(b))}</div>`).join("")}`:""}
  </div>`;
}

function bookcaseView(){
  const c = caseOf(SP.bookcase || "A");
  const width = 330, shelfH = 150;
  const shelves = Array.from({length:c.shelves},(_,i)=>{
    const s=i+1, list=books.filter(b=>b.case===c.code&&b.shelf===s).sort((a,b)=>a.pos-b.pos);
    const tot = list.reduce((a,b)=>a+b.w,0)||1, k=(width-4)/Math.max(tot,1), tallest=1;
    const nb = nonBook[`${c.code}-${s}`];
    return `<div style="margin-bottom:16px">
      <div style="display:flex;align-items:center;gap:8px;margin-bottom:4px"><span class="mono muted" style="font:900 10px var(--mono)">SHELF ${s}</span>
      ${list.length?`<span class="mono muted" style="font-size:10px">${list.length} books · ${list.filter(b=>b.verified).length} confirmed</span>`:""}<span style="margin-left:auto" class="muted">⋯</span></div>
      <div style="position:relative;height:${shelfH}px;background:rgba(0,0,0,.45);display:flex;align-items:flex-end">
        ${nb?`<div class="hatch"><span>${nb.toUpperCase()}</span></div>`:""}
        ${list.map(b=>spine(b, Math.max(b.w*Math.min(k,2.2),3), shelfH*(0.68+0.3*b.h))).join("")}
        <div style="position:absolute;left:-10px;right:-10px;bottom:-6px;height:6px;background:var(--wood)"></div>
      </div></div>`;
  }).join("");
  return `${navbar("", `${c.code} · ${esc(c.name)}`, "Done")}
    <div style="padding:14px 12px 20px 22px"><div style="background:rgba(59,51,43,.55);outline:8px solid var(--wood);padding:10px">${shelves}</div></div>
    <div style="position:sticky;bottom:0;display:flex;justify-content:space-between;align-items:center;padding:10px 22px;background:rgba(20,20,22,.92);border-top:1px solid var(--line)">
      <span style="color:var(--signal);font-size:18px">⊖</span><span class="mono muted" style="font-size:12px">${books.filter(b=>b.case===c.code).length} books · 100%</span><span style="color:var(--signal);font-size:18px">⊕</span></div>`;
}

function reviewModeView(){
  const [code, shelf] = (SP.review || "A-1").split("-");
  const list = books.filter(b=>b.case===code && b.shelf===+shelf).sort((a,b)=>a.pos-b.pos);
  const idx = Math.min(list.findIndex(b=>b.featured && !b.verified), list.length-1);
  const cur = list[idx<0?3:idx];
  const verified = list.filter(b=>b.verified).length;
  const tot = list.reduce((a,b)=>a+b.w,0);
  // photo crop around the current spine
  const ph = shelfPhoto(list, 180); const it = ph.items.find(i=>i.b.id===cur.id);
  const winW = 330, left = Math.max(0, Math.min(it.x + it.w/2 - winW/2, ph.width - winW));
  const imprint = [cur.edition, cur.publisher, cur.year].filter(Boolean).join(" · ");
  return `${navbar("", `Review ${code}-${shelf}`, "Done")}
  <div class="pad">
    <div style="display:flex;justify-content:space-between;align-items:baseline;margin:8px 0 6px"><b class="display" style="font-size:22px">Book ${cur.pos} of ${list.length}</b><span class="mono" style="font:700 12px var(--mono);color:var(--signal)">${verified} confirmed</span></div>
    <div class="pb" style="height:5px;margin-bottom:12px"><i style="width:${verified/list.length*100}%"></i></div>
    <div style="display:flex;align-items:flex-end;height:46px;margin-bottom:14px">${list.map(b=>{const on=b.id===cur.id;
      return `<div style="position:relative;opacity:${on?1:.6};${on?"outline:2px solid var(--signal);z-index:2;":""}">${spine(b, Math.max(b.w/tot*358,2), on?46:34)}${b.verified?'<i style="position:absolute;top:2px;left:50%;width:4px;height:4px;margin-left:-2px;border-radius:50%;background:#34c759"></i>':""}</div>`}).join("")}</div>
    <div class="frameimg" style="height:180px;border-radius:10px">
      <div style="position:absolute;left:${-left}px;top:0;width:${ph.width}px">${ph.html}</div>
      <div class="hole" style="left:${it.x-left-4}px;width:${it.w+8}px;bottom:22px;height:${it.h+8}px;box-shadow:0 0 0 3000px rgba(0,0,0,.55)"></div>
    </div>
    <div class="card" style="margin-top:14px">
      <div style="display:flex;justify-content:space-between;align-items:center">${badge(addr(cur))}<span class="dot"><i></i>LC record</span></div>
      <div class="display" style="font-size:25px;margin-top:10px;line-height:1.1">${esc(cur.title)}</div>
      <div class="muted" style="font-size:17px;margin-top:4px">${esc(cur.authors)}</div>
      <div style="font-size:14px;margin-top:6px">${esc(imprint)}</div>
      <div style="display:flex;justify-content:space-between;align-items:baseline;margin-top:8px"><span class="mono" style="font:700 17px var(--mono);color:var(--signal)">${esc(cur.call)}</span><span class="muted" style="font-size:11px">${esc(cur.source)}</span></div>
    </div>
  </div>
  <div class="savebar" style="margin-top:14px">
    <button class="btn">✓ Correct</button>
    <div class="btnrow" style="margin-top:10px"><button class="btn ghost" style="flex:0 0 52px">‹</button><button class="btn ghost">Identify</button><button class="btn ghost">Edit</button><button class="btn ghost" style="flex:0 0 52px">🗑</button><button class="btn ghost" style="flex:0 0 52px">›</button></div>
  </div>`;
}

function framingView(){
  const rowA = books.filter(b=>b.case==="A"&&b.shelf===2).slice(0,9);
  const rowB = newShelfBooks;
  const rowC = books.filter(b=>b.case==="A"&&b.shelf===4).slice(0,9);
  const neigh = books.filter(b=>b.case==="B"&&b.shelf===3).slice(0,4);
  const strip = (list, h) => shelfPhoto(list, h).html;
  const W = 358, H = 470;
  const fr = {l:14, r:300, t:118, b:372};
  return `${navbar("Cancel", "Frame shelf A-3")}
  <p class="muted" style="font-size:12.5px;padding:0 16px 10px;line-height:1.4">Drag the edges to frame only this shelf: the shelf above, the board below, and the sides of this bookcase. Books outside the frame are ignored.</p>
  <div class="frameimg" style="margin:0 16px;width:${W}px;height:${H}px;background:#1b140e">
    <div style="position:absolute;top:-170px;left:-6px;width:320px;overflow:hidden">${strip(rowA,280)}</div>
    <div style="position:absolute;top:${fr.t-4}px;left:4px;width:310px;overflow:hidden">${strip(rowB,262)}</div>
    <div style="position:absolute;top:${fr.b+6}px;left:-6px;width:320px;overflow:hidden">${strip(rowC,280)}</div>
    <div style="position:absolute;top:0;bottom:0;left:308px;width:14px;background:linear-gradient(90deg,#5c432c,#8a6a48,#3b2a1b)"></div>
    <div style="position:absolute;top:${fr.t+40}px;left:322px;width:80px;overflow:hidden">${strip(neigh,240)}</div>
    <div style="position:absolute;inset:0;background:rgba(0,0,0,.6);clip-path:polygon(0 0,100% 0,100% 100%,0 100%,0 ${fr.t}px,${fr.l}px ${fr.t}px,${fr.l}px ${fr.b}px,${fr.r}px ${fr.b}px,${fr.r}px ${fr.t}px,0 ${fr.t}px)"></div>
    <div style="position:absolute;left:${fr.l}px;top:${fr.t}px;width:${fr.r-fr.l}px;height:${fr.b-fr.t}px;border:2px solid var(--signal)"></div>
    <div class="handle" style="left:${(fr.l+fr.r)/2-27}px;top:${fr.t-5}px;width:54px;height:10px"></div>
    <div class="handle" style="left:${(fr.l+fr.r)/2-27}px;top:${fr.b-5}px;width:54px;height:10px"></div>
    <div class="handle" style="left:${fr.l-5}px;top:${(fr.t+fr.b)/2-27}px;width:10px;height:54px"></div>
    <div class="handle" style="left:${fr.r-5}px;top:${(fr.t+fr.b)/2-27}px;width:10px;height:54px"></div>
  </div>
  <div class="btnrow" style="padding:16px"><button class="btn ghost">Use whole photo</button><button class="btn">Continue</button></div>`;
}

function queueScanView(){
  const thumb = (list) => `<div class="qthumb"><div style="position:absolute;left:-4px;top:-50px;transform:scale(.24);transform-origin:top left">${shelfPhoto(list,300).html}</div></div>`;
  const shelfA3 = newShelfBooks, shelfA4 = books.filter(b=>b.case==="A"&&b.shelf===4), shelfA2 = books.filter(b=>b.case==="A"&&b.shelf===2);
  return `<div class="navtitle">Scan</div>
  <div class="pad">
    <div style="display:flex;justify-content:space-between;align-items:center;margin:4px 0 10px"><span class="label">Processing · 2</span></div>
    <div class="qcard">${thumb(shelfA4)}<div style="flex:1">
      <div style="display:flex;justify-content:space-between"><b>Shelf A-4</b><span class="live"><i></i>Live</span></div>
      <div class="muted" style="font-size:12px;margin:3px 0 6px">Identifying books · 11 spines identified so far</div>
      <div class="pb"><i style="width:58%"></i></div>
      <div class="mono muted" style="font-size:10px;margin-top:4px">0:47 · 11 spines</div></div></div>
    <div class="qcard">${thumb(shelfA2)}<div style="flex:1">
      <div style="display:flex;justify-content:space-between"><b>Shelf A-5</b></div>
      <div class="muted" style="font-size:12px;margin-top:3px">Waiting · next up</div></div></div>
    <div class="qcard ready">${thumb(shelfA3)}<div style="flex:1">
      <div style="display:flex;justify-content:space-between"><b>Shelf A-3</b></div>
      <div style="font-size:12px;margin:3px 0 8px;color:var(--signal)">Ready · 9 books found</div>
      <div style="display:flex;gap:8px"><button class="smallbtn">Review</button><button class="smallbtn f">Save</button></div></div></div>
    <div class="step"><i>1</i><b class="display">Choose a bookcase</b></div>
    <div class="chips">${cases.map(x=>`<div class="casechip ${x.code==="A"?"on":""}"><b class="display">${x.code}</b><small>${esc(x.name)}</small></div>`).join("")}</div>
    <div class="step"><i>2</i><b class="display">Tap the shelf you're scanning</b></div>
    <div class="picker">${[1,2,3,4,5,6].slice(0,caseOf("A").shelves).map(s=>{const list=books.filter(b=>b.case==="A"&&b.shelf===s).sort((a,b)=>a.pos-b.pos); const tot=list.reduce((a,b)=>a+b.w,0)||1;
      return `<div class="prow ${s===6?"on":""}"><span class="n">${s}</span><div class="bay">${list.map(b=>spine(b, Math.max(b.w/tot*300,2), 40+b.h*14)).join("")}</div></div>`}).join("")}</div>
  </div>`;
}

function liveView(){
  const titles = ["The Death and Life of Great American Cities","Moby-Dick","A Pattern Language","Ways of Seeing","Collage City","","Learning from Las Vegas"];
  return `${navbar("Keep scanning","Shelf A-4","Stop")}
  <div class="pad">
    <div style="display:flex;justify-content:space-between;align-items:baseline;margin-top:8px"><b class="display" style="font-size:30px">Identifying books</b><b class="mono" style="font:900 26px var(--mono);color:var(--signal)">58%</b></div>
    <div class="pb" style="height:8px;margin:10px 0"><i style="width:58%"></i></div>
    <div style="display:flex;justify-content:space-between"><span class="live"><i></i>Live</span><span class="mono muted" style="font-size:11px">Elapsed 0:47</span></div>
    <p class="muted" style="font-size:14px;margin:10px 0 18px">11 spines identified so far</p>
    <div class="steps">
      <div class="step2"><span class="ic" style="color:var(--signal)">●</span>Prepare image<small></small></div>
      <div class="step2"><span class="ic" style="color:var(--signal)">●</span>Read text on device<small>63 fragments</small></div>
      <div class="step2"><span class="ic" style="color:var(--signal)">◌</span><b>Identify spines with Claude</b><small>11 found</small></div>
      <div class="step2 muted"><span class="ic">○</span>Look up LC records<small></small></div>
    </div>
    <div class="label" style="margin:20px 0 10px">Claude · 11 spines so far</div>
    <div class="tile"><div style="display:flex;justify-content:space-between"><b style="font-size:14px">Section 1 of 2</b><span class="mono" style="font:700 11px var(--mono);color:#34c759">done · 6</span></div>
      <div class="pb" style="height:4px;margin:8px 0"><i style="width:100%"></i></div>
      ${titles.slice(0,6).map(t=>`<div class="tline" style="${t?"":"color:var(--muted)"}">${esc(t||"Unidentified spine")}</div>`).join("")}</div>
    <div class="tile"><div style="display:flex;justify-content:space-between"><b style="font-size:14px">Section 2 of 2</b><span class="mono" style="font:700 11px var(--mono);color:var(--signal)">writing · 5</span></div>
      <div class="pb" style="height:4px;margin:8px 0"><i style="width:72%"></i></div>
      <div style="display:flex;gap:6px;font-size:12px;font-style:italic;color:var(--muted);margin-bottom:6px"><span style="color:var(--signal)">✦</span>The yellow spine with black condensed capitals matches the MIT Press revised edition of Learning from Las Vegas.</div>
      ${["Learning from Las Vegas","Invisible Cities","The Poetics of Space","Delirious New York","The Image of the City"].map(t=>`<div class="tline">${esc(t)}</div>`).join("")}</div>
    <div class="log"><span class="label">Activity</span>
      <div><b>0:44</b>Section 2: writing results</div><div><b>0:31</b>Section 1: 6 spines identified</div>
      <div><b>0:06</b>Section 2: Claude is examining the spines</div><div><b>0:04</b>Section 1: read 38 text fragments on device</div></div>
    <div style="height:24px"></div>
  </div>`;
}

function settingsV2(){
  return `<div class="navtitle">Settings</div><div class="pad">
    <div class="label" style="margin:6px 4px 8px">Catalog</div>
    <div class="card" style="padding:4px 14px;font-size:15px">
      <div style="padding:11px 0;display:flex;gap:12px;align-items:center"><div style="flex:1">Research unmatched books online<div class="muted" style="font-size:12px;margin-top:2px">Claude searches library catalogs, WorldCat and publisher records when the LC lookup comes up short.</div></div><div style="width:50px;height:30px;border-radius:15px;background:#34c759;position:relative"><i style="position:absolute;right:2px;top:2px;width:26px;height:26px;border-radius:50%;background:#fff"></i></div></div>
      <div style="padding:11px 0;border-top:1px solid var(--line);color:var(--signal)">Look up all unmatched books again</div>
      <div style="padding:11px 0;border-top:1px solid var(--line);color:var(--signal)">Remeasure spine colors from photos</div>
      <div style="padding:11px 0;border-top:1px solid var(--line);color:var(--signal)">Export catalog as spreadsheet (CSV)</div></div>
    <div class="label" style="margin:22px 4px 8px">Library file</div>
    <div class="card" style="padding:4px 14px;font-size:15px;color:var(--signal)">
      <div style="padding:11px 0">Export library to a file</div><div style="padding:11px 0;border-top:1px solid var(--line)">Import a library file</div></div>
    <div class="label" style="margin:22px 4px 8px">iCloud backup</div>
    <div class="card" style="padding:4px 14px;font-size:15px">
      <div style="padding:11px 0;display:flex;justify-content:space-between"><span>Folder</span><span class="muted">Shelfback</span></div>
      <div style="padding:11px 0;border-top:1px solid var(--line);display:flex;justify-content:space-between;align-items:center"><span>Back up automatically (daily)</span><div style="width:50px;height:30px;border-radius:15px;background:#34c759;position:relative"><i style="position:absolute;right:2px;top:2px;width:26px;height:26px;border-radius:50%;background:#fff"></i></div></div>
      <div style="padding:11px 0;border-top:1px solid var(--line);color:var(--signal)">Back up now</div>
      <div style="padding:11px 0;border-top:1px solid var(--line);display:flex;justify-content:space-between"><span>Last backup</span><span class="muted">Dec 7, 2026, 9:14 PM</span></div></div>
    <p class="muted" style="font-size:12px;margin:12px 4px 30px;line-height:1.45">Backups are saved to a folder in iCloud Drive and sync to your other devices; the ten most recent are kept.</p>
  </div>`;
}

/* ---------- Routing for the new screens ---------- */
const baseRender = render;
render = function(){
  if (!SP.view) { baseRender(); return; }
  const tabFor = {ask:"catalog", subject:"catalog", bookcase:"finder", review:"finder", framing:"scan", queue:"scan", live:"scan", settings:"settings"}[SP.view];
  S.tab = tabFor;
  $("#tabbar").innerHTML = [["catalog","Catalog"],["scan","Scan"],["finder","Finder"],["settings","Settings"]]
    .map(([k,l])=>`<div class="tab ${S.tab===k?"on":""}" data-tab="${k}">${icons[k]}<span>${l}</span>${k==="scan"&&SP.view==="queue"?'<b style="position:absolute;margin-left:22px;margin-top:-4px;background:#ff3b30;color:#fff;font:700 11px var(--sans);border-radius:9px;padding:1px 6px">3</b>':""}</div>`).join("");
  const scr = $("#screen"); scr.style.overflowY = "auto";
  scr.innerHTML = ({ask:askView, subject:subjectView, bookcase:bookcaseView, review:reviewModeView, framing:framingView,
                    queue:queueScanView, live:liveView, settings:settingsV2})[SP.view]();
};
document.addEventListener("click", e => {
  const d = k => e.target.closest(`[data-${k}]`); let el;
  if (el=d("subject")) { SP.view="subject"; SP.subject=el.dataset.subject; render(); e.stopImmediatePropagation(); return; }
  if (el=d("reviewmode")) { SP.view="review"; SP.review=el.dataset.reviewmode; render(); e.stopImmediatePropagation(); return; }
  if (d("close") || d("tab")) { SP.view=null; }
}, true);

const baseBoot = boot;
boot = function(){
  const h = decodeURIComponent(location.hash.slice(1)); const [k,v] = h.split("=");
  if (["ask","subject","bookcase","reviewmode","framing","queue","live","settings"].includes(k)) {
    SP.view = k==="reviewmode" ? "review" : k;
    if (k==="ask") SP.ask = v; if (k==="subject") SP.subject = v; if (k==="bookcase") SP.bookcase = v; if (k==="reviewmode") SP.review = v;
    render(); return;
  }
  baseBoot();
};
