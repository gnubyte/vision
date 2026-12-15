import XCTest
@testable import VisionHarnessCore

final class OneTimeCodeTests: XCTestCase {
    // RFC 6238 appendix B: the seed is ASCII "1234567890" repeated to the hash's size.
    private let sha1Seed = Data("12345678901234567890".utf8)
    private let sha256Seed = Data("12345678901234567890123456789012".utf8)
    private let sha512Seed = Data("1234567890123456789012345678901234567890123456789012345678901234".utf8)

    private let vectors: [(time: TimeInterval, sha1: String, sha256: String, sha512: String)] = [
        (59, "94287082", "46119246", "90693936"),
        (1_111_111_109, "07081804", "68084774", "25091201"),
        (1_111_111_111, "14050471", "67062674", "99943326"),
        (1_234_567_890, "89005924", "91819424", "93441116"),
        (2_000_000_000, "69279037", "90698825", "38618901"),
        (20_000_000_000, "65353130", "77737706", "47863826"),
    ]

    func testRFC6238Vectors() {
        let sha1 = OneTimeCode(secret: sha1Seed, digits: 8, algorithm: .sha1)
        let sha256 = OneTimeCode(secret: sha256Seed, digits: 8, algorithm: .sha256)
        let sha512 = OneTimeCode(secret: sha512Seed, digits: 8, algorithm: .sha512)
        for v in vectors {
            let date = Date(timeIntervalSince1970: v.time)
            XCTAssertEqual(sha1.code(at: date), v.sha1, "SHA1 at \(v.time)")
            XCTAssertEqual(sha256.code(at: date), v.sha256, "SHA256 at \(v.time)")
            XCTAssertEqual(sha512.code(at: date), v.sha512, "SHA512 at \(v.time)")
        }
    }

    func testRFC4226HOTPVectorsAndSixDigits() {
        // RFC 4226 appendix D, six digits, counters 0…9.
        let expected = ["755224", "287082", "359152", "969429", "338314", "254676", "287922", "162583", "399871", "520489"]
        for (counter, code) in expected.enumerated() {
            XCTAssertEqual(OneTimeCode.code(secret: sha1Seed, counter: UInt64(counter), digits: 6, algorithm: .sha1), code)
        }
    }

    func testCountdown() {
        let code = OneTimeCode(secret: sha1Seed)
        XCTAssertEqual(code.secondsRemaining(at: Date(timeIntervalSince1970: 60)), 30)
        XCTAssertEqual(code.secondsRemaining(at: Date(timeIntervalSince1970: 59)), 1)
        XCTAssertEqual(code.secondsRemaining(at: Date(timeIntervalSince1970: 75)), 15)
        // The code holds for the whole period.
        XCTAssertEqual(code.code(at: Date(timeIntervalSince1970: 60)), code.code(at: Date(timeIntervalSince1970: 89)))
    }

    func testBase32RoundTrip() {
        XCTAssertEqual(Base32.decode("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), sha1Seed)
        XCTAssertEqual(Base32.decode("gezd gnbv gy3t qojq gezd gnbv gy3t qojq"), sha1Seed)
        XCTAssertEqual(Base32.encode(sha1Seed), "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        XCTAssertEqual(Base32.decode("MZXW6==="), Data("foo".utf8))
        XCTAssertEqual(Base32.encode(Data("foo".utf8)), "MZXW6")
        XCTAssertNil(Base32.decode("not base32!"))
    }

    func testParsesOtpauthURI() throws {
        let code = try XCTUnwrap(OneTimeCode("otpauth://totp/Example%20Co:alice@example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example%20Co&digits=8&period=60&algorithm=SHA256"))
        XCTAssertEqual(code.secret, sha1Seed)
        XCTAssertEqual(code.issuer, "Example Co")
        XCTAssertEqual(code.account, "alice@example.com")
        XCTAssertEqual(code.digits, 8)
        XCTAssertEqual(code.period, 60)
        XCTAssertEqual(code.algorithm, .sha256)

        // Defaults, issuer only in the label.
        let plain = try XCTUnwrap(OneTimeCode("otpauth://totp/Site:bob?secret=GEZDGNBVGY3TQOJQ"))
        XCTAssertEqual(plain.issuer, "Site")
        XCTAssertEqual(plain.account, "bob")
        XCTAssertEqual(plain.digits, 6)
        XCTAssertEqual(plain.period, 30)
        XCTAssertEqual(plain.algorithm, .sha1)

        // What the vault stores reads back the same.
        XCTAssertEqual(OneTimeCode(code.uri), code)
        XCTAssertEqual(OneTimeCode(plain.uri), plain)
    }

    func testRefusesWhatItCannotUse() {
        XCTAssertNil(OneTimeCode("otpauth://hotp/Site:bob?secret=GEZDGNBVGY3TQOJQ&counter=1"))
        XCTAssertNil(OneTimeCode("otpauth://totp/Site:bob?secret=%21%21"))
        XCTAssertNil(OneTimeCode("otpauth://totp/Site:bob"))
        XCTAssertNil(OneTimeCode("otpauth://totp/Site:bob?secret=GEZDGNBVGY3TQOJQ&algorithm=MD5"))
        XCTAssertNil(OneTimeCode("otpauth://totp/Site:bob?secret=GEZDGNBVGY3TQOJQ&digits=4"))
        XCTAssertNil(OneTimeCode(""))
        // A bare base32 secret is accepted.
        XCTAssertEqual(OneTimeCode("GEZD GNBV GY3T QOJQ")?.secret, Data("1234567890".utf8))
    }
}
