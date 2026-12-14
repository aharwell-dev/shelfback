import Foundation
import AuthenticationServices
import CryptoKit
import Security

/// The Shelfback account this iPhone is signed in to, with Sign in with Apple.
///
/// An account owns libraries on a Shelfback server. Signing in on a new iPhone brings its libraries
/// back; a browser signs in to all of them with a passkey (or, the first time, a code from here).
/// Each library still syncs with its own token; the account hands those out.
@MainActor
@Observable
final class AccountManager {
    static let shared = AccountManager()

    struct User: Codable, Equatable { var id: String; var name: String; var email: String }
    struct RemoteLibrary: Identifiable, Equatable { let id: String; let name: String }

    private(set) var user: User?
    private(set) var libraries: [RemoteLibrary] = []
    private(set) var lastError: String?
    /// Bumped when the stored sign-in changes, so views showing it refresh.
    private var revision = 0

    private static let serverKey = "accountServerURL"
    private static let userKey = "accountUser"
    private static let appleUserKey = "accountAppleUserID"
    private static let sessionKey = "account-session"

    var server: String { _ = revision; return UserDefaults.standard.string(forKey: Self.serverKey) ?? "" }
    var isSignedIn: Bool { _ = revision; return !(KeychainStore.get(Self.sessionKey) ?? "").isEmpty && !server.isEmpty }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.userKey) {
            user = try? JSONDecoder().decode(User.self, from: data)
        }
    }

    /// The account session, for requests to `server` only.
    func sessionToken(forServer base: String) -> String? {
        guard isSignedIn, SyncManager.normalize(base) == server else { return nil }
        return KeychainStore.get(Self.sessionKey)
    }

    // MARK: Sign in with Apple

    /// A random value for one sign-in. Apple puts its SHA-256 in the identity token, and the server
    /// checks it against the raw value, so a token can't be replayed.
    static func makeNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Completes a Sign in with Apple: the server verifies Apple's token and opens the account,
    /// then this iPhone's libraries on that server join it.
    func signIn(server rawServer: String, credential: ASAuthorizationAppleIDCredential, nonce: String) async throws {
        let base = SyncManager.normalize(rawServer)
        guard let tokenData = credential.identityToken, let identityToken = String(data: tokenData, encoding: .utf8) else {
            throw SyncManager.ServerError(message: "Apple didn't return a sign-in token. Try again.")
        }
        let code = credential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        // Apple gives the name only the first time someone signs in to the app.
        let name = credential.fullName.map { PersonNameComponentsFormatter.localizedString(from: $0, style: .default, options: []) } ?? ""
        let res = try await call(base: base, token: nil, path: "/api/auth/apple", method: "POST",
                                 json: ["identityToken": identityToken, "authorizationCode": code, "nonce": nonce, "name": name])
        guard let session = res["sessionToken"] as? String else { throw SyncManager.ServerError(message: "The server didn't open a session.") }
        KeychainStore.set(session, for: Self.sessionKey)
        UserDefaults.standard.set(base, forKey: Self.serverKey)
        UserDefaults.standard.set(credential.user, forKey: Self.appleUserKey)
        setUser(res["user"] as? [String: Any])
        libraries = Self.parseLibraries(res["libraries"])
        revision += 1
        await claimLocalLibraries()
    }

    /// Signs out if the Apple ID's link to Shelfback was removed (in the iPhone's Apple ID settings).
    func checkAppleCredential() async {
        guard isSignedIn, let id = UserDefaults.standard.string(forKey: Self.appleUserKey), !id.isEmpty else { return }
        let state = await withCheckedContinuation { (cont: CheckedContinuation<ASAuthorizationAppleIDProvider.CredentialState, Never>) in
            ASAuthorizationAppleIDProvider().getCredentialState(forUserID: id) { state, _ in cont.resume(returning: state) }
        }
        if state == .revoked { await signOut() }
    }

    // MARK: Libraries

    /// Reloads the account and its libraries from the server.
    func refresh() async {
        guard isSignedIn else { return }
        do {
            let res = try await call(path: "/api/account")
            setUser(res["user"] as? [String: Any])
            libraries = Self.parseLibraries(res["libraries"])
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// The library on this iPhone that's connected to a library on the account, if any.
    func localLibrary(for remote: RemoteLibrary, among local: [LibraryInfo]) -> LibraryInfo? {
        local.first { SyncManager.serverLibraryID(libraryID: $0.id) == remote.id && SyncManager.isConnected(libraryID: $0.id) }
    }

    /// True if a library on this iPhone is already on the account.
    func isOnAccount(_ libraryID: String) -> Bool {
        let sid = SyncManager.serverLibraryID(libraryID: libraryID)
        return !sid.isEmpty && libraries.contains { $0.id == sid }
    }

    /// Adds every library on this iPhone connected to the account's server to the account.
    func claimLocalLibraries() async {
        for info in LibraryManager.shared.libraries { try? await claim(libraryID: info.id) }
        await refresh()
    }

    /// Adds one connected library on this iPhone to the account.
    func claim(libraryID id: String) async throws {
        guard isSignedIn, SyncManager.isConnected(libraryID: id),
              SyncManager.normalize(SyncManager.serverURL(libraryID: id)) == server else { return }
        let res = try await call(path: "/api/account/libraries/claim", method: "POST",
                                 json: ["libraryToken": SyncManager.token(libraryID: id)])
        if let sid = res["libraryId"] as? String { SyncManager.setServerLibraryID(sid, libraryID: id) }
        libraries = Self.parseLibraries(res["libraries"])
    }

    /// Brings a library on the account onto this iPhone: a new, empty library is made here and
    /// connected to it, and its records and photos download when it's opened.
    @discardableResult
    func restore(_ remote: RemoteLibrary) async throws -> LibraryInfo {
        let res = try await call(path: "/api/account/libraries/\(remote.id)/token", method: "POST", json: ["kind": "device"])
        guard let token = res["token"] as? String else { throw SyncManager.ServerError(message: "The server didn't return a token.") }
        let info = LibraryManager.shared.create(name: remote.name)
        SyncManager.adopt(libraryID: info.id, server: server, token: token, serverLibraryID: remote.id, name: remote.name)
        return info
    }

    /// A code (valid ten minutes) and link that sign a browser in to every library on the account.
    func browserSignIn() async throws -> (code: String, url: URL?, expires: Date) {
        let res = try await call(path: "/api/account/login-codes", method: "POST", json: [:])
        let code = res["code"] as? String ?? ""
        let url = (res["url"] as? String).flatMap(URL.init(string:))
        let expires = Date(timeIntervalSince1970: ((res["expiresAt"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        return (code, url, expires)
    }

    // MARK: Signing out and deleting

    func signOut() async {
        if isSignedIn { _ = try? await call(path: "/api/account/logout", method: "POST", json: [:]) }
        clearLocal()
    }

    /// Deletes the account from the server. With `deleteLibraries`, its libraries and their photos
    /// are deleted from the server too, and the libraries here are disconnected (they stay on this
    /// iPhone). Without it, the libraries stay on the server and keep syncing.
    func deleteAccount(deleteLibraries: Bool) async throws {
        let onAccount = LibraryManager.shared.libraries.filter { isOnAccount($0.id) }
        _ = try await call(path: "/api/account", method: "DELETE", json: ["deleteLibraries": deleteLibraries])
        if deleteLibraries { for info in onAccount { SyncManager.dropConnection(libraryID: info.id) } }
        clearLocal()
    }

    private func clearLocal() {
        KeychainStore.set("", for: Self.sessionKey)
        UserDefaults.standard.removeObject(forKey: Self.userKey)
        UserDefaults.standard.removeObject(forKey: Self.appleUserKey)
        user = nil
        libraries = []
        lastError = nil
        revision += 1
    }

    // MARK: Helpers

    private func setUser(_ d: [String: Any]?) {
        guard let d else { return }
        let u = User(id: d["id"] as? String ?? "", name: d["name"] as? String ?? "", email: d["email"] as? String ?? "")
        user = u
        if let data = try? JSONEncoder().encode(u) { UserDefaults.standard.set(data, forKey: Self.userKey) }
    }

    private static func parseLibraries(_ v: Any?) -> [RemoteLibrary] {
        (v as? [[String: Any]] ?? []).compactMap { d in
            guard let id = d["libraryId"] as? String else { return nil }
            return RemoteLibrary(id: id, name: d["name"] as? String ?? "Library")
        }
    }

    private func call(path: String, method: String = "GET", json: [String: Any]? = nil) async throws -> [String: Any] {
        try await call(base: server, token: KeychainStore.get(Self.sessionKey), path: path, method: method, json: json)
    }

    private func call(base: String, token: String?, path: String, method: String, json: [String: Any]?) async throws -> [String: Any] {
        guard let url = URL(string: base + path) else { throw SyncManager.ServerError(message: "Invalid server address.") }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 401, token != nil, path.hasPrefix("/api/account") { clearLocal() }
        guard (200..<300).contains(status) else {
            throw SyncManager.ServerError(message: obj["error"] as? String ?? "The server returned an error (\(status)).")
        }
        return obj
    }
}
