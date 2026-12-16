import CryptoKit
import Foundation

struct PeerWorkspace: Codable, Sendable, Equatable {
    let id: String
    let name: String
}

struct PeerEnrollment: Codable, Sendable, Equatable {
    let publicKey: String
    let workspaces: [PeerWorkspace]
    let hostingEnabled: Bool
}

struct PeerGrant: Decodable, Identifiable, Sendable {
    struct Device: Decodable, Sendable {
        let id: String
        let name: String
        let publicKey: String
    }

    let id: String
    let workspaceId: String
    let workspaceName: String
    let controller: Device
    let host: Device
    var allowInternet: Bool? = nil
}

struct PeerAuthorizationSnapshot: Decodable, Sendable {
    let grants: [PeerGrant]
}

struct PeerSignal: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case offer, answer }

    let grantId: String
    let connectionId: String
    let kind: Kind
    let issuedAt: Int64
    let sdp: String
    let signature: String

    static func make(grantID: UUID, connectionID: UUID, kind: Kind, sdp: String,
                     identity: PeerIdentity, now: Date = .now) throws -> Self {
        let grant = grantID.uuidString.lowercased()
        let connection = connectionID.uuidString.lowercased()
        let timestamp = Int64(now.timeIntervalSince1970 * 1_000)
        let signature = try identity.key.signature(for: signingInput(grant, connection, kind, timestamp, sdp))
        return Self(grantId: grant, connectionId: connection, kind: kind, issuedAt: timestamp,
                    sdp: sdp, signature: signature.base64EncodedString())
    }

    func isValid(publicKey: String, now: Date = .now) -> Bool {
        let age = (now.timeIntervalSince1970 * 1_000) - Double(issuedAt)
        guard abs(age) <= 60_000,
              let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = Data(base64Encoded: signature) else { return false }
        return key.isValidSignature(signature, for: Self.signingInput(grantId, connectionId, kind, issuedAt, sdp))
    }

    private static func signingInput(_ grant: String, _ connection: String, _ kind: Kind,
                                     _ issuedAt: Int64, _ sdp: String) -> Data {
        Data(["termrelay-peer-signal-v1", grant, connection, kind.rawValue, String(issuedAt), sdp].joined(separator: "\n").utf8)
    }
}

struct PeerIdentity: Sendable {
    fileprivate let key: Curve25519.Signing.PrivateKey

    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    static func load(account: String, store: any CredentialStoring) throws -> Self {
        let keyAccount = account + ".peer-signing-v1"
        if let stored = try store.read(account: keyAccount) {
            guard let data = Data(base64Encoded: stored) else { throw CocoaError(.fileReadCorruptFile) }
            return Self(key: try Curve25519.Signing.PrivateKey(rawRepresentation: data))
        }
        let key = Curve25519.Signing.PrivateKey()
        try store.write(key.rawRepresentation.base64EncodedString(), account: keyAccount)
        return Self(key: key)
    }
}
