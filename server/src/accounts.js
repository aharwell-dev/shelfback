// Accounts: the iPhone signs in with Apple; browsers sign in with a passkey (or, the first time, a
// code from the iPhone). An account owns libraries; each device still syncs a library with that
// library's own token, which the account hands out.
import crypto from "node:crypto";
import {
  generateRegistrationOptions, verifyRegistrationResponse,
  generateAuthenticationOptions, verifyAuthenticationResponse,
} from "@simplewebauthn/server";
import * as store from "./db.js";
import { verifyIdentityToken, refreshTokenFor, revoke } from "./apple.js";

/** The Services ID for Sign in with Apple on the website (blank: the web button is hidden). Apple
 *  allows it only on a registered HTTPS domain, so it needs PUBLIC_URL too. */
export const APPLE_WEB_CLIENT_ID = process.env.APPLE_WEB_CLIENT_ID || "";
export const appleWebConfigured = () => !!(APPLE_WEB_CLIENT_ID && (process.env.PUBLIC_URL || "").startsWith("https://"));

const RP_NAME = "Shelfback";
const err = (status, message) => Object.assign(new Error(message), { status });

/** The site passkeys belong to: PUBLIC_URL when set, else the address the browser used. */
export function relyingParty(req) {
  const base = process.env.PUBLIC_URL
    || `${req.headers["x-forwarded-proto"] || (req.socket?.encrypted ? "https" : "http")}://${req.headers["x-forwarded-host"] || req.headers.host}`;
  const u = new URL(base);
  return { rpID: process.env.PASSKEY_RP_ID || u.hostname, origin: u.origin };
}

function sessionAuth(req) {
  const h = req.headers.authorization || "";
  const token = h.startsWith("Bearer ") ? h.slice(7) : "";
  const user = store.authenticateSession(token);
  if (!user) throw err(401, "Not signed in to an account");
  return { user, token };
}

const publicUser = (u) => ({ id: u.id, name: u.name, email: u.email });

