import XCTest
@testable import YapCore

/// What a QR code in the camera is taken for, where a UPI payment is sent, and how long a code is
/// offered. Codes are made by strangers: most of this is about what is refused.
final class YapQRCodeAndUPITests: XCTestCase {
    private let merchant = "upi://pay?pa=cafe.coffee@okaxis&pn=Cafe%20Coffee&mc=5814&tr=ORD%2F42&tn=Table%204&am=180.00&cu=INR&sign=MEQC+a/b=="

    private func payload(_ text: String, line: UInt = #line) throws -> YapUPIPayload {
        try XCTUnwrap(YapUPIPayload(text), text, line: line)
    }

    private func canOpen(_ schemes: String...) -> (URL) -> Bool {
        { schemes.contains($0.scheme ?? "") }
    }

    private func assertText(_ text: String, line: UInt = #line) {
        XCTAssertEqual(YapQRCodeAction(scanned: text), .plainText(text), text, line: line)
    }

    // MARK: - Reading a UPI Code

    func testAMerchantsCodeIsRead() throws {
        let code = try payload(merchant)
        XCTAssertEqual(code.kind, .pay)
        XCTAssertEqual(code.payeeAddress, "cafe.coffee@okaxis")
        XCTAssertEqual(code.payeeName, "Cafe Coffee")
        XCTAssertEqual(code.amount, 180)
        XCTAssertEqual(code.currency, "INR")
        XCTAssertEqual(code.note, "Table 4")
        XCTAssertEqual(YapQRCodeAction(scanned: merchant), .upi(code))
        XCTAssertEqual(YapQRCodeAction(scanned: merchant).title, "Pay Cafe Coffee · ₹180")
        // Apart, so that the pill can cut a long name short and never the amount.
        XCTAssertEqual(YapQRCodeAction(scanned: merchant).name, "Pay Cafe Coffee")
        XCTAssertEqual(YapQRCodeAction(scanned: merchant).amountLabel, "₹180")
    }

    func testAPersonsCodeNeedsNoMoreThanTheID() throws {
        let code = try payload(" UPI://PAY/?pa=merchant%40okaxis\n")
        XCTAssertEqual(code.payeeAddress, "merchant@okaxis")
        XCTAssertNil(code.payeeName)
        XCTAssertNil(code.amount)
        XCTAssertEqual(code.currency, "INR")
        XCTAssertEqual(YapQRCodeAction.upi(code).title, "Pay merchant@okaxis")
        XCTAssertEqual(YapQRCodeAction.upi(code).subtitle(upiApp: .googlePay), "Open in Google Pay")
    }

    func testOnlyAPaymentToSomebodyIsOne() {
        for text in [
            "upi://pay", "upi://pay?", "upi://pay?pn=Cafe", "upi://pay?pa=", "upi://pay?pa=cafe", "upi://pay?pa=@okaxis",
            "upi://pay?pa=cafe@", "upi://pay?pa=a@b@c", "upi://pay?pa=ca fe@okaxis", "upi://pay?pa=cafe@ok%0Aaxis",
            "upi://pay?pa=caf\u{0435}@okaxis", "upi://collect?pa=cafe@okaxis", "upi://?pa=cafe@okaxis",
            "https://pay?pa=cafe@okaxis", "tez://upi/pay?pa=cafe@okaxis", "pa=cafe@okaxis", ""
        ] {
            XCTAssertNil(YapUPIPayload(text), text)
        }
        assertText("upi://pay?pa=cafe")
    }

    /// Yap would show one and the payment app might take the other.
    func testACodeThatSaysItTwiceIsRefused() {
        for twice in ["pa=evil@okaxis", "PA=evil@okaxis", "%70a=evil@okaxis", "am=9000", "pn=Evil"] {
            XCTAssertNil(YapUPIPayload("upi://pay?pa=cafe@okaxis&pn=Cafe&am=1&\(twice)"), twice)
        }
        XCTAssertNotNil(YapUPIPayload("upi://pay?pa=cafe@okaxis&x=1&x=2"))
    }

