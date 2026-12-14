# Shelfmark server and web companion

The Shelfmark server does three jobs:

1. **Sync.** It keeps a copy of each library's catalog and shelf photographs, and syncs with the iPhone app automatically.
2. **Web companion.** It serves the website, where you can search the catalog, use the visual finding aid, confirm books in review mode, and correct records.
3. **Lookups.** It runs the catalog lookups and Claude features on the browser's behalf: AI search, reading cover photos, and online research. Your Claude API key stays on the server and never reaches the browser.

It's a small Node.js program with no database to install; it stores everything in a `data/` folder.

## Try it on your Mac

1. Install Node.js 22 or later from nodejs.org, or with Homebrew:
   ```bash
   brew install node
   ```
2. In this folder, install the dependencies:
   ```bash
   npm install
   ```
3. Start the server with your Claude API key, which turns on AI search, cover reading and online research:
   ```bash
   ANTHROPIC_API_KEY=sk-ant-... npm start
   ```
4. Find your Mac's local name: **System Settings › General › Sharing**, shown under the "Local hostname" heading, for example `Andreis-MacBook-Air.local`.
5. Connect the iPhone. In the Shelfmark app, go to **Settings › Web companion**, enter `http://Andreis-MacBook-Air.local:8787` (using your Mac's name), and tap **Connect**. The phone and Mac must be on the same Wi-Fi. The first sync uploads the whole catalog and its photos.
6. Sign in a browser. On the iPhone, tap **Sign in a browser** to get a six-digit code. On the Mac, open http://localhost:8787 and enter the code, or tap **Send the sign-in link** on the iPhone and open the link on the Mac.

From then on, changes flow both ways on their own. Scans saved on the iPhone appear on the web within seconds, and confirmations and corrections made on the web reach the iPhone the next time it syncs. That happens when the app opens, after any change, and every minute while the app is in use.

## Run it permanently

For use away from home, run the server somewhere with a public HTTPS address. It's a standard container (see `Dockerfile`) that needs one persistent volume mounted at `/data`. Hosts that work well for this include Fly.io, Render and Railway, or any server you already have.

Set these environment variables:

| Variable | Purpose |
|---|---|
| `ANTHROPIC_API_KEY` | Claude API key for AI search, cover reading and online research. Optional; without it, those features are switched off. |
| `SIGNUP_CODE` | Recommended on a public server. The iPhone must enter this code to create a library, so strangers can't use your server. |
| `PUBLIC_URL` | The server's public address, e.g. `https://shelfmark.example.org`. Used in the sign-in links. |
| `APPLE_AUDIENCES` | Bundle IDs whose Sign in with Apple tokens are accepted (default `com.andreiharwell.shelfmark`). |
| `APPLE_TEAM_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY_FILE` | Optional. A Sign in with Apple key (.p8) from the Apple Developer site, so that deleting an account also removes Shelfmark from the person's Apple ID settings. `APPLE_PRIVATE_KEY` may hold the key's text instead of a file path. Keep the .p8 file private. |
| `APPLE_WEB_CLIENT_ID` | Optional. The Services ID for Sign in with Apple on the website, e.g. `com.andreiharwell.shelfmark.web`. Needs `PUBLIC_URL` with HTTPS; see "Sign in with Apple on the web" below. |
| `PASSKEY_RP_ID` | Optional. The domain passkeys belong to; defaults to the host name in `PUBLIC_URL`. Passkeys need HTTPS (or `localhost`). |
| `DATA_DIR` | Where to store the database and photos (default `./data`; `/data` in the container). |
| `PORT` | Port to listen on (default 8787). |
| `CLAUDE_MODEL` | Claude model to use (default `claude-opus-5-5`). |
| `FAST_MODEL` | Smaller model for simple jobs: Ask search and call-number class suggestions (default `claude-haiku-5-5`). |

Back up the data volume like any other important files. It holds every library's catalog and photos.

## How sync and sign-in work

- **Pairing.** Connecting the iPhone creates a library on the server and gives the phone a private token, stored in the iPhone's Keychain.
- **Signing in a browser.** The phone requests a six-digit code that lasts ten minutes. Entering it in a browser gives that browser its own token. **Sign out** in the web app's Settings revokes it.
- **Accounts.** On the iPhone, Settings › Account signs in with Apple. Libraries then belong to the account: signing in on another iPhone downloads them, and a code from Settings › Account signs a browser in to every library at once. That browser can add a passkey (Face ID, Touch ID or a security key) and use it to sign in afterward without a code. Libraries connected without an account keep working as before.
- **Records.** Every bookcase, shelf, photo and book has a permanent identifier. Each side sends what has changed since the last sync. When the same book was edited in two places, the most recent edit wins.
- **Security.** Tokens are stored on the server only as hashes. Each library is visible only to its own devices and browsers.

## Sign in with Apple on the web

With this set up, people sign in to the web companion with the same Apple ID they use in the iPhone app, with no code. Apple allows it only on a real domain over HTTPS (not `localhost` or a `.local` address), so set it up once the server has its public address.

1. On developer.apple.com, go to **Certificates, Identifiers & Profiles › Identifiers**, click **+**, choose **Services IDs**, and register one, e.g. `com.andreiharwell.shelfmark.web` with the description "Shelfmark web".
2. Open it, check **Sign in with Apple**, and click **Configure**. For **Primary App ID** choose `com.andreiharwell.shelfmark` (so the web and the iPhone see the same person as the same account). Under **Domains and Subdomains** enter the server's domain, e.g. `shelfmark.example.org`; under **Return URLs** enter its address with a trailing slash, e.g. `https://shelfmark.example.org/`. Save, then Continue and Save again.
3. On the server, set `APPLE_WEB_CLIENT_ID` to the Services ID and `PUBLIC_URL` to the HTTPS address, and restart. A **Sign in with Apple** button appears on the web sign-in page.

## API (for reference)

| Method | Path | Purpose |
|---|---|---|
| POST | `/api/libraries` | Create a library: `{name, signupCode?}` returns `{libraryId, token}` |
| GET | `/api/me` | The library a token belongs to: `{libraryId, name, kind}` |
| PATCH/DELETE | `/api/me` | Rename the library (`{name}`) or delete it with all its records and photos (device token only) |
| POST | `/api/login-codes` | Get a browser sign-in code (device token required) |
| POST | `/api/login` | Exchange a code for a browser token: `{code}` |
| POST | `/api/sync` | `{since, changes:[{kind, uid, updatedAt, data or deleted}]}` returns `{cursor, changes}` |
| PUT/GET | `/api/photos/:uid` | Upload or download a shelf photograph |
| POST | `/api/lookup` | Catalog lookup: `{title, authors, publisher, isbn, spineText, designNotes, deep}` |
| POST | `/api/identify-cover` | Identify a book from a cover photo (image body) |
| POST | `/api/ask` | Natural-language catalog search: `{query}` |
| POST | `/api/call-number-options` | Options for a locally assigned call number: `{book}` returns `{options, proposed}` |
| GET | `/api/export?format=mrc\|marcxml\|mods` | The catalog as MARC 21 (ISO 2709), MARCXML or MODS |
| GET | `/api/usage` | Claude tokens and approximate cost for this library: this month, last month and all time, by feature |
| GET | `/api/research-cache?key=` | A catalog record researched earlier by any library on this server (`isbn:<isbn>` or `t:<title>\|<surname>`), or 404 |
| POST | `/api/research-cache` | Shares a researched record: `{key, record}` |
