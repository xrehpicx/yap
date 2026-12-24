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
        let code = try payload(" UPI://PAY/?pa=merchant%40okaxis ")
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
            "upi:pay?pa=a@b", "UPI:PAY?pa=a@b", "upi:/pay?pa=a@b", "upi:///pay?pa=a@b", "upi:mandate?pa=a@b",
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
        XCTAssertEqual(try name("Cafe+Coffee"), "Cafe Coffee")
        XCTAssertEqual(try name("Cafe Coffee"), "Cafe Coffee")
        XCTAssertEqual(try name("100%"), "100%", "badly escaped, and still a name")
        XCTAssertEqual(try name("%E0%A4%B0%E0%A4%BE%E0%A4%9C"), "राज")
        XCTAssertEqual(try name("%E0%A4%95%E0%A5%8D%E2%80%8D%E0%A4%B7"), "क्‍ष", "a joiner is part of the word")
        XCTAssertEqual(try name("%E0%A4%95%E0%A5%8D%E2%80%8C%E0%A4%B7"), "क्\u{200C}ष")
        XCTAssertNil(try name("%20+"))
        XCTAssertEqual(try name(String(repeating: "a", count: 200))?.count, 40)
    }

    /// `Pay  · ₹5` would say nothing of who is paid.
    func testANameThatIsNotSeenIsNone() throws {
        for blank in [
            "%E2%80%8D", "%E2%80%8C", "\u{200D}", "%20%E2%80%8D+%E2%80%8C%20", "%E3%85%A4", "%E2%A0%80", "%EF%B8%8F",
            String(repeating: "%E3%85%A4", count: 100) + "x"
        ] {
            let code = try payload("upi://pay?pa=a@b&pn=\(blank)&tn=\(blank)&am=5")
            XCTAssertNil(code.payeeName, blank)
            XCTAssertNil(code.note, blank)
            XCTAssertEqual(YapQRCodeAction.upi(code).title, "Pay a@b · ₹5", blank)
        }
    }

    func testAmountsAreShownAsTheyArePassedOn() throws {
        func label(_ raw: String, _ more: String = "") throws -> String? {
            try payload("upi://pay?pa=a@b&am=\(raw)\(more)").amountLabel
        }
        XCTAssertEqual(try label("250"), "₹250")
        XCTAssertEqual(try label("250.00"), "₹250")
        XCTAssertEqual(try label("250.5"), "₹250.50")
        XCTAssertEqual(try label("%32%35%30"), "₹250")
        XCTAssertEqual(try label("125000.50"), "₹1,25,000.50")
        XCTAssertEqual(try label("9999999999.99"), "₹9,99,99,99,999.99")
        XCTAssertEqual(try label("12", "&cu=usd"), "USD 12")
    }

    /// Text to copy, and no payment: in no app, and not in `upi://` either.
    private func assertRefused(_ text: String, line: UInt = #line) {
        XCTAssertNil(YapUPIPayload(text), text, line: line)
        let action = YapQRCodeAction(scanned: text)
        XCTAssertEqual(action, .plainText(text), text, line: line)
        XCTAssertFalse(action.opensSomething, text, line: line)
        XCTAssertTrue(action.openings(preferredUPIApp: .googlePay, canOpen: { _ in true }).isEmpty, text, line: line)
    }

    /// The pill would leave the amount out while the payment app is given it.
    func testAnAmountThatIsNoneIsRefused() {
        for odd in [
            "", "0", "0.00", "-5", "+5", "%2B5", "1e9", "1,000", "abc", "NaN", "nan", "inf", "Infinity", "0x10", "1.234", "1.2.3", "1..2",
            ".5", "5.", ".", "%20 5", "5%20", "5%0A", "\u{0661}", "%D9%A1", "5\u{301}", "99999999999", "₹5"
        ] {
            assertRefused("upi://pay?pa=a@b&am=\(odd)")
            assertRefused("upi://mandate?pa=a@b&am=\(odd)&cu=INR")
        }
        assertRefused("upi://pay?pa=a@b&am")
    }

    /// The pill would say rupees.
    func testACurrencyThatIsNoneIsRefused() {
        for odd in ["", "IN", "INRR", "I1R", "₹", "IN%52R", "INR%20", "INR%0A", "INR,USD", "\u{0406}NR", "INR\u{301}", "%FF%FE%FD"] {
            assertRefused("upi://pay?pa=a@b&am=5&cu=\(odd)")
        }
        assertRefused("upi://pay?pa=a@b&am=5&cu")
    }

    /// In a field Yap shows or in one it does not, in its name or in its value.
    func testAMarkThatIsNotSeenIsRefusedEverywhere() {
        let hidden = [
            "%0a", "%0A", "%0d", "%0D%0A", "%00", "%09", "%1B", "%7F", "%C2%85", "%E2%80%A8", "%E2%80%A9",
            "%D8%9C", "%E2%80%8E", "%E2%80%8F", "%E2%80%AA", "%E2%80%AB", "%E2%80%AC", "%E2%80%AD", "%E2%80%AE",
            "%E2%81%A6", "%E2%81%A7", "%E2%81%A8", "%E2%81%A9", "%E2%80%8B", "%EF%BB%BF", "\u{202E}", "\u{2066}", "\u{0}", "\n"
        ]
        for mark in hidden {
            for field in ["pn", "tn", "tr", "mc", "url", "sign"] {
                assertRefused("upi://pay?pa=a@b&\(field)=x\(mark)y&am=5&cu=INR")
            }
            for place in ["pa=a\(mark)@b", "pa=a@b\(mark)&am=5", "pa=a@b&am=5\(mark)&x=1", "pa=a@b&cu=INR\(mark)&x=1", "pa=a@b&x\(mark)=1", "pa=a@b&\(mark)&am=5"] {
                assertRefused("upi://pay?\(place)")
            }
        }
        // At the ends of the code, where trimming would lose it.
        for mark in ["\n", "\r\n", "\t", "\u{0}", "\u{85}", "\u{2028}", "\u{200B}", "\u{202E}", "\u{FEFF}"] {
            assertRefused("upi://pay?pa=a@b&am=5\(mark)")
            assertRefused("upi://pay?pa=a@b&am=5 \(mark) ")
            assertRefused("\(mark)upi://pay?pa=a@b&am=5")
        }
        // Bytes that are no text could be anything: `%C0%8A` is a line break to a careless reader.
        for broken in ["%C0%8A", "%FF", "%E0%A4"] { assertRefused("upi://pay?pa=a@b&tr=\(broken)") }
    }

    func testAnItemIsCalledSomethingPlain() throws {
        for name in ["p\u{200D}a", "pa%E2%80%8D", "%E2%80%8Cam", "x\u{200C}", "%E2%80%8D", "\u{0440}a", "x\u{301}", "x%20", ""] {
            assertRefused("upi://pay?pa=a@b&\(name)=1")
        }
        XCTAssertNotNil(YapUPIPayload("upi://pay?pa=a@b&QRexpire=1&x_1.a-b=2"))
    }

    /// The small letter of the Kelvin sign is a plain `k`. It must not become one on the way to the check.
    func testALetterThatOnlyBecomesPlainWhenMadeSmallIsRefused() {
        XCTAssertEqual("\u{212A}".lowercased().unicodeScalars.map(\.value), [0x6B], "the trap itself")
        for name in ["\u{212A}", "%E2%84%AA", "%e2%84%aa", "to\u{212A}en", "to%E2%84%AAen", "\u{212B}", "\u{130}"] {
            assertRefused("upi://pay?pa=a@b&\(name)=1")
            assertRefused("upi://pay?\(name)=1&pa=a@b&am=5")
            assertRefused("upi://mandate?pa=a@b&\(name)")
        }
        for name in ["k", "K", "%4B", "toKen"] { XCTAssertNotNil(YapUPIPayload("upi://pay?pa=a@b&\(name)=1"), name) }
    }

    /// To Swift, `&` or `=` with an accent after it is one character and no longer a mark between two
    /// items. To the payment app it still is one.
    func testAnAccentDoesNotHideWhereAnItemEnds() throws {
        for accent in ["\u{301}", "\u{20E3}", "\u{FE0F}", "\u{200D}"] {
            assertRefused("upi://pay?pa=cafe@okaxis&pa=\(accent)evil@okaxis")
            assertRefused("upi://pay?pa=cafe@okaxis&am=1&am=\(accent)9000")
            assertRefused("upi://pay?pa=cafe@okaxis&pn=Cafe&pn=\(accent)Evil")
            assertRefused("upi://pay?pa=cafe@okaxis&cu=\(accent)USD")
            assertRefused("upi://pay?pa=cafe@okaxis&am=\(accent)")
            assertRefused("upi://pay?\(accent)pa=cafe@okaxis")

            assertRefused("upi://pay?pa=cafe@okaxis&\(accent)x=1&am=5")

            let code = try payload("upi://pay?pa=cafe@okaxis&am=5&tr=\(accent)2")
            XCTAssertEqual(code.payeeAddress, "cafe@okaxis")
            XCTAssertEqual(code.amount, 5)
            let escaped = accent.utf8.map { String(format: "%%%02X", $0) }.joined()
            XCTAssertEqual(YapUPIApp.phonePe.url(for: code)?.absoluteString, "phonepe://pay?pa=cafe@okaxis&am=5&tr=\(escaped)2")
        }
    }

    /// What is passed on, read again by somebody else's reader, says what the pill said.
    func testWhatIsPassedOnIsWhatWasRead() throws {
        for text in [
            merchant, "upi://pay?&&pa=a@b&&am=5&", "upi://pay?pa=a@b&pn=Cafe%26am%3D9000&tn=a=b=c", "upi://pay?%70a=a%40b&%61m=5&x&y=",
            "upi://pay?pa=a@b&pn=Shop #4 100%&am=5", "upi://pay?PA=a@b&AM=5.50&CU=inr&tn=\u{301}"
        ] {
            let code = try payload(text)
            for app in YapUPIApp.priority {
                let url = try XCTUnwrap(app.url(for: code))
                let query = try XCTUnwrap(url.absoluteString.components(separatedBy: "?").last)
                XCTAssertTrue(url.absoluteString.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }, text)
                XCTAssertEqual(try payload("upi://pay?\(query)"), code, text)
                let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                func value(_ name: String) -> [String?] { items.filter { $0.name.lowercased() == name }.map(\.value) }
                XCTAssertEqual(value("pa"), [code.payeeAddress], text)
                XCTAssertEqual(value("am").map { $0.flatMap { Decimal(string: $0) } }, code.amount.map { [$0] } ?? [], text)
                XCTAssertEqual(value("cu").map { $0?.uppercased() }, value("cu").isEmpty ? [] : [code.currency], text)
            }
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

    func testContactsAreCopiedAndNeverOpened() {
        for (text, kind, shown) in [
            ("tel:+91 (98) 765-43210", YapQRCodeAction.Contact.phone, "+919876543210"),
            ("TEL://+919876543210", .phone, "+919876543210"),
            ("mailto:hi@example.com", .email, "hi@example.com"),
            ("MAILTO:hi@example.com?subject=Hi%20there&bcc=evil@example.com", .email, "hi@example.com"),
            ("sms:+14155550132?body=Hi%20%26%20bye", .sms, "+14155550132"),
            ("sms:+14155550132&body=Hi", .sms, "+14155550132"),
            ("SMSTO:12345:JOIN", .sms, "12345"),
            ("facetime://hi@example.com", .facetime, "hi@example.com"),
            ("facetime:+14155550132", .facetime, "+14155550132"),
            ("facetime-audio://+14155550132", .facetime, "+14155550132")
        ] {
            let action = YapQRCodeAction(scanned: text)
            XCTAssertEqual(action, .contactAction(kind: kind, displayValue: shown), text)
            XCTAssertEqual(action.title, shown)
            XCTAssertTrue(action.subtitle(upiApp: nil).hasPrefix("Copy "), text)
            XCTAssertFalse(action.opensSomething, text)
            XCTAssertTrue(action.openings(preferredUPIApp: .automatic, canOpen: { _ in true }).isEmpty, text)
        }
        for text in [
            "tel:*%2306%23", "tel:*21*123#", "tel:123,456", "tel:", "tel:12", "tel:12345678901234567890", "tel:12345%0A", "mailto:", "mailto:x",
            "mailto:a@b.com,c@d.com", "mailto:a@b.com%0A", "sms:", "sms:abc", "facetime:", "facetime:javascript"
        ] {
            assertText(text)
        }
    }

    func testOnlyWebAndPaymentLinksAreEverOpened() {
        let codes = [
            merchant, "upi://mandate?pa=a@b", "https://example.com", "HTTP://example.com", "tel:12345", "sms:12345", "smsto:12345:Hi",
            "mailto:a@b.com", "facetime:a@b.com", "facetime-audio:12345", "WIFI:S:a;P:b;;", "yap://camera", "tez://upi/pay?pa=a@b", "text"
        ]
        let allowed = Set(["http", "https"] + YapUPIApp.queriedSchemes)
        var opened: [String] = []
        for code in codes {
            let openings = YapQRCodeAction(scanned: code).openings(preferredUPIApp: .automatic, canOpen: { _ in true })
            for opening in openings { XCTAssertTrue(allowed.contains(opening.url.scheme ?? ""), code) }
            if !openings.isEmpty { opened.append(code) }
        }
        XCTAssertEqual(opened, Array(codes.prefix(4)))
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
        tracker.suppress(true, at: 0.05)
        XCTAssertNil(tracker.shown, "at once")
        tracker.see([sighting("a")], at: 0.1)
        XCTAssertNil(tracker.shown)
        XCTAssertNil(tracker.nextExpiry)
        tracker.suppress(false, at: 0.15)
        XCTAssertNil(tracker.shown, "nothing is kept meanwhile")
        tracker.see([sighting("a")], at: 0.2)
        XCTAssertEqual(tracker.shown?.payload, "a")
    }

    func testTheListOfAppsStaysWhereverTheCameraPoints() {
        var tracker = YapQRCodeTracker()
        tracker.see([sighting("https://example.com")], at: 0)
        tracker.choose()
        XCTAssertNil(tracker.choosing, "a list for payments alone")
        tracker.see([sighting(merchant)], at: 1)
        tracker.choose()
        XCTAssertEqual(tracker.choosing, YapUPIPayload(merchant))
        XCTAssertNil(tracker.shown)
        tracker.see([sighting("b")], at: 1.1)
        tracker.expire(at: 60)
        XCTAssertNotNil(tracker.choosing)
        XCTAssertNil(tracker.shown)
        tracker.endChoice()
        tracker.see([sighting("b")], at: 61)
        XCTAssertEqual(tracker.shown?.payload, "b")
    }

    /// Privacy Lock comes on, a clip begins, or the camera goes.
    func testNothingOfACodeIsLeftAfterAPurge() {
        for isSuppressed in [false, true] {
            func clear(_ tracker: inout YapQRCodeTracker, at now: TimeInterval) {
                if isSuppressed { tracker.suppress(true, at: now) } else { tracker.purge(at: now) }
            }
            var shown = YapQRCodeTracker()
            shown.see([sighting(merchant)], at: 1)
            var choosing = shown
            choosing.choose()
            XCTAssertNotNil(choosing.choosing)
            var dismissed = shown
            dismissed.dismiss(at: 1.1)
            for var tracker in [shown, choosing, dismissed] {
                clear(&tracker, at: 2)
                XCTAssertNil(tracker.shown)
                XCTAssertNil(tracker.choosing)
                XCTAssertNil(tracker.nextExpiry)
                XCTAssertFalse(String(reflecting: tracker).contains("okaxis"), "nor anywhere else in it")
                tracker.choose()
                XCTAssertNil(tracker.choosing)
                tracker.suppress(false, at: 2.1)
                tracker.see([sighting(merchant)], at: 1.9)
                XCTAssertNil(tracker.shown, "a frame from before that was still on its way")
                tracker.see([sighting(merchant)], at: 2.2)
                XCTAssertEqual(tracker.shown?.payload, merchant, "still in the picture, it is read anew")
            }
        }
    }

    /// It waited behind the purge, or was taken under whatever lay over the viewfinder.
    func testAFrameCountsFromWhenItWasTaken() throws {
        var tracker = YapQRCodeTracker()
        tracker.purge(at: 10)
        for taken in [9.9, 9.999, 10] {
            tracker.see([sighting(merchant)], at: taken)
            XCTAssertNil(tracker.shown, "\(taken)")
        }
        tracker.see([sighting(merchant)], at: 10.001)
        XCTAssertNotNil(tracker.shown)
        tracker.suppress(true, at: 11)
        tracker.suppress(false, at: 12)
        tracker.see([sighting(merchant)], at: 11.9)
        XCTAssertNil(tracker.shown)
        tracker.see([sighting(merchant)], at: 12.1)
        XCTAssertNotNil(tracker.shown)

        // And the camera says when that was, on the clock of the purge.
        let watcher = try source("Yap/Services/YapQRCodeWatcher.swift")
        for part in [
            "captured: taken(code.time, on: clock), now: now, cutoff: cutoff, isDrained: isDrained",
            "CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())",
            "onSee?(sightings, frame)", "static var now: TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }",
            "static var now: TimeInterval { YapQRCodeWatcher.now }"
        ] {
            XCTAssertTrue(watcher.contains(part), part)
        }
        for clock in ["systemUptime", "Date()", "CACurrentMediaTime"] { XCTAssertFalse(watcher.contains(clock), clock) }
    }

    private func resolved(
        _ captured: TimeInterval?, now: TimeInterval, cutoff: TimeInterval?, isDrained: Bool = true
    ) -> TimeInterval? {
        YapQRCodeFrameTime.resolve(captured: captured, now: now, cutoff: cutoff, isDrained: isDrained)
    }

    func testAFrameThatSaysWhenItWasTakenIsHeldToThePurge() {
        XCTAssertEqual(resolved(9.9, now: 10, cutoff: nil), 9.9)
        XCTAssertNil(resolved(9.9, now: 10.2, cutoff: 10))
        XCTAssertNil(resolved(10, now: 10.2, cutoff: 10), "at the very moment")
        XCTAssertNil(resolved(9.9, now: 60, cutoff: 10), "however late word of it comes")
        // While the queue drain barrier is pending after a purge, reject all frames (even positively skewed clocks).
        XCTAssertNil(resolved(10.01, now: 10.02, cutoff: 10, isDrained: false))
        XCTAssertNil(resolved(10.004, now: 10.01, cutoff: 10, isDrained: false))
        XCTAssertEqual(resolved(10.01, now: 10.02, cutoff: 10, isDrained: true), 10.01)
    }

    func testAClockThatIsALittleAheadLosesNoCode() {
        XCTAssertEqual(resolved(20.005, now: 20, cutoff: nil), 20, "5 ms ahead")
        XCTAssertEqual(resolved(20.005, now: 20, cutoff: 10), 20)
        XCTAssertEqual(resolved(20.25, now: 20, cutoff: 10), 20)
        XCTAssertNil(resolved(10.005, now: 10, cutoff: 10), "ahead, but no later than the purge")
        XCTAssertNil(resolved(10.105, now: 10.1, cutoff: 10, isDrained: false), "it may have waited behind the purge")
    }

    func testAFrameThatCannotSayWhenWaitsOutThePurgeAndNoLonger() {
        // No clock, no time, or a time that cannot be.
        for unknown in [nil, .nan, .infinity, 1000] as [TimeInterval?] {
            let name = String(describing: unknown)
            XCTAssertEqual(resolved(unknown, now: 10, cutoff: nil), 10, name)
            XCTAssertEqual(resolved(unknown, now: 10, cutoff: nil, isDrained: false), 10, name)
            for now in [10, 10.05, 10.149] { XCTAssertNil(resolved(unknown, now: now, cutoff: 10), "\(name) \(now)") }
            XCTAssertNil(resolved(unknown, now: 10.5, cutoff: 10, isDrained: false), "\(name): the queue is not through yet")
            XCTAssertEqual(resolved(unknown, now: 10.15, cutoff: 10), 10.15, name)
            XCTAssertEqual(resolved(unknown, now: 60, cutoff: 10), 60, name)
        }
    }

    /// A camera without a clock still offers codes once Privacy Lock or a clip is over.
    func testACameraWithoutAClockReadsCodesAgainAfterAPurge() throws {
        var tracker = YapQRCodeTracker()
        tracker.suppress(false, at: 10)
        for (now, isOffered) in [(10.05, false), (10.1, false), (10.2, true)] {
            if let time = resolved(nil, now: now, cutoff: 10) { tracker.see([sighting(merchant)], at: time) }
            XCTAssertEqual(tracker.shown != nil, isOffered, "\(now)")
        }
        // The tracker and the camera go by the same purge, and one code never costs the others.
        let watcher = try source("Yap/Services/YapQRCodeWatcher.swift")
        for part in ["tracker.purge(at: watcher.forget())", "tracker.suppress(!isActive, at: watcher.forget())"] {
            XCTAssertTrue(watcher.contains(part), part)
        }
        let loop = try XCTUnwrap(watcher.components(separatedBy: "for object in metadataObjects {").last?
            .components(separatedBy: "\n        }\n").first)
        XCTAssertTrue(loop.contains("continue"))
        XCTAssertFalse(loop.contains("return"))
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
        for part in ["cameraLiveQREnabled", "isViewfinderClear", "!camera.isRecording", "!isChoosingLook"] {
            XCTAssertTrue(reading.contains(part), part)
        }
        XCTAssertTrue(camera.contains("camera.codes.setActive(isReading)"))
        // The list of apps is the tracker's, and goes with everything else of a code.
        XCTAssertFalse(camera.contains("YapUPIPayload"))
        XCTAssertTrue(camera.contains("if locked { camera.codes.purge() }"))
        func body(of start: String, in text: String) throws -> String {
            try XCTUnwrap(text.components(separatedBy: start).dropFirst().first?.components(separatedBy: "\n    }").first, start)
        }
        XCTAssertTrue(try body(of: "    func stop() {", in: camera).contains("codes.purge()"))
        let watcher = try source("Yap/Services/YapQRCodeWatcher.swift")
        XCTAssertTrue(try body(of: "    func purge() {", in: watcher).contains("watcher.forget()"))
        XCTAssertTrue(try body(of: "    func setActive(_ isActive: Bool) {", in: watcher).contains("watcher.forget()"))
        XCTAssertTrue(try source("Yap/Views/YapScanSurfaceView.swift").contains("if locked, scan.item?.code != nil { scan.dismissItem() }"))
        // Photos, clips and the page's edge have the session first.
        let pages = try XCTUnwrap(camera.range(of: "pages.attach(to: session)"))
        let codes = try XCTUnwrap(camera.range(of: "codes.watcher.attach(to: session)"))
        XCTAssertLessThan(pages.lowerBound, codes.lowerBound)
        XCTAssertFalse(camera.contains("recordingPill"))
    }
}
