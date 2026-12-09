import Foundation

// MARK: - AuthRepositoryImpl (Data)
// Encrypts the payload when secure mode is on, calls the initialize endpoint,
// and maps the DTO to a domain TyradsLoginResult.

final class TyradsAuthRepositoryImpl: TyradsAuthRepository {
    private let network: TyradsNetworkClient
    private let session: TyradsSessionStore

    init(network: TyradsNetworkClient = TyradsNetworkManager.shared,
         session: TyradsSessionStore = .shared) {
        self.network = network
        self.session = session
    }

    func initialize(payload: [String: Any]) async throws -> TyradsLoginResult {
        let body: [String: Any]
        if session.isSecure, let encryptor = try? TyradsAESEncrypt(encryptionKey: session.encryptionKey) {
            body = try encryptor.encryptAESGCM(payload)
        } else {
            body = payload
        }

        let data: Data
        do {
            data = try await network.requestData(
                endpoint: TyradsEndpointNames.initialize,
                method: "POST",
                body: body,
                queryParams: nil
            )
        } catch let NetworkError.httpError(statusCode, errorData) {
            // A blocked user still receives a token — rescue it so the webview
            // can open and the web app can render its blocked page, instead of
            // being hard-failed on the 403.
            if let result = blockedResult(from: errorData, payload: payload) {
                return result
            }
            throw NetworkError.httpError(statusCode: statusCode, data: errorData)
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(TyradsInitResponse.self, from: data)

        return TyradsLoginResult(
            token: response.data.token,
            publisherUserId: response.data.accountInfo.publisherUserId,
            newRegisteredUser: response.data.newRegisteredUser,
            mainColorHex: response.data.appInfo.mainColor,
            headerColorHex: response.data.appInfo.headerColor,
            premiumColorHex: response.data.appInfo.premiumColor,
            accessBlocked: false
        )
    }

    /// Maps a 403 "blocked" error body to a usable (flagged) login result when
    /// it carries a token; returns nil for any other error so the caller rethrows.
    private func blockedResult(from data: Data?, payload: [String: Any]) -> TyradsLoginResult? {
        guard let data,
              let blocked = try? JSONDecoder().decode(TyradsBlockedResponse.self, from: data),
              blocked.data.accessStatus == "blocked" || blocked.errorCode == "ES1014",
              let token = blocked.data.token, !token.isEmpty
        else { return nil }

        // The blocked body omits appInfo, but the publisher colors are still
        // carried inside the JWT token's payload (data.publisherApp), so read
        // them from there. Falls back to "" (handled by the color defaults in
        // Tyrads.loginUser) when the token can't be decoded.
        let colors = colorsFromToken(token)
        return TyradsLoginResult(
            token: token,
            publisherUserId: payload["publisherUserId"] as? String ?? "",
            newRegisteredUser: false,
            mainColorHex: colors.main,
            headerColorHex: colors.header,
            premiumColorHex: colors.premium,
            accessBlocked: true
        )
    }

    /// Decodes a JWT token's base64url-encoded payload and reads the publisher
    /// theme colors from `data.publisherApp`. Returns empty strings when the
    /// token is malformed or the colors are absent.
    private func colorsFromToken(_ token: String) -> (main: String, header: String, premium: String) {
        let empty = (main: "", header: "", premium: "")
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return empty }

        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let payloadData = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let publisherApp = (json["data"] as? [String: Any])?["publisherApp"] as? [String: Any]
        else { return empty }

        return (
            main: publisherApp["mainColor"] as? String ?? "",
            header: publisherApp["headerColor"] as? String ?? "",
            premium: publisherApp["premiumColor"] as? String ?? ""
        )
    }

    func updateUser(payload: [String: Any]) async throws {
        var body = payload
        if session.isSecure, let encryptor = try? TyradsAESEncrypt(encryptionKey: session.encryptionKey) {
            body = try encryptor.encryptAESGCM(payload)
        }

        _ = try await network.requestData(
            endpoint: TyradsEndpointNames.updateUser,
            method: "POST",
            body: body,
            queryParams: nil
        )
    }
}
