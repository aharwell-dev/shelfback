# Shelfback

An iPhone app that catalogs a home library from photographs. Point the camera at a shelf, or pan along it with video. Shelfback reads every spine, identifies each book from its lettering, colors, and graphic design, looks up the Library of Congress record, and gives every book a shelf address. Searching the catalog brings up a visual finding aid: an elevation drawing of every bookcase in the collection, with the book you want lit up in place.

## How it works

| Stage | What happens | Where |
|---|---|---|
| Capture | Still photos (one or several sections of a shelf, left to right) or a video pan. Video frames are aligned with Vision's image registration and stitched into one panorama. | `VideoStitcher.swift` |
| Read | On-device OCR (Apple Vision) reads spine text in three orientations. The results go to the vision model as hints. | `SpineOCR.swift` |
| Identify | Wide shelves are cut into overlapping tiles. Each tile goes to Claude with a prompt that asks it to identify every spine left to right from typography, color, series design, and publisher marks, and to return the spine's bounds and colors as structured JSON. Duplicate readings from the tile overlaps are merged. | `ClaudeVisionService.swift`, `ScanPipeline.swift` |
| Catalog | Open Library search (tolerant of partial titles) supplies the ISBN, LCCN, and LCC. The loc.gov JSON API then supplies the authoritative LC call number and subject headings. | `CatalogService.swift` |
| Review | The shelf photo is shown with each detected spine outlined and numbered. Misread spines can be corrected and looked up again, or excluded. | `ScanSessionView.swift` |
| Shelve | Each book gets an address, **Room–Cluster–Case–Shelf–Position**: `LIV-A-2-3-07` is the living room, cluster A, bookcase 2, third shelf from the top, seventh book from the left. The bookcase code (`LIV-A-2`) is set from where the case stands: the room's first three letters, the cluster's letter in the room, and the case's number in the cluster. | `Models.swift` |
| Find | **Plan** mode draws every bookcase as an elevation. Spines are drawn to scale in their photographed colors; the target pulses with a flag over it and everything else is dimmed. **Photo** mode shows the book in the original shelf photo with the rest of the image darkened. | `FindingAidView.swift` |

The catalog can be searched by title, author, subject, LC call number, ISBN, spine text, or address, and sorted in LC shelf order. It exports to CSV.

## Building

You need a Mac with Xcode 15 or later and an iPhone running iOS 17 or later.

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen):
   ```bash
   brew install xcodegen
   ```
2. Generate the Xcode project from the repository root:
   ```bash
   xcodegen generate
   ```
3. Open the project:
   ```bash
   open Shelfback.xcodeproj
   ```
4. In the target's **Signing & Capabilities** tab, choose your team. A free Apple ID works for installing on your own phone.
5. Plug in the iPhone, select it as the run destination, and press Run.
6. In the app, open **Settings** and paste in a Claude API key (from console.anthropic.com).

The camera does not work in the Simulator. To test there, use **Library** and pick shelf photos you have dragged into the Simulator's Photos app.

## Web companion

`server/` contains the Shelfback server and web companion: a website where you can search the catalog (by keyword or by asking in your own words), use the visual finding aid, confirm books in review mode, and correct records, from any browser.

The iPhone app connects to it under **Settings › Web companion** and from then on syncs automatically, in both directions. The same screen gives you a six-digit code (or a link) to sign a browser in. See [server/README.md](server/README.md) for running the server on a Mac or hosting it permanently.

## Notes and limits

- **API key.** The key is stored in the iOS Keychain and sent only to `api.anthropic.com`. That is fine for personal use. Before distributing the app to other people, move the Claude call behind a small server so the key never ships on a device.
- **Cost.** Each section of a shelf photo is read once at low effort; only spines Claude is unsure of are cropped and read again, at the effort set in Settings (Medium or High). A replacing rescan offers Claude the shelf's existing books, and the books it finds again keep their records without a new lookup; a photo scanned twice is not sent again. Catalog research tries HathiTrust before Claude and is cached, on the iPhone and, when paired, on the server for everyone who uses it. Ask ranks the catalog on the iPhone and sends Claude only the hundred likeliest books. Cover photos are read on the iPhone first (ISBN barcode, then printed title). Class numbers come from LC authority records before Claude. Bookcase descriptions, class numbers and Ask use a smaller model (Settings → Simple tasks). Settings → Claude usage and cost shows tokens and an approximate cost by month and feature.
- **LC coverage.** Books without an LC record (many trade paperbacks, exhibition catalogs, small-press and foreign titles) are kept and marked "No LC record". You can add a call number by hand, or retry the lookup later from Settings.
- **Unpublished items.** A binder, typescript, notebook or anything else that was never published can be marked **Not published — one of a kind** from the book page or in review. It is cataloged from the item (what kind it is, title, who made it, where and when), never looked up, and shown as "Unpublished" rather than "No LC record". If you made up its title, the record says so. It can take a number in the local series (`LOCAL 1`, `LOCAL 2`, …), which shelves after every LC class, or a number by subject. Its MARC record gives a production statement (264 _0) instead of publication, a manuscript or mixed-materials record type, and the local number in 099.
- **Video.** Stitching works best with a slow, level pan at a constant distance. If a panorama comes out poorly, photographing the shelf in sections with **Add to right end** gives more reliable results.
- **Not yet compiled.** This code was written without access to Xcode. Expect a round of small compile fixes the first time you build it.