    func testTheNameIsFitToBeShown() throws {
        func name(_ raw: String) throws -> String? { try payload("upi://pay?pa=a@b&pn=\(raw)").payeeName }
        XCTAssertEqual(try name("Raj%00%0A%E2%80%AEesh"), "Raj esh")
        XCTAssertEqual(try name("Cafe+Coffee"), "Cafe Coffee")
        XCTAssertEqual(try name("Cafe Coffee"), "Cafe Coffee")
        XCTAssertEqual(try name("100%"), "100%", "badly escaped, and still a name")
        XCTAssertEqual(try name("%E0%A4%B0%E0%A4%BE%E0%A4%9C"), "राज")
        XCTAssertNil(try name("%20%0A"))
        XCTAssertEqual(try name(String(repeating: "a", count: 200))?.count, 40)
    }

    func testOnlyPlainAmountsAreShown() throws {
        func label(_ raw: String, _ more: String = "") throws -> String? {
            try payload("upi://pay?pa=a@b&am=\(raw)\(more)").amountLabel
        }
        XCTAssertEqual(try label("250"), "₹250")
        XCTAssertEqual(try label("250.00"), "₹250")
        XCTAssertEqual(try label("250.5"), "₹250.50")
        XCTAssertEqual(try label("125000.50"), "₹1,25,000.50")
        XCTAssertEqual(try label("12", "&cu=usd"), "USD 12")
        for odd in ["", "0", "0.00", "-5", "1e9", "1,000", "abc", "NaN", "1.234", "%D9%A1", "99999999999"] {
            XCTAssertNil(try label(odd), odd)
        }
    }

    // MARK: - Into Each App

    func testEveryAppGetsTheWholeCode() throws {
        let code = try payload(merchant)
        let query = merchant.components(separatedBy: "?")[1]
        let links: [YapUPIApp: String] = [
            .googlePay: "tez://upi/pay?", .phonePe: "phonepe://pay?", .paytm: "paytmmp://pay?", .cred: "credpay://upi/pay?",
            .bhim: "bhim://upi/pay?", .amazonPay: "amazonpay://upi/pay?", .systemUPI: "upi://pay?"
        ]
        XCTAssertEqual(Set(links.keys), Set(YapUPIApp.priority))
        for (app, link) in links { XCTAssertEqual(app.url(for: code)?.absoluteString, link + query, app.rawValue) }
        XCTAssertNil(YapUPIApp.automatic.url(for: code))
        XCTAssertEqual(Set(YapUPIApp.priority + [.automatic]), Set(YapUPIApp.allCases))
    }

    /// Only what cannot be in a link is escaped, and nothing is escaped twice or lost.
    func testABadlyWrittenCodeKeepsEverything() throws {
        let code = try payload("upi://pay?pa=a@b&pn=Shop #4 100%&tr=x%2Fy&note=राज")
        XCTAssertEqual(
            YapUPIApp.phonePe.url(for: code)?.absoluteString,
            "phonepe://pay?pa=a@b&pn=Shop%20%234%20100%25&tr=x%2Fy&note=%E0%A4%B0%E0%A4%BE%E0%A4%9C"
        )
    }

    func testAMandateIsNeverPassedOnAsAPayment() throws {
        let code = try payload("upi://mandate?pa=tv@icici&pn=TV&am=199&amrule=MAX&recur=MONTHLY")
        XCTAssertEqual(code.kind, .mandate)
        XCTAssertEqual(YapQRCodeAction.upi(code).title, "AutoPay for TV · ₹199")
        let target = try XCTUnwrap(YapUPIApp.targetURL(for: code, preferredApp: .phonePe, canOpen: { _ in true }))
        XCTAssertEqual(target.app, .systemUPI)
        XCTAssertEqual(target.url.absoluteString, "upi://mandate?pa=tv@icici&pn=TV&am=199&amrule=MAX&recur=MONTHLY")
        for app in YapUPIApp.priority where app != .systemUPI { XCTAssertNil(app.url(for: code), app.rawValue) }
        XCTAssertEqual(YapUPIApp.installedAlternatives(for: code, canOpen: { _ in true }).map(\.app), [.systemUPI])
    }

