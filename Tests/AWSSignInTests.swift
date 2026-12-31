import XCTest
@testable import Pitwall

/// AWS sign-in from the phone: which sessions exist, what the CLI printed, and what the phone gets.
final class AWSSignInTests: XCTestCase {
    private let config = """
    [default]
    region = sa-east-1
    # a comment = ignored
    [sso-session work]
    sso_start_url = https://work.awsapps.com/start
    sso_region = sa-east-1

    [profile work-staging]
    sso_session = work
    sso_account_id = 1
    [profile work-production]
    sso_session=work
    [profile "old one"]
    sso_start_url = https://old.awsapps.com/start
    [profile keys]
    region = us-east-1
    """

    // What aws-cli 2.34 prints with --use-device-code --no-browser.
    private let output = """
    Browser will not be automatically opened.
    Please visit the following URL:

    https://work.awsapps.com/start/#/device

    Then enter the code:

    ABCD-EFGH

    Alternatively, you may visit the following URL which will autofill the code upon loading:
    https://work.awsapps.com/start/#/device?user_code=ABCD-EFGH

    """

    func testTargets() {
        let t = AWSSignIn.targets(in: config)
        XCTAssertEqual(t, [.init(name: "work", kind: .session, profiles: ["work-staging", "work-production"], portal: URL(string: "https://work.awsapps.com/start")),
                           .init(name: "old one", kind: .profile, profiles: ["old one"], portal: URL(string: "https://old.awsapps.com/start"))])
        XCTAssertEqual(t.map(\.argument), ["--sso-session=work", "--profile=old one"])
        XCTAssertTrue(AWSSignIn.targets(in: "").isEmpty)
    }

    func testResolve() throws {
        let t = AWSSignIn.targets(in: config)
        XCTAssertEqual(try AWSSignIn.resolve("work", in: t).get().name, "work")
        XCTAssertEqual(try AWSSignIn.resolve("work-staging", in: t).get().name, "work", "a profile means its session")
        XCTAssertThrowsError(try AWSSignIn.resolve("", in: t).get(), "two to pick from")
        XCTAssertThrowsError(try AWSSignIn.resolve("--endpoint-url=https://evil", in: t).get(), "only what's in the config")
        XCTAssertEqual(try AWSSignIn.resolve(nil, in: [t[0]]).get().name, "work")
        XCTAssertThrowsError(try AWSSignIn.resolve(nil, in: []).get())
    }

    func testLink() {
        let l = AWSSignIn.link(in: output)
        XCTAssertEqual(l?.code, "ABCD-EFGH")
        XCTAssertEqual(l?.url.absoluteString, "https://work.awsapps.com/start/#/device?user_code=ABCD-EFGH")
        XCTAssertNil(AWSSignIn.link(in: String(output.dropLast(4))), "half a line isn't a link yet")
        XCTAssertNil(AWSSignIn.link(in: "http://x.test/?user_code=ABCD-EFGH\n"), "https only")
    }

    /// What aws-cli prints since AWS moved the page: no code in the link.
    func testLinkWithoutTheCode() {
        let page = "https://sa-east-1.signin.aws/platform/authorize?request_uri=urn%3Aietf%3Aparams%3Aoauth%3Arequest_uri%3AAAAA-b_c&identitystore_id=d-1"
        let output = "Browser will not be automatically opened.\nPlease visit the following URL:\n\n\(page)&first=1\n\nThen enter the code:\n\nWXYZ-1234\n\nAlternatively, you may visit the following URL which will autofill the code upon loading:\n\(page)\n"
        XCTAssertEqual(AWSSignIn.link(in: output)?.code, "WXYZ-1234")
        XCTAssertEqual(AWSSignIn.link(in: output)?.url.absoluteString, page)
        XCTAssertNil(AWSSignIn.link(in: String(output.dropLast())), "the link's line isn't complete yet")
        XCTAssertNil(AWSSignIn.link(in: "Please visit:\n\(page)\n"), "no code, nothing to match")
    }

    func testSuggested() {
        let t = AWSSignIn.targets(in: config)
        let names = { (s: String) in AWSSignIn.suggested(in: s, targets: t).map(\.name) }
        XCTAssertEqual(names("The login expired. Please run this:\n\n! aws sso login --sso-session work\n\nThen I'll go on."), ["work"])
        XCTAssertEqual(names("```sh\naws sso login --profile work-staging\n```"), ["work"], "a profile means its session")
        XCTAssertEqual(names("Run `! aws sso login --sso-session=work` and tell me."), ["work"])
        XCTAssertEqual(names("AWS_PROFILE=work-staging aws sso login"), ["work"])
        XCTAssertEqual(names("aws sso login --sso-session work --use-device-code --no-browser"), ["work"])
        XCTAssertEqual(names("  aws sso login"), ["work", "old one"], "no name: any of them")
        XCTAssertEqual(names("aws sso login --profile nope"), [])
        XCTAssertEqual(names("Normally aws sso login finishes on a localhost page."), [], "a mention isn't a request")
        XCTAssertEqual(names("Nothing to do with it."), [])
    }

    func testMessage() {
        var a = AWSSignIn.Attempt(target: .init(name: "work", kind: .session, profiles: ["work-staging"]), who: "Claude · <b>x</b>")
        a.status = .waiting
        a.code = "ABCD-EFGH"
        a.url = URL(string: "https://work.awsapps.com/start/#/device?user_code=ABCD-EFGH")
        let html = AwayFormat.telegramHTML(AWSSignIn.message(a))
        XCTAssertTrue(html.contains("ABCD-EFGH"))
        XCTAssertFalse(html.contains("<b>x</b>"), "names are escaped")
        XCTAssertEqual(AWSSignIn.buttons(a, miniApp: nil).first?.first?.url, a.url?.absoluteString)
        XCTAssertEqual(AWSSignIn.buttons(a, miniApp: URL(string: "https://x.trycloudflare.com/")).first?.first?.webApp, "https://x.trycloudflare.com/?sheet=aws")
        a.target.portal = URL(string: "https://work.awsapps.com/start")
        XCTAssertEqual(AWSSignIn.buttons(a, miniApp: nil).first?.map(\.url), [a.target.portal?.absoluteString, a.url?.absoluteString], "log in, then approve")
        XCTAssertTrue(AWSSignIn.message(a).contains("1. Log in"))
        a.status = .failed
        a.error = "The code expired before it was approved"
        XCTAssertEqual(AWSSignIn.buttons(a, miniApp: nil).first?.first?.data, "s|go|work")
        XCTAssertTrue(AWSSignIn.report(a).contains("didn't finish"))
        a.status = .done
        XCTAssertTrue(AWSSignIn.buttons(a, miniApp: nil).isEmpty)
        XCTAssertTrue(AWSSignIn.report(a).contains("work-staging"))
    }
}