export function accountRoutes(readJSON) {
  return [
    // The iPhone signs in with Apple. Returns a session for the iPhone and the account's libraries.
    ["POST", /^\/api\/auth\/apple$/, async (req) => {
      const b = await readJSON(req);
      const claims = await verifyIdentityToken(b.identityToken, { nonce: b.nonce });
      const name = String(b.name || "").slice(0, 120);
      const user = store.appleUser(claims.sub, { email: claims.email || "", name });
      const refresh = await refreshTokenFor(b.authorizationCode);
      if (refresh) store.setAppleRefresh(user.id, refresh);
      return { sessionToken: store.issueSession(user.id, "iPhone"), user: publicUser(user), created: user.created,
               libraries: store.userLibraries(user.id) };
    }],

    // Sign in with Apple on the website: a one-time nonce first, then Apple's token for it.
    ["POST", /^\/api\/auth\/apple\/web\/start$/, async () => {
      if (!appleWebConfigured()) throw err(404, "Sign in with Apple isn't set up for this website.");
      const nonce = crypto.randomUUID();
      return { clientId: APPLE_WEB_CLIENT_ID, redirectURI: `${new URL(process.env.PUBLIC_URL).origin}/`, nonce,
               challengeId: store.saveChallenge(nonce) };
    }],

    ["POST", /^\/api\/auth\/apple\/web$/, async (req) => {
      if (!appleWebConfigured()) throw err(404, "Sign in with Apple isn't set up for this website.");
      const b = await readJSON(req);
      const ch = store.takeChallenge(b.challengeId);
      if (!ch) throw err(400, "That sign-in took too long. Try again.");
      const claims = await verifyIdentityToken(b.identityToken, { nonce: ch.challenge, audiences: [APPLE_WEB_CLIENT_ID] });
      const user = store.appleUser(claims.sub, { email: claims.email || "", name: String(b.name || "").slice(0, 120) });
      return store.signInBrowser(user.id, "Browser (Apple)");
    }],

    ["GET", /^\/api\/account$/, async (req) => {
      const { user } = sessionAuth(req);
      return { user: publicUser(user), libraries: store.userLibraries(user.id), passkeys: store.userPasskeys(user.id) };
    }],

    // Adds a library this device already holds a token for to the account.
    ["POST", /^\/api\/account\/libraries\/claim$/, async (req) => {
      const { user } = sessionAuth(req);
      const { libraryToken } = await readJSON(req);
      const lib = store.authenticate(libraryToken);
      if (!lib || lib.kind !== "device") throw err(403, "Only the iPhone that created a library can add it to an account.");
      store.addMembership(user.id, lib.libraryId);
      return { libraryId: lib.libraryId, libraries: store.userLibraries(user.id) };
    }],

    // A sync token for one of the account's libraries (an iPhone restoring it, or a new browser).
    ["POST", /^\/api\/account\/libraries\/([\w-]+)\/token$/, async (req, m) => {
      const { user } = sessionAuth(req);
      const libraryId = m[1];
      if (!store.isMember(user.id, libraryId)) throw err(404, "That library isn't on your account.");
      const { kind } = await readJSON(req);
      const k = kind === "device" ? "device" : "web";
      const lib = store.userLibraries(user.id).find((l) => l.libraryId === libraryId);
      return { libraryId, name: lib?.name || "", token: store.issueToken(libraryId, k, k === "device" ? "iPhone" : "Browser") };
    }],

    // The iPhone shows a code that signs a browser in to the whole account.
    ["POST", /^\/api\/account\/login-codes$/, async (req) => {
      const { user } = sessionAuth(req);
      const { code, expiresAt } = store.createLoginCode("", user.id);
      const base = process.env.PUBLIC_URL || `http://${req.headers.host}`;
      return { code, expiresAt, url: `${base}/#/login/${code.replace("-", "")}` };
    }],

    ["POST", /^\/api\/account\/logout$/, async (req) => {
      const { token } = sessionAuth(req);
      store.revokeSession(token);
      return { ok: true };
    }],

    // Deletes the account (and, when asked, its libraries on this server). Asked from the iPhone.
    ["DELETE", /^\/api\/account$/, async (req) => {
      const { user } = sessionAuth(req);
      const { deleteLibraries } = await readJSON(req);
      const full = store.getUser(user.id);
      await revoke(full?.appleRefresh);
      store.deleteUser(user.id, { deleteLibraries: !!deleteLibraries });
      return { ok: true };
    }],

    // MARK: Passkeys

    ["POST", /^\/api\/passkeys\/register\/options$/, async (req) => {
      const { user } = sessionAuth(req);
      const { rpID } = relyingParty(req);
      const existing = store.userPasskeys(user.id);
      const options = await generateRegistrationOptions({
        rpName: RP_NAME, rpID,
        userName: user.email || user.name || "Shelfback account",
        userDisplayName: user.name || user.email || "Shelfback",
        userID: new TextEncoder().encode(user.id),
        attestationType: "none",
        excludeCredentials: existing.map((p) => ({ id: p.id })),
        authenticatorSelection: { residentKey: "required", userVerification: "preferred" },
      });
      return { challengeId: store.saveChallenge(options.challenge, user.id), options };
    }],

    ["POST", /^\/api\/passkeys\/register\/verify$/, async (req) => {
      const { user } = sessionAuth(req);
      const { challengeId, response, label } = await readJSON(req);
      const ch = store.takeChallenge(challengeId);
      if (!ch || ch.userId !== user.id) throw err(400, "That request has expired. Try again.");
      const { rpID, origin } = relyingParty(req);
      const v = await verifyRegistrationResponse({ response, expectedChallenge: ch.challenge, expectedOrigin: origin, expectedRPID: rpID });
      if (!v.verified || !v.registrationInfo) throw err(400, "The passkey couldn't be verified.");
      const c = v.registrationInfo.credential;
      store.savePasskey(user.id, { id: c.id, publicKey: c.publicKey, counter: c.counter, transports: c.transports || response.response?.transports || [],
                                   label: label || "Passkey" });
      return { passkeys: store.userPasskeys(user.id) };
    }],

    ["POST", /^\/api\/passkeys\/login\/options$/, async (req) => {
      const { rpID } = relyingParty(req);
      const options = await generateAuthenticationOptions({ rpID, userVerification: "preferred" });
      return { challengeId: store.saveChallenge(options.challenge), options };
    }],

    // Signs a browser in with a passkey: a session plus a web token for each of the account's libraries.
    ["POST", /^\/api\/passkeys\/login\/verify$/, async (req) => {
      const { challengeId, response } = await readJSON(req);
      const ch = store.takeChallenge(challengeId);
      if (!ch) throw err(400, "That request has expired. Try again.");
      const key = store.getPasskey(response?.id);
      if (!key) throw err(401, "This passkey isn't registered with this Shelfback server.");
      const { rpID, origin } = relyingParty(req);
      const v = await verifyAuthenticationResponse({
        response, expectedChallenge: ch.challenge, expectedOrigin: origin, expectedRPID: rpID,
        credential: { id: key.id, publicKey: key.publicKey, counter: key.counter, transports: key.transports },
      });
      if (!v.verified) throw err(401, "The passkey couldn't be verified.");
      store.touchPasskey(key.id, v.authenticationInfo.newCounter);
      return store.signInBrowser(key.userId, "Browser (passkey)");
    }],

    ["DELETE", /^\/api\/passkeys\/([\w-]+)$/, async (req, m) => {
      const { user } = sessionAuth(req);
      store.deletePasskey(user.id, m[1]);
      return { passkeys: store.userPasskeys(user.id) };
    }],
  ];
}