    // MARK: - Which App

    func testTheChosenAppIsUsedWhenItIsThere() throws {
        let code = try payload(merchant)
        func target(_ app: YapUPIApp, _ canOpen: (URL) -> Bool) -> YapUPIApp? {
            YapUPIApp.targetURL(for: code, preferredApp: app, canOpen: canOpen)?.app
        }
        XCTAssertEqual(target(.paytm, canOpen("tez", "paytmmp")), .paytm)
        XCTAssertEqual(target(.systemUPI, canOpen("tez", "upi")), .systemUPI)
        XCTAssertEqual(target(.automatic, canOpen("bhim", "paytmmp", "upi")), .paytm)
        XCTAssertEqual(target(.cred, canOpen("bhim", "phonepe")), .phonePe, "gone: the first that is there")
        let last = try XCTUnwrap(YapUPIApp.targetURL(for: code, preferredApp: .cred, canOpen: { _ in false }))
        XCTAssertEqual(last.app, .systemUPI)
        XCTAssertEqual(last.url.absoluteString, merchant)
    }

    func testGooglePaysOtherSchemeIsUsedWhenOnlyThatIsThere() throws {
        let target = try XCTUnwrap(YapUPIApp.targetURL(for: payload(merchant), preferredApp: .googlePay, canOpen: canOpen("gpay")))
        XCTAssertEqual(target.app, .googlePay)
        XCTAssertTrue(target.url.absoluteString.hasPrefix("gpay://upi/pay?pa=cafe.coffee@okaxis&"))
    }

    func testEveryInstalledAppIsOfferedInOrder() throws {
        let code = try payload(merchant)
        let apps = YapUPIApp.installedAlternatives(for: code, canOpen: canOpen("upi", "credpay", "tez", "phonepe"))
        XCTAssertEqual(apps.map(\.app), [.googlePay, .phonePe, .cred, .systemUPI])
        XCTAssertEqual(apps[1].url.scheme, "phonepe")
        XCTAssertTrue(YapUPIApp.installedAlternatives(for: code, canOpen: { _ in false }).isEmpty)
    }

    /// iOS writes a scheme it cannot open into the system log, link and all.
    func testNothingOfTheCodeIsInTheQuestion() throws {
        var asked: [String] = []
        _ = YapUPIApp.targetURL(for: try payload(merchant), preferredApp: .cred) { asked.append($0.absoluteString); return false }
        XCTAssertFalse(asked.isEmpty)
        for url in asked { XCTAssertFalse(url.contains("?") || url.contains("cafe"), url) }
    }

    // MARK: - Links

    func testLinksAreNamedByWhereTheyLead() throws {
        func web(_ text: String) -> (url: String, host: String, app: String?)? {
            guard case .webLink(let url, let host, let app) = YapQRCodeAction(scanned: text) else { return nil }
            return (url.absoluteString, host, app)
        }
        let plain = try XCTUnwrap(web("HTTPS://WWW.Example.com/Menu?T=4#Top"))
        XCTAssertEqual(plain.url, "https://www.example.com/Menu?T=4#Top")
        XCTAssertEqual(plain.host, "example.com")
        XCTAssertNil(plain.app)
        XCTAssertEqual(web("http://192.168.1.1:8080/x")?.host, "192.168.1.1:8080")
        let known = [
            "https://youtu.be/abc": "YouTube", "https://m.youtube.com/watch?v=1": "YouTube", "https://instagram.com/yap": "Instagram",
            "https://open.spotify.com/track/1": "Spotify", "https://x.com/yap": "X", "https://twitter.com/yap": "X",
            "https://wa.me/911234567890": "WhatsApp", "https://maps.app.goo.gl/x": "Google Maps",
            "https://www.google.com/maps/place/x": "Google Maps", "https://maps.apple.com/?q=x": "Apple Maps",
            "https://github.com/x": "GitHub", "https://www.linkedin.com/in/x": "LinkedIn", "https://team.notion.so/x": "Notion",
            "https://linear.app/x": "Linear", "https://www.figma.com/file/x": "Figma", "https://yap.slack.com/x": "Slack",
            "https://us02web.zoom.us/j/1": "Zoom", "https://apps.apple.com/app/id1": "App Store", "https://testflight.apple.com/join/x": "TestFlight"
        ]
        for (link, app) in known { XCTAssertEqual(web(link)?.app, app, link) }
        for link in [
            "https://notyoutube.com", "https://youtube.com.example.org", "https://example.com/youtube.com", "https://google.com/mapsx",
            "https://foxx.com"
        ] {
            XCTAssertNotNil(web(link), link)
            XCTAssertNil(web(link)?.app, link)
        }
        // A letter from another alphabet that looks like an "a".
        XCTAssertEqual(web("https://\u{0430}pple.com")?.host, "xn--pple-43d.com")
    }

