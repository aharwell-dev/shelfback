// Sign in with Apple, server side: checks the identity token the iPhone sends, and (when a Sign in
// with Apple key is configured) keeps a refresh token so the account's link to Apple can be revoked
// when the account is deleted, as the App Store requires.
//
// Configuration (environment):
//   APPLE_AUDIENCES   Comma-separated client IDs whose tokens are accepted. Default: the app's
//                     bundle ID, com.andreiharwell.shelfback. Add a Services ID here for web sign-in.
//   APPLE_TEAM_ID, APPLE_KEY_ID, APPLE_PRIVATE_KEY (PEM text) or APPLE_PRIVATE_KEY_FILE (path to the
//                     .p8 file): optional; needed only to revoke Apple's link on account deletion.
import crypto from "node:crypto";
import fs from "node:fs";

const ISSUER = "https://appleid.apple.com";
export const AUDIENCES = (process.env.APPLE_AUDIENCES || "com.andreiharwell.shelfback").split(",").map((s) => s.trim()).filter(Boolean);

const b64url = (buf) => Buffer.from(buf).toString("base64url");
const fromB64url = (s) => Buffer.from(s, "base64url");

let keyCache = { at: 0, keys: [] };
/** Apple's current signing keys (cached for an hour). `fetcher` is replaceable for tests. */
export const appleKeys = {
  fetcher: async () => {
    const r = await fetch(`${ISSUER}/auth/keys`);
    if (!r.ok) throw new Error(`Apple keys: ${r.status}`);
    return (await r.json()).keys || [];
  },
  async get(force = false) {
    if (force || !keyCache.keys.length || Date.now() - keyCache.at > 3600_000) keyCache = { at: Date.now(), keys: await this.fetcher() };
    return keyCache.keys;
  },
  reset() { keyCache = { at: 0, keys: [] }; },
};

// Each refusal says which check failed (in the app and the server log); no token contents are logged.
const fail = (message, reason) => {
  console.warn(`Apple sign-in refused: ${reason}`);
  return Object.assign(new Error(`${message} (${reason})`), { status: 401 });
};
const INVALID = "That Apple sign-in isn't valid.";

/**
 * Verifies an Apple identity token (a JWT signed with RS256) and returns its claims.
 * `nonce` is the raw nonce the app generated; the token carries its SHA-256 (hex).
 */
export async function verifyIdentityToken(token, { nonce, audiences = AUDIENCES, now = Date.now() } = {}) {
  const parts = String(token || "").split(".");
  if (parts.length !== 3) throw fail(INVALID, "no identity token received");
  let header, claims;
  try {
    header = JSON.parse(fromB64url(parts[0]).toString("utf8"));
    claims = JSON.parse(fromB64url(parts[1]).toString("utf8"));
  } catch { throw fail(INVALID, "identity token unreadable"); }
  if (header.alg !== "RS256") throw fail(INVALID, `unexpected algorithm ${header.alg}`);

  let keys = await appleKeys.get();
  let jwk = keys.find((k) => k.kid === header.kid);
  if (!jwk) { keys = await appleKeys.get(true); jwk = keys.find((k) => k.kid === header.kid); }   // Apple rotated its keys
  if (!jwk) throw fail(INVALID, `Apple signing key ${header.kid} not found`);
  const key = crypto.createPublicKey({ key: jwk, format: "jwk" });
  const ok = crypto.verify("RSA-SHA256", Buffer.from(`${parts[0]}.${parts[1]}`), key, fromB64url(parts[2]));
  if (!ok) throw fail(INVALID, "signature check failed");

  if (claims.iss !== ISSUER) throw fail(INVALID, `issuer ${claims.iss}`);
  if (!audiences.includes(claims.aud)) {
    throw fail("That Apple sign-in was made for a different app.", `token is for ${claims.aud}; server accepts ${audiences.join(", ")} (set APPLE_AUDIENCES)`);
  }
  if (!claims.exp || claims.exp * 1000 < now - 60_000) throw fail("That Apple sign-in has expired. Try again.", "token expired; check the server's clock");
  if (!claims.sub) throw fail(INVALID, "no user id in token");
  if (nonce !== undefined) {
    const hashed = crypto.createHash("sha256").update(String(nonce)).digest("hex");
    if (claims.nonce !== hashed && claims.nonce !== String(nonce)) throw fail(INVALID, claims.nonce ? "nonce mismatch" : "token has no nonce");
  }
  return claims;
}

// MARK: Optional: authorization code exchange and revocation (needs a Sign in with Apple key)

function privateKey() {
  if (process.env.APPLE_PRIVATE_KEY) return process.env.APPLE_PRIVATE_KEY.replace(/\\n/g, "\n");
  if (process.env.APPLE_PRIVATE_KEY_FILE) return fs.readFileSync(process.env.APPLE_PRIVATE_KEY_FILE, "utf8");
  return "";
}

export const revocationConfigured = () => !!(process.env.APPLE_TEAM_ID && process.env.APPLE_KEY_ID && privateKey());

/** The client secret Apple's token endpoints expect: a short-lived ES256 JWT signed with the key. */
function clientSecret(clientId) {
  const header = { alg: "ES256", kid: process.env.APPLE_KEY_ID };
  const now = Math.floor(Date.now() / 1000);
  const payload = { iss: process.env.APPLE_TEAM_ID, iat: now, exp: now + 300, aud: ISSUER, sub: clientId };
  const input = `${b64url(JSON.stringify(header))}.${b64url(JSON.stringify(payload))}`;
  const sig = crypto.sign("SHA256", Buffer.from(input), { key: privateKey(), dsaEncoding: "ieee-p1363" });
  return `${input}.${b64url(sig)}`;
}

/** Exchanges the one-time authorization code for a refresh token (empty when not configured or it fails). */
export async function refreshTokenFor(code, clientId = AUDIENCES[0]) {
  if (!code || !revocationConfigured()) return "";
  try {
    const r = await fetch(`${ISSUER}/auth/token`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ client_id: clientId, client_secret: clientSecret(clientId), code, grant_type: "authorization_code" }),
    });
    return r.ok ? (await r.json()).refresh_token || "" : "";
  } catch { return ""; }
}

/** Revokes the app's link to the Apple ID, so a deleted account no longer shows under the person's Apple ID settings. */
export async function revoke(refreshToken, clientId = AUDIENCES[0]) {
  if (!refreshToken || !revocationConfigured()) return false;
  try {
    const r = await fetch(`${ISSUER}/auth/revoke`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ client_id: clientId, client_secret: clientSecret(clientId), token: refreshToken, token_type_hint: "refresh_token" }),
    });
    return r.ok;
  } catch { return false; }
}
