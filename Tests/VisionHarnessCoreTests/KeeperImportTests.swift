import XCTest
@testable import VisionHarnessCore

/// Parsing Keeper exports and importing them into the vault. Every value in the
/// fixtures is made up; the TOTP secret is RFC 6238's test seed.
final class KeeperImportTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("keeper-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    /// RFC 6238's SHA-1 seed in base32.
    private let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

    private var fixture: String {
        #"""
        {
          "shared_folders": [{"path": "Team", "manage_users": false, "manage_records": false}],
          "records": [
            {
              "uid": "a1",
              "title": "GitHub (work)",
              "login": "octo@example.com",
              "password": "fake-pass-1",
              "login_url": "https://github.com/login",
              "notes": "Recovery codes are in the safe.",
              "custom_fields": {
                "$oneTimeCode::1": "otpauth://totp/GitHub:octo@example.com?secret=\#(seed)&issuer=GitHub",
                "$text:Recovery email::1": "backup@example.com"
              },
              "folders": [{"folder": "Work\\Dev"}],
              "$type": "login"
            },
            {
              "title": "Keeper",
              "login": "me@example.com",
              "password": "fake-pass-2",
              "custom_fields": {"TFC:Keeper": "otpauth://totp/Keeper:me@example.com?secret=\#(seed)&algorithm=SHA256&digits=8"},
              "folders": [{"shared_folder": "Team", "folder": "Admin"}]
            },
            {
              "title": "Bank card",
              "notes": "PIN in the other record",
              "$type": "bankCard"
            },
            {
              "title": "Typed record",
              "$type": "login",
              "fields": [
                {"type": "login", "value": ["typed-user"]},
                {"type": "password", "value": ["fake-pass-3"]},
                {"type": "url", "value": ["https://typed.example.com"]},
                {"type": "oneTimeCode", "value": ["otpauth://totp/Typed:typed-user?secret=\#(seed)&algorithm=SHA512&period=60"]},
                {"type": "fileRef", "value": ["ignored-uid"]}
              ],
              "custom": [{"type": "text", "label": "Account number", "value": ["42"]}]
            },
            {
              "title": "Authenticator only",
              "custom_fields": {"$oneTimeCode::1": "otpauth://totp/Solo:solo?secret=\#(seed)"}
            },
            {
              "title": "Broken code",
              "login": "x",
              "password": "fake-pass-4",
              "custom_fields": {"$oneTimeCode::1": "otpauth://hotp/Old:x?secret=\#(seed)&counter=3"}
            },
            {
              "title": "GitHub (work)",
              "login": "octo@example.com",
              "password": "fake-pass-1",
              "login_url": "https://github.com/login",
              "custom_fields": {"$oneTimeCode::1": "otpauth://totp/GitHub:octo@example.com?secret=\#(seed)&issuer=GitHub"}
            }
          ]
        }
        """#
    }

    // MARK: Parsing

    func testParsesClassicAndTypedJSON() throws {
        let parsed = try KeeperImport.parse(Data(fixture.utf8))
        XCTAssertEqual(parsed.records.map(\.title),
                       ["GitHub (work)", "Keeper", "Typed record", "Authenticator only", "Broken code", "GitHub (work)"])
        XCTAssertEqual(parsed.skipped, [KeeperImport.Skipped(title: "Bank card", reason: "no password or one-time code")])
        XCTAssertEqual(parsed.unreadableCodes, 1)

        let github = parsed.records[0]
        XCTAssertEqual(github.username, "octo@example.com")
        XCTAssertEqual(github.password, "fake-pass-1")
        XCTAssertEqual(github.url, "https://github.com/login")
        XCTAssertEqual(github.folder, "Work/Dev")
        XCTAssertEqual(github.recordType, "login")
        XCTAssertEqual(github.notes, "Recovery codes are in the safe.\n\nRecovery email: backup@example.com")
        XCTAssertEqual(github.oneTimeCode?.issuer, "GitHub")
        XCTAssertEqual(github.oneTimeCode?.secret, Data("12345678901234567890".utf8))
        XCTAssertEqual(github.oneTimeCode?.code(at: Date(timeIntervalSince1970: 59)), "287082")

        let keeper = parsed.records[1]
        XCTAssertEqual(keeper.folder, "Team/Admin")
        XCTAssertEqual(keeper.oneTimeCode?.algorithm, .sha256)
        XCTAssertEqual(keeper.oneTimeCode?.digits, 8)
        XCTAssertNil(keeper.notes)

        let typed = parsed.records[2]
        XCTAssertEqual(typed.username, "typed-user")
        XCTAssertEqual(typed.password, "fake-pass-3")
        XCTAssertEqual(typed.url, "https://typed.example.com")
        XCTAssertEqual(typed.oneTimeCode?.algorithm, .sha512)
        XCTAssertEqual(typed.oneTimeCode?.period, 60)
        XCTAssertEqual(typed.notes, "Account number: 42")

        XCTAssertEqual(parsed.records[3].password, "")
        XCTAssertNotNil(parsed.records[3].oneTimeCode)
        XCTAssertNil(parsed.records[4].oneTimeCode)
    }

    func testTopLevelArrayAndBadInput() throws {
        let parsed = try KeeperImport.parse(Data(#"[{"title":"A","password":"p"}]"#.utf8))
        XCTAssertEqual(parsed.records.map(\.title), ["A"])
        XCTAssertThrowsError(try KeeperImport.parse(Data(#"{"something":"else"}"#.utf8))) {
            XCTAssertEqual($0 as? KeeperImport.ImportError, .unreadable)
        }
        XCTAssertThrowsError(try KeeperImport.parse(Data(#"{"records":[]}"#.utf8))) {
            XCTAssertEqual($0 as? KeeperImport.ImportError, .noRecords)
        }
    }

    func testParsesCSV() throws {
        let csv = """
        Work\\Dev,"Mail, personal",me@example.com,"fake ""quoted"" pass",https://mail.example.com,"line one
        line two",Team,TFC:Keeper,otpauth://totp/Mail:me?secret=\(seed),PIN,1234
        ,Plain,user,fake-pass,,,,
        ,Empty,user,,,,,

        """
        let parsed = try KeeperImport.parse(Data(csv.utf8))
        XCTAssertEqual(parsed.records.count, 2)
        let mail = parsed.records[0]
        XCTAssertEqual(mail.title, "Mail, personal")
        XCTAssertEqual(mail.password, #"fake "quoted" pass"#)
        XCTAssertEqual(mail.folder, "Team/Work/Dev")
        XCTAssertEqual(mail.notes, "line one\nline two\n\nPIN: 1234")
        XCTAssertNotNil(mail.oneTimeCode)
        XCTAssertEqual(parsed.records[1].title, "Plain")
        XCTAssertEqual(parsed.skipped.map(\.title), ["Empty"])
    }

    func testLoadParsesTheFileAndLeavesItAlone() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("keeper.json")
        try Data(fixture.utf8).write(to: file)
        let parsed = try KeeperImport.load(from: file)
        XCTAssertEqual(parsed.records.count, 6)
        // The file itself is left alone; only the in-memory copy is wiped.
        XCTAssertEqual(try Data(contentsOf: file), Data(fixture.utf8))
    }

    // MARK: Planning and importing

    func testPlanFindsDuplicatesAndConflicts() throws {
        let vault = CredentialVault(directory: dir, store: MemoryBlobStore())
        // Same password, login and site (the name its title gives) as the Keeper record, with its
        // one-time code already → duplicate.
        _ = try vault.add(name: "Keeper", value: "fake-pass-2", kind: .password, username: "me@example.com",
                          oneTimeCode: OneTimeCode(seed))
        // Same name as "Typed record" but a different secret → conflict.
        let clash = try vault.add(name: "Typed_record", value: "something-else")

        let parsed = try KeeperImport.parse(Data(fixture.utf8))
        let plan = VaultImportPlan(records: parsed.records, existing: vault.all)
        XCTAssertEqual(plan.items.map(\.name),
                       ["GitHub_work", "Keeper", "Typed_record", "Authenticator_only", "Broken_code", "GitHub (work)"])
        XCTAssertEqual(plan.newCount, 3)
        XCTAssertEqual(plan.duplicates.map(\.status), [.duplicate(of: "Keeper"), .duplicate(of: "GitHub (work)")])
        XCTAssertEqual(plan.conflicts.map(\.status), [.conflict(existingID: clash.id, existingName: "Typed_record")])

        XCTAssertEqual(plan.drafts(policy: .skip, access: .ask).map(\.name), ["GitHub_work", "Authenticator_only", "Broken_code"])
        XCTAssertEqual(plan.drafts(policy: .keepBoth, access: .ask).map(\.name),
                       ["GitHub_work", "Typed_record_2", "Authenticator_only", "Broken_code"])
        let replace = plan.drafts(policy: .replace, access: .ask)
        XCTAssertEqual(replace.map(\.name), ["GitHub_work", "Typed_record", "Authenticator_only", "Broken_code"])
        XCTAssertEqual(replace[1].replacing, clash.id)
        XCTAssertEqual(plan.withCodeCount(policy: .skip), 2)
        XCTAssertEqual(plan.withCodeCount(policy: .replace), 3)
    }

    func testAReusedPasswordOnAnotherSiteIsNotADuplicate() throws {
        let vault = CredentialVault(directory: dir, store: MemoryBlobStore())
        _ = try vault.add(name: "Netflix", value: "reused-pass", kind: .password, username: "me@example.com")
        let records = [ImportedCredential(title: "Hulu", username: "me@example.com", password: "reused-pass"),
                       ImportedCredential(title: "Netflix", username: "me@example.com", password: "reused-pass")]
        let plan = VaultImportPlan(records: records, existing: vault.all)
        XCTAssertEqual(plan.items.map(\.status), [.new, .duplicate(of: "Netflix")])
    }

    func testTheSameLoginWithoutItsCodeIsAConflictNotADuplicate() throws {
        let vault = CredentialVault(directory: dir, store: MemoryBlobStore())
        let old = try vault.add(name: "Mail", value: "pass", kind: .password, username: "me", url: "https://mail.example.com")
        let code = try XCTUnwrap(OneTimeCode(seed))
        let records = [ImportedCredential(title: "Webmail", username: "me", password: "pass",
                                          url: "https://mail.example.com", oneTimeCode: code)]
        let plan = VaultImportPlan(records: records, existing: vault.all)
        XCTAssertEqual(plan.items.map(\.status), [.conflict(existingID: old.id, existingName: "Mail")])
        let replace = plan.drafts(policy: .replace, access: .ask)
        XCTAssertEqual(replace.map(\.name), ["Mail"])
        XCTAssertEqual(replace.first?.replacing, old.id)
        try vault.addAll(replace)
        XCTAssertEqual(try vault.oneTimeCode(for: old.id), code)
    }

    func testImportStoresCodesAndNotesInTheKeychainOnly() throws {
        let store = MemoryBlobStore()
        let vault = CredentialVault(directory: dir, store: store)
        let clash = try vault.add(name: "Typed_record", value: "old-value")
        let parsed = try KeeperImport.parse(Data(fixture.utf8))
        let plan = VaultImportPlan(records: parsed.records, existing: vault.all)
        let added = try vault.addAll(plan.drafts(policy: .replace, access: .ask))
        XCTAssertEqual(added.count, 5)
        XCTAssertEqual(vault.all.count, 5)   // "Typed_record" replaced in place

        let github = try XCTUnwrap(vault.entry(named: "GitHub_work"))
        XCTAssertEqual(github.kind, .password)
        XCTAssertEqual(github.access, .ask)
        XCTAssertEqual(github.folder, "Work/Dev")
        XCTAssertEqual(github.tags, ["keeper"])
        XCTAssertTrue(github.hasOneTimeCode)
        XCTAssertTrue(github.hasNotes)
        XCTAssertEqual(try vault.value(for: github.id), "fake-pass-1")
        XCTAssertEqual(try vault.oneTimeCode(for: github.id)?.code(at: Date(timeIntervalSince1970: 59)), "287082")
        XCTAssertEqual(try vault.notes(for: github.id), "Recovery codes are in the safe.\n\nRecovery email: backup@example.com")

        let typed = try XCTUnwrap(vault.entry(named: "Typed_record"))
        XCTAssertEqual(typed.id, clash.id)
        XCTAssertEqual(try vault.value(for: typed.id), "fake-pass-3")

        let solo = try XCTUnwrap(vault.entry(named: "Authenticator_only"))
        XCTAssertEqual(solo.fingerprint, "")
        XCTAssertEqual(solo.kind, .other)
        XCTAssertEqual(vault.lookup("Authenticator_only"), .missing)

        // Secrets never reach vault.json; the search the agent runs never sees them.
        let metadata = try String(contentsOf: dir.appendingPathComponent("vault.json"), encoding: .utf8)
        for secret in ["fake-pass-1", seed, "Recovery codes", "backup@example.com"] {
            XCTAssertFalse(metadata.contains(secret), "\(secret) leaked into the metadata")
        }
        XCTAssertTrue(vault.search("recovery").isEmpty)
        XCTAssertEqual(vault.search("work/dev").map(\.name), ["GitHub_work"])

        // Deleting removes the code and notes too.
        try vault.delete(id: github.id)
        XCTAssertNil(try vault.oneTimeCode(for: github.id))
        XCTAssertNil(try vault.notes(for: github.id))
    }

    func testSetAndClearCodeAndNotes() throws {
        let vault = CredentialVault(directory: dir, store: MemoryBlobStore())
        let entry = try vault.add(name: "SITE", value: "pw-123456")
        try vault.setOneTimeCode(OneTimeCode(seed), for: entry.id)
        try vault.setNotes("  ", for: entry.id)
        XCTAssertTrue(vault.entry(named: "SITE")!.hasOneTimeCode)
        XCTAssertFalse(vault.entry(named: "SITE")!.hasNotes)
        try vault.setNotes("security answer", for: entry.id)
        XCTAssertEqual(try vault.notes(for: entry.id), "security answer")
        // Editing the details doesn't drop the flags.
        var edited = vault.entry(named: "SITE")!
        edited.description = "changed"
        edited.hasOneTimeCode = false
        try vault.update(edited)
        XCTAssertTrue(vault.entry(named: "SITE")!.hasOneTimeCode)
        try vault.setOneTimeCode(nil, for: entry.id)
        XCTAssertFalse(vault.entry(named: "SITE")!.hasOneTimeCode)
        XCTAssertNil(try vault.oneTimeCode(for: entry.id))

        // An authenticator-only entry can't lose its code (it would hold nothing).
        let solo = try vault.add(name: "SOLO", value: "", oneTimeCode: OneTimeCode(seed))
        XCTAssertThrowsError(try vault.setOneTimeCode(nil, for: solo.id)) { XCTAssertEqual($0 as? VaultError, .emptyValue) }
        XCTAssertThrowsError(try vault.add(name: "NOTHING", value: "")) { XCTAssertEqual($0 as? VaultError, .emptyValue) }
    }

    func testOldMetadataStillLoads() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = #"[{"id":"x1","name":"OLD_KEY","kind":"apiKey","description":"","tags":[],"fingerprint":"sha256:000000000000","access":"allowed","createdAt":0,"updatedAt":0,"useCount":2}]"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("vault.json"))
        let vault = CredentialVault(directory: dir, store: MemoryBlobStore())
        let entry = try XCTUnwrap(vault.entry(named: "OLD_KEY"))
        XCTAssertNil(entry.folder)
        XCTAssertFalse(entry.hasOneTimeCode)
        XCTAssertFalse(entry.hasNotes)
        XCTAssertEqual(entry.useCount, 2)
    }

    func testUsableNames() {
        XCTAssertEqual(CredentialVault.usableName(from: "GitHub (work)", taken: []), "GitHub_work")
        XCTAssertEqual(CredentialVault.usableName(from: "a  b//c", taken: []), "a_b_c")
        XCTAssertEqual(CredentialVault.usableName(from: "!!!", taken: [], fallback: "X"), "X")
        XCTAssertEqual(CredentialVault.usableName(from: "Mail", taken: ["mail", "mail_2"]), "Mail_3")
        XCTAssertTrue(CredentialVault.isValidName(CredentialVault.usableName(from: String(repeating: "long ", count: 40), taken: [])))
        // Placeholders only match ASCII names.
        XCTAssertEqual(CredentialVault.usableName(from: "Café Crème", taken: []), "Cafe_Creme")
        let other = CredentialVault.usableName(from: "Банк", taken: [])
        XCTAssertFalse(VaultPlaceholders.names(in: "{{vault:\(other)}}").isEmpty, other)
    }
}