    /// First in the app the site belongs to, without a detour, and then in the browser.
    func testALinkIsTriedInItsAppFirst() {
        let openings = YapQRCodeAction(scanned: "https://youtu.be/abc").openings(preferredUPIApp: .automatic, canOpen: { _ in true })
        XCTAssertEqual(openings.map(\.universalLinksOnly), [true, false])
        XCTAssertEqual(Set(openings.map(\.url.absoluteString)), ["https://youtu.be/abc"])
        // A payment is tried once: No to one app is not Yes to the next.
        let payment = YapQRCodeAction(scanned: merchant).openings(preferredUPIApp: .paytm, canOpen: { _ in true })
        XCTAssertEqual(payment.map(\.url.scheme), ["paytmmp"])
    }

    func testDangerousLinksAreTextAndNothingElse() {
        for text in [
            "javascript:alert(1)", "JavaScript:alert(1)", " javascript:alert(1)", "data:text/html,<b>x</b>", "file:///etc/passwd",
            "vbscript:x", "yap://settings/privacy", "YAP://camera", "prefs:root=WIFI", "App-prefs:root", "itms-services://?action=x",
            "shortcuts://run-shortcut?name=x", "tez://upi/pay?pa=a@b", "phonepe://pay?pa=a@b", "ftp://example.com", "about:blank",
            "https://bank.com@example.com/", "https://bank.com:x@example.com/", "https://bank.com\\@example.com/", "https:example.com",
            "https://", "https:///x", "https://exa mple.com", "https://ex%61mple.com", "https://example.com/\u{202E}gpj.exe",
            "http://example.com\njavascript:x", "hello", "", "://"
        ] {
            assertText(text)
            let action = YapQRCodeAction(scanned: text)
            XCTAssertFalse(action.opensSomething, text)
            XCTAssertTrue(action.openings(preferredUPIApp: .automatic, canOpen: { _ in true }).isEmpty, text)
        }
    }

    func testLongTextIsShownShortAndKeptWhole() {
        let text = "Line one\n\u{202E}" + String(repeating: "word ", count: 60)
        let action = YapQRCodeAction(scanned: text)
        XCTAssertEqual(action, .plainText(text))
        XCTAssertTrue(action.title.hasPrefix("Line one word word"))
        XCTAssertTrue(action.title.hasSuffix("…"))
        XCTAssertLessThanOrEqual(action.title.count, 80)
    }

    // MARK: - Contacts

