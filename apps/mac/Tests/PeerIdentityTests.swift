import Foundation
import XCTest
@testable import TermRelay

final class PeerIdentityTests: XCTestCase {
    func testSignalSignatureMatchesServerEncodingAndExpires() throws {
        let identity = try PeerIdentity.load(account: "fixture", store: FixedPeerKeyStore())
        let grant = try XCTUnwrap(UUID(uuidString: "a4c99915-0604-45af-988f-51ec8c404e79"))
        let connection = try XCTUnwrap(UUID(uuidString: "bb664410-478a-436e-94cf-648026d161db"))
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let signal = try PeerSignal.make(grantID: grant, connectionID: connection, kind: .offer,
                                         sdp: "v=0\r\ns=test\r\n", identity: identity, now: now)

        XCTAssertEqual(identity.publicKey, "ypOsFwUYcHHWe4PH/w7+gQjo7EUwV113JoeTM9vavnw=")
        XCTAssertTrue(signal.isValid(publicKey: identity.publicKey, now: now))
        XCTAssertFalse(signal.isValid(publicKey: identity.publicKey, now: now.addingTimeInterval(61)))

        let serverFixture = PeerSignal(grantId: signal.grantId, connectionId: signal.connectionId, kind: .offer,
                                       issuedAt: 1_750_000_000_000, sdp: signal.sdp,
                                       signature: "jBekWLFR2PgnPsZPR/6J/drcwQ9+SMVCpqLi8miIaKex2O8hvguaHGWut1VwQqUxNQxdXIAVyj73F3Dht9DmBQ==")
        XCTAssertTrue(serverFixture.isValid(publicKey: identity.publicKey, now: now))

        let changed = PeerSignal(grantId: signal.grantId, connectionId: signal.connectionId, kind: .answer,
                                 issuedAt: signal.issuedAt, sdp: signal.sdp, signature: signal.signature)
        XCTAssertFalse(changed.isValid(publicKey: identity.publicKey, now: now))
    }
}

private struct FixedPeerKeyStore: CredentialStoring {
    func read(account: String) throws -> String? {
        XCTAssertEqual(account, "fixture.peer-signing-v1")
        return "BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ="
    }

    func write(_ value: String, account: String) throws { XCTFail("The stored device key should be reused") }
    func delete(account: String) throws { XCTFail("The stored device key should be reused") }
}
