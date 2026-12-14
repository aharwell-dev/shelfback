// Accounts: Sign in with Apple token checks, sessions, library claims and browser sign-in codes.
import { test } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

process.env.DATA_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "shelfmark-accounts-"));
process.env.APPLE_WEB_CLIENT_ID = "com.andreiharwell.shelfmark.web";
process.env.PUBLIC_URL = "https://shelfmark.example.org";
const store = await import("../src/db.js");
const { appleKeys, verifyIdentityToken } = await import("../src/apple.js");
const { accountRoutes } = await import("../src/accounts.js");

const { publicKey, privateKey } = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: "jwk" }), kid: "test", use: "sig", alg: "RS256" };
appleKeys.fetcher = async () => [jwk];
appleKeys.reset();

const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");
function appleToken(claims, key = privateKey) {
  const input = `${b64({ alg: "RS256", kid: "test" })}.${b64(claims)}`;
  return `${input}.${crypto.sign("RSA-SHA256", Buffer.from(input), key).toString("base64url")}`;
}
const sha = (s) => crypto.createHash("sha256").update(s).digest("hex");
const claims = (extra = {}) => ({ iss: "https://appleid.apple.com", aud: "com.andreiharwell.shelfmark", sub: "000123.abc",
                                  exp: Math.floor(Date.now() / 1000) + 600, nonce: sha("n1"), email: "a@example.com", ...extra });

test("apple: valid token verifies; tampering, wrong audience, expiry and nonce are refused", async () => {
  assert.equal((await verifyIdentityToken(appleToken(claims()), { nonce: "n1" })).sub, "000123.abc");
  const other = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey;
  await assert.rejects(verifyIdentityToken(appleToken(claims(), other), { nonce: "n1" }), { status: 401 });
  await assert.rejects(verifyIdentityToken(appleToken(claims({ aud: "com.other.app" })), { nonce: "n1" }), /different app/);
  await assert.rejects(verifyIdentityToken(appleToken(claims({ exp: 1000 })), { nonce: "n1" }), /expired/);
  await assert.rejects(verifyIdentityToken(appleToken(claims()), { nonce: "n2" }), { status: 401 });
});

const routes = accountRoutes(async (req) => req.body || {});
async function call(method, url, { body, token } = {}) {
  const [, re, fn] = routes.find(([m, r]) => m === method && r.test(url));
  const req = { headers: { host: "localhost", authorization: token ? `Bearer ${token}` : "" }, body };
  return fn(req, url.match(re));
}

test("accounts: sign in, claim a library, hand out tokens, browser codes, delete", async () => {
  const first = await call("POST", "/api/auth/apple", { body: { identityToken: appleToken(claims()), nonce: "n1", name: "A. Reader" } });
  assert.equal(first.created, true);
  assert.equal(first.user.name, "A. Reader");
  const again = await call("POST", "/api/auth/apple", { body: { identityToken: appleToken(claims()), nonce: "n1" } });
  assert.equal(again.created, false);
  assert.equal(again.user.name, "A. Reader");

  const lib = store.createLibrary("Home");
  await assert.rejects(call("POST", "/api/account/libraries/claim", { token: first.sessionToken, body: { libraryToken: "nope" } }), { status: 403 });
  const claimed = await call("POST", "/api/account/libraries/claim", { token: first.sessionToken, body: { libraryToken: lib.token } });
  assert.deepEqual(claimed.libraries.map((l) => l.name), ["Home"]);

  const t = await call("POST", `/api/account/libraries/${lib.id}/token`, { token: again.sessionToken, body: { kind: "device" } });
  assert.equal(store.authenticate(t.token).kind, "device");
  const stranger = store.createLibrary("Not mine");
  await assert.rejects(call("POST", `/api/account/libraries/${stranger.id}/token`, { token: first.sessionToken, body: {} }), { status: 404 });

  const { code } = await call("POST", "/api/account/login-codes", { token: first.sessionToken });
  const browser = store.redeemLoginCode(code).account;
  assert.equal(browser.libraries.length, 1);
  assert.equal(store.authenticate(browser.libraries[0].token).kind, "web");
  assert.ok(store.authenticateSession(browser.sessionToken));

  await assert.rejects(call("GET", "/api/account", { token: "bad" }), { status: 401 });
  await call("DELETE", "/api/account", { token: first.sessionToken, body: { deleteLibraries: true } });
  assert.equal(store.authenticateSession(again.sessionToken), null);
  assert.equal(store.authenticate(lib.token), null);
  assert.ok(store.authenticate(stranger.token));
});

test("passkeys: login options are issued and challenges are single-use", async () => {
  const r = await call("POST", "/api/passkeys/login/options");
  assert.equal(r.options.rpId, "shelfmark.example.org");   // from PUBLIC_URL
  assert.ok(store.takeChallenge(r.challengeId));
  assert.equal(store.takeChallenge(r.challengeId), null);
});

test("apple on the web: nonce from the server, token for the Services ID, same account as the iPhone", async () => {
  const phone = await call("POST", "/api/auth/apple", { body: { identityToken: appleToken(claims({ sub: "web.1" })), nonce: "n1", name: "W" } });
  const lib = store.createLibrary("Web lib");
  await call("POST", "/api/account/libraries/claim", { token: phone.sessionToken, body: { libraryToken: lib.token } });
  const start = await call("POST", "/api/auth/apple/web/start");
  assert.equal(start.redirectURI, "https://shelfmark.example.org/");
  const webToken = appleToken(claims({ sub: "web.1", aud: "com.andreiharwell.shelfmark.web", nonce: start.nonce }));
  const r = await call("POST", "/api/auth/apple/web", { body: { challengeId: start.challengeId, identityToken: webToken } });
  assert.equal(r.user.id, phone.user.id);
  assert.equal(r.libraries[0].name, "Web lib");
  // The nonce is single-use, and an iPhone-audience token is refused on the web.
  await assert.rejects(call("POST", "/api/auth/apple/web", { body: { challengeId: start.challengeId, identityToken: webToken } }), { status: 400 });
  const s2 = await call("POST", "/api/auth/apple/web/start");
  await assert.rejects(call("POST", "/api/auth/apple/web", { body: { challengeId: s2.challengeId,
    identityToken: appleToken(claims({ sub: "web.1", nonce: s2.nonce })) } }), /different app/);
});