    func testContactsAreCheckedAndPutTogetherAgain() {
        func contact(_ text: String) -> [String]? {
            guard case .contactAction(let kind, let url, let shown) = YapQRCodeAction(scanned: text) else { return nil }
            return [kind.rawValue, url.absoluteString, shown]
        }
        XCTAssertEqual(contact("tel:+91 (98) 765-43210"), ["phone", "tel:+919876543210", "+919876543210"])
        XCTAssertEqual(contact("mailto:hi@example.com"), ["email", "mailto:hi@example.com", "hi@example.com"])
        XCTAssertEqual(
            contact("MAILTO:hi@example.com?subject=Hi%20there&bcc=evil@example.com"),
            ["email", "mailto:hi@example.com?subject=Hi%20there", "hi@example.com"]
        )
        XCTAssertEqual(contact("sms:+14155550132?body=Hi%20%26%20bye"), ["sms", "sms:+14155550132&body=Hi%20%26%20bye", "+14155550132"])
        XCTAssertEqual(contact("SMSTO:12345:JOIN"), ["sms", "sms:12345&body=JOIN", "12345"])
        XCTAssertEqual(contact("facetime://hi@example.com"), ["facetime", "facetime://hi@example.com", "hi@example.com"])
        for text in [
            "tel:*%2306%23", "tel:*21*123#", "tel:123,456", "tel:", "tel:12", "tel:12345678901234567890", "mailto:", "mailto:x",
            "mailto:a@b.com,c@d.com", "sms:", "sms:abc", "facetime:", "facetime:javascript"
        ] {
            assertText(text)
        }
    }

    // MARK: - Wi-Fi

    func testAWiFiCodeNeverShowsItsPassword() throws {
        let text = #"WIFI:T:WPA;S:Cafe\; Guest;P:s3cr\;et\\pass;H:false;;"#
        let action = YapQRCodeAction(scanned: text)
        XCTAssertEqual(action, .wifi(ssid: "Cafe; Guest", security: "WPA", hasPassword: true))
        XCTAssertEqual(YapQRCodeAction.wifiPassword(in: text), "s3cr;et\\pass")
        XCTAssertTrue(YapQRCodeAction.holdsSecret(text))
        for shown in [action.title, action.subtitle(upiApp: nil), "\(action)", String(reflecting: action)] {
            XCTAssertFalse(shown.contains("s3cr"), shown)
        }
        XCTAssertFalse(action.opensSomething)
    }

    func testOtherWiFiCodes() {
        XCTAssertEqual(YapQRCodeAction(scanned: "wifi:S:Open Net;;"), .wifi(ssid: "Open Net", security: "Open", hasPassword: false))
        XCTAssertEqual(YapQRCodeAction(scanned: "WIFI:P:x;S:Net;T:SAE"), .wifi(ssid: "Net", security: "WPA3", hasPassword: true))
        XCTAssertNil(YapQRCodeAction.wifiPassword(in: "WIFI:T:nopass;S:Net;P:;;"))
        // Put together wrongly, it is text, and still not read out.
        for broken in ["WIFI:T:WPA;P:s3cret;;", "WIFI:S:a;S:b;P:s3cret;;", "WIFI:s3cret"] {
            assertText(broken)
            XCTAssertEqual(YapQRCodeAction(scanned: broken).title, "Wi-Fi code")
        }
        // Nor is what stands where the kind of security should.
        XCTAssertEqual(YapQRCodeAction(scanned: "WIFI:T:s3cret;S:Net;P:x;;"), .wifi(ssid: "Net", security: "Secured", hasPassword: true))
        XCTAssertEqual(YapQRCodeAction(scanned: "otpauth://totp/x?secret=ABC").title, "Sign-in code")
    }

    // MARK: - How Long a Code Is Offered

    private func sighting(_ payload: String, side: Double = 0.2) -> YapQRCodeSighting {
        YapQRCodeSighting(payload: payload, bounds: YapQRCodeBounds(x: 0.4, y: 0.4, width: side, height: side))
    }

    func testACodeStaysForAMomentAfterItIsGone() {
        var tracker = YapQRCodeTracker()
        tracker.see([sighting("a")], at: 10)
        XCTAssertEqual(tracker.shown?.payload, "a")
        XCTAssertNotNil(tracker.shown?.bounds)
        tracker.see([], at: 10.2)
        XCTAssertNotNil(tracker.shown?.bounds, "one missed frame")
        XCTAssertEqual(tracker.nextExpiry ?? 0, 10.35, accuracy: 0.001)
        tracker.expire(at: 10.5)
        XCTAssertNil(tracker.shown?.bounds, "nothing is drawn round what is not there")
        XCTAssertEqual(tracker.shown?.payload, "a", "and the pill is still there")
        XCTAssertEqual(tracker.nextExpiry ?? 0, 11.2, accuracy: 0.001)
        tracker.see([sighting("a")], at: 11.1)
        tracker.expire(at: 12.2)
        XCTAssertEqual(tracker.shown?.payload, "a", "seen again, its time began again")
        tracker.expire(at: 12.31)
        XCTAssertNil(tracker.shown)
        XCTAssertNil(tracker.nextExpiry)
    }

