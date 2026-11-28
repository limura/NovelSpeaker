import XCTest
@testable import NovelSpeaker

final class SupportRecipientTests: XCTestCase {
    private typealias Recipient = NovelSpeakerUtility.SupportRecipient

    private func withDefaults(_ check: (UserDefaults) async -> Void) async {
        let suite = "SupportRecipientTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("Missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        await check(defaults)
    }

    private func resolve(_ json: String?, defaults: UserDefaults) async -> String {
        await Recipient.resolve(defaults: defaults) {
            guard let json else { throw URLError(.notConnectedToInternet) }
            return Data(json.utf8)
        }
    }

    func testOnlineSwitchAndOfflineFallback() async {
        await withDefaults { defaults in
            let offline = await resolve(nil, defaults: defaults)
            XCTAssertEqual(offline, Recipient.defaultAddress)
            let first = await resolve(#"{"supportEmailAddress":"support+app@example.com"}"#, defaults: defaults)
            XCTAssertEqual(first, "support+app@example.com")
            let next = await resolve(#"{"supportEmailAddress":"second@example.org"}"#, defaults: defaults)
            XCTAssertEqual(next, "second@example.org")
            let failures: [String?] = [nil, "not JSON", "[]"]
            for failure in failures {
                let result = await resolve(failure, defaults: defaults)
                XCTAssertEqual(result, next)
            }
        }
    }

    func testValidConfigWithoutOverrideRestoresBuiltInRecipient() async {
        await withDefaults { defaults in
            let configs = [
                "{}",
                #"{"supportEmailAddress":null}"#,
                #"{"supportEmailAddress":12}"#,
                #"{"supportEmailAddress":""}"#,
                #"{"supportEmailAddress":"support@example.com,other@example.org"}"#,
                #"{"supportEmailAddress":"Support <support@example.com>"}"#,
                #"{"supportEmailAddress":"support@example.com?bcc=other@example.org"}"#,
                #"{"supportEmailAddress":"support@example.com\r\n"}"#
            ]
            for config in configs {
                _ = await resolve(#"{"supportEmailAddress":"support@example.com"}"#, defaults: defaults)
                let online = await resolve(config, defaults: defaults)
                let offline = await resolve(nil, defaults: defaults)
                XCTAssertEqual(online, Recipient.defaultAddress, config)
                XCTAssertEqual(offline, Recipient.defaultAddress, config)
            }
        }
    }
}