    func testTheSameCodeIsOneCodeAndAnotherWaitsItsTurn() {
        var tracker = YapQRCodeTracker()
        tracker.see([sighting("small", side: 0.1), sighting("large", side: 0.3)], at: 0)
        XCTAssertEqual(tracker.shown?.payload, "large")
        tracker.see([sighting("small", side: 0.6), sighting("large", side: 0.3)], at: 0.1)
        XCTAssertEqual(tracker.shown?.payload, "large", "while it is there it stays")
        tracker.see([sighting("small")], at: 0.3)
        XCTAssertEqual(tracker.shown?.payload, "large", "not under a thumb on its way down")
        tracker.see([sighting("small")], at: 0.7)
        XCTAssertEqual(tracker.shown?.payload, "small")
        tracker.see([sighting(" \n")], at: 5)
        XCTAssertNil(tracker.shown)
    }

    func testADismissedCodeStaysAwayUntilItHasLeftThePicture() {
        var tracker = YapQRCodeTracker()
        tracker.see([sighting("a")], at: 0)
        tracker.dismiss(at: 0.1)
        for tenth in 2...50 {
            tracker.see([sighting("a")], at: Double(tenth) / 10)
            XCTAssertNil(tracker.shown)
        }
        tracker.see([sighting("a"), sighting("b", side: 0.1)], at: 5.1)
        XCTAssertEqual(tracker.shown?.payload, "b")
        tracker.dismiss(at: 5.2)
        tracker.see([sighting("a")], at: 7)
        XCTAssertEqual(tracker.shown?.payload, "a")
    }

    func testNothingIsOfferedDuringAClipOrUnderAnythingElse() {
        var tracker = YapQRCodeTracker()
        tracker.see([sighting("a")], at: 0)
        tracker.suppress(true)
        XCTAssertNil(tracker.shown, "at once")
        tracker.see([sighting("a")], at: 0.1)
        XCTAssertNil(tracker.shown)
        XCTAssertNil(tracker.nextExpiry)
        tracker.suppress(false)
        XCTAssertNil(tracker.shown, "nothing is kept meanwhile")
        tracker.see([sighting("a")], at: 0.2)
        XCTAssertEqual(tracker.shown?.payload, "a")
    }

    // MARK: - Settings

    func testSettingsFromBeforeKeepEverythingAndGetTheDefaults() throws {
        var settings = YapSettings(privacyLockEnabled: true)
        settings.cameraLiveQREnabled = false
        settings.defaultUPIApp = .phonePe
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(YapSettings.self, from: data), settings)

        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        func decoded() throws -> YapSettings {
            try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: saved))
        }
        // An app from a later build, and a switch that is no switch.
        saved["defaultUPIApp"] = "someNewApp"
        saved["cameraLiveQREnabled"] = "yes"
        for _ in 0..<2 {
            let read = try decoded()
            XCTAssertEqual(read.defaultUPIApp, .automatic)
            XCTAssertTrue(read.cameraLiveQREnabled)
            XCTAssertTrue(read.privacyLockEnabled)
            saved["defaultUPIApp"] = nil
            saved["cameraLiveQREnabled"] = nil
        }
    }

    func testSearchFindsBothRows() {
        func found(_ query: String) -> [String] { YapSettingsCatalog.shown.search(query: query).map(\.id) }
        for query in ["UPI", "GPay", "Google Pay", "PhonePe", "Paytm", "CRED", "BHIM", "Amazon Pay", "default upi app"] {
            XCTAssertEqual(found(query).first, "vibes.defaultUPIApp", query)
        }
        for query in ["QR", "qr code", "live qr"] { XCTAssertEqual(found(query).first, "vibes.liveQR", query) }
        XCTAssertTrue(found("QR").contains("vibes.defaultUPIApp"))
    }

    // MARK: - The App and Its Extensions

    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// iOS says no to every scheme that is not on the app's list.
    func testTheAppMayAskAboutEverySchemeAndTheExtensionsAboutNone() throws {
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(source("Yap/Info.plist").utf8), format: nil) as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(info["LSApplicationQueriesSchemes"] as? [String])), Set(YapUPIApp.queriedSchemes))
        for target in ["YapKeyboard", "YapLiveActivity", "YapLockedCameraCapture"] {
            XCTAssertFalse(try source("\(target)/Info.plist").contains("LSApplicationQueriesSchemes"), target)
        }
    }

    func testTheExtensionsHaveNoneOfItAndTheCoreIsFoundationAlone() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        for file in ["YapQRCodeWatcher", "YapQRCodeLauncher", "YapQRCodeViews"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file).swift in Sources */").count - 1, 2, file)
        }
        for file in ["YapUPIApp", "YapQRCodeAction", "YapQRCodeTracker"] {
            let imports = try source("YapCore/Sources/YapCore/VisualCapture/\(file).swift")
                .components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], file)
        }
        for folder in ["YapKeyboard", "YapLiveActivity", "YapLockedCameraCapture", "Shared"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: ios.appendingPathComponent(folder), includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            XCTAssertFalse(files.isEmpty, folder)
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                for name in ["YapQRCode", "YapUPI", "defaultUPIApp", "cameraLiveQREnabled"] {
                    XCTAssertFalse(text.contains(name), "\(file.lastPathComponent): \(name)")
                }
            }
        }
    }

    /// Of a code, only what kind it is may be in the log, and nothing at all in a file.
    func testNothingOfACodeIsLoggedOrKept() throws {
        let watcher = try source("Yap/Services/YapQRCodeWatcher.swift")
        let launcher = try source("Yap/Services/YapQRCodeLauncher.swift")
        let views = try source("Yap/Views/YapQRCodeViews.swift")
        for text in [watcher, launcher, views] {
            for keeps in ["print(", "NSLog", "Logger(", "FileManager", "UserDefaults.standard.set", ".write(", "store.", "visual."] {
                XCTAssertFalse(text.contains(keeps), keeps)
            }
        }
        XCTAssertFalse(watcher.contains("yapLog(") || views.contains("yapLog("))
        let logged = launcher.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("yapLog(") }
        XCTAssertEqual(logged, [
            #"yapLog(.app, "camera.qr_opened", ["kind": action.kind.rawValue, "opened": didOpen])"#,
            #"yapLog(.app, "camera.qr_copied", ["kind": action.kind.rawValue])"#
        ])
        XCTAssertTrue(launcher.contains(".localOnly: true"))
    }

    func testTheCameraReadsCodesOnlyWhileTheViewfinderIsClear() throws {
        let camera = try source("Yap/Views/YapCameraCaptureView.swift")
        let reading = try XCTUnwrap(camera.components(separatedBy: "private var isReadingCodes: Bool {").last?.components(separatedBy: "\n    }").first)
        for part in ["cameraLiveQREnabled", "isViewfinderClear", "!camera.isRecording", "!isChoosingLook", "choosingUPIApp == nil"] {
            XCTAssertTrue(reading.contains(part), part)
        }
        XCTAssertTrue(camera.contains("camera.codes.setActive(isReading)"))
        // Photos, clips and the page's edge have the session first.
        let pages = try XCTUnwrap(camera.range(of: "pages.attach(to: session)"))
        let codes = try XCTUnwrap(camera.range(of: "codes.watcher.attach(to: session)"))
        XCTAssertLessThan(pages.lowerBound, codes.lowerBound)
        XCTAssertFalse(camera.contains("recordingPill"))
    }
}
