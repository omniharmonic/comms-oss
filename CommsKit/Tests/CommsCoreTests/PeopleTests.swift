import CommsClient
@testable import CommsCore
import CommsTestSupport
import Foundation
import XCTest

/// Phase 2a "people": triage filters, contact cards with shared conversations, call menus.
@MainActor
final class PeopleTests: XCTestCase {
    // MARK: CallRoutes

    private func urls(_ o: [CallOption]) -> [String] { o.map(\.url.absoluteString) }

    func testPhonesAndEmailsInContractOrder() {
        let c = CommsContact(phones: [.init(label: "mobile", value: "+1 (555) 010-2233")], emails: [.init(value: "maya@example.test")])
        let o = CallRoutes.options(contact: c)
        XCTAssertEqual(urls(o), [
            "facetime-audio://+15550102233", "facetime://+15550102233", "tel:+15550102233",
            "facetime-audio://maya@example.test", "facetime://maya@example.test",
        ])
        XCTAssertEqual(o.map(\.title), ["FaceTime Audio", "FaceTime", "Phone", "FaceTime Audio", "FaceTime"])
        XCTAssertEqual(o.map(\.kind), [.audio, .video, .audio, .audio, .video])
        XCTAssertEqual(o[0].detail, "+15550102233")
        XCTAssertEqual(CallRoutes.mail(contact: c)?.absoluteString, "mailto:maya@example.test")
    }

    func testEachNetworkDeepLink() {
        func app(_ network: CommsNetwork, _ value: String, _ kind: CommsHandleKind) -> String? {
            CallRoutes.options(contact: CommsContact(handles: [.init(network: network, value: value, kind: kind)])).first.map(\.url.absoluteString)
        }
        XCTAssertEqual(app(.whatsapp, "+15550001", .phone), "https://wa.me/15550001")
        XCTAssertEqual(app(.signal, "+15550001", .phone), "https://signal.me/#p/+15550001")
        XCTAssertEqual(app(.telegram, "@alice_example", .username), "tg://resolve?domain=alice_example")
        XCTAssertEqual(app(.telegram, "+15550001", .phone), "tg://resolve?phone=15550001")
        XCTAssertEqual(app(.telegram, "123456789", .userId), "tg://user?id=123456789")
        XCTAssertEqual(app(.slack, "T0ABC-U0XYZ", .userId), "slack://user?team=T0ABC&id=U0XYZ")
        XCTAssertEqual(app(.x, "783214", .userId), "https://x.com/messages/compose?recipient_id=783214")
        // No documented link to a person: nothing offered.
        XCTAssertNil(app(.discord, "80351110224678912", .userId))
        XCTAssertNil(app(.messenger, "100004", .userId))
        XCTAssertNil(app(.x, "jack", .username))
        XCTAssertNil(app(.unknown("instagram"), "someone", .username))
        // Every app option is titled for its app and sits in both menus, after the calls.
        let o = CallRoutes.options(contact: CommsContact(phones: [.init(value: "+15550001")], handles: [.init(network: .whatsapp, value: "+15550001", kind: .phone)]))
        XCTAssertEqual(o.last?.title, "Open in WhatsApp")
        XCTAssertEqual(CallRoutes.audio(o).map(\.title), ["FaceTime Audio", "Phone", "Open in WhatsApp"])
        XCTAssertEqual(CallRoutes.video(o).map(\.title), ["FaceTime", "Open in WhatsApp"])
    }

    func testInstagramAndLinkedInLinks() {
        func app(_ network: CommsNetwork, _ value: String, _ kind: CommsHandleKind) -> CallOption? {
            CallRoutes.options(contact: CommsContact(handles: [.init(network: network, value: value, kind: kind)])).first
        }
        XCTAssertEqual(app(.instagram, "@maya.okafor_", .username)?.url.absoluteString, "https://ig.me/m/maya.okafor_")
        XCTAssertEqual(app(.instagram, "@maya.okafor_", .username)?.title, "Open in Instagram")
        XCTAssertEqual(app(.linkedin, "maya-okafor-1a2b", .username)?.url.absoluteString, "https://www.linkedin.com/in/maya-okafor-1a2b")
        XCTAssertEqual(app(.linkedin, "maya-okafor-1a2b", .username)?.title, "Open in LinkedIn")
        // A bridge's numeric / URN ids are not public profiles: nothing.
        XCTAssertNil(app(.instagram, "17841400000000000", .userId))
        XCTAssertNil(app(.linkedin, "ACoAAB12345", .userId))
        XCTAssertNil(app(.linkedin, "a/b", .username))
        XCTAssertNil(app(.instagram, "bad name", .username))
        XCTAssertTrue(CallLinks.isAllowed(URL(string: "https://ig.me/m/x")!))
        XCTAssertTrue(CallLinks.isAllowed(URL(string: "https://www.linkedin.com/in/maya")!))
        XCTAssertFalse(CallLinks.isAllowed(URL(string: "https://linkedin.com.evil.test/in/x")!))
        XCTAssertEqual(CommsNetwork(wire: "instagram").displayName, "Instagram")
        XCTAssertEqual(CommsNetwork(wire: "linkedin").displayName, "LinkedIn")
        XCTAssertTrue(FilterState(networks: [.instagram]).admits({
            var t = FixtureMessages.thread(id: "i", title: "i", network: "instagram"); t.status = nil; return t
        }()))
    }

    func testHostileOrMalformedValuesOfferNothing() {
        let c = CommsContact(
            phones: [.init(value: "12"), .init(value: "+1555abc0100"), .init(value: "+15550100;evil")],
            emails: [.init(value: "not-an-email"), .init(value: "a@b.test?cc=x")],
            handles: [
                .init(network: .telegram, value: "@a/b", kind: .username),
                .init(network: .slack, value: "T1-U1-X", kind: .userId),
                .init(network: .slack, value: "../x", kind: .userId),
                .init(network: .x, value: "12;3", kind: .userId),
                .init(network: .whatsapp, value: "+1", kind: .phone),
            ])
        XCTAssertEqual(CallRoutes.options(contact: c), [])
        XCTAssertNil(CallRoutes.mail(contact: c))
        XCTAssertEqual(CallRoutes.options(contact: nil), [])
        XCTAssertEqual(CallRoutes.options(contact: CommsContact()), [], "empty contact: the buttons hide")
    }

    func testHandlesOnTheConversationsNetworksComeFirstAndDuplicatesCollapse() {
        let c = CommsContact(phones: [.init(value: "+15550001"), .init(label: "WhatsApp", value: "+15550001")],
                             handles: [.init(network: .whatsapp, value: "+15550001", kind: .phone),
                                       .init(network: .telegram, value: "@alice_example", kind: .username)])
        let o = CallRoutes.options(contact: c, networks: [.telegram])
        XCTAssertEqual(o.filter { $0.kind == .app }.map(\.title), ["Open in Telegram", "Open in WhatsApp"])
        XCTAssertEqual(o.filter { $0.kind != .app }.count, 3, "the same number twice offers its calls once")
    }

    func testCallLinksAllowlistIsShapeExact() {
        for ok in ["tel:+15550001", "facetime://+15550001", "facetime-audio://a@b.test", "tg://resolve?domain=alice_example",
                   "tg://resolve?phone=15550001", "tg://user?id=42", "slack://user?team=T0ABC&id=U0XYZ", "mailto:a@b.test",
                   "https://wa.me/15550001", "https://signal.me/#p/+15550001", "https://x.com/messages/compose?recipient_id=1",
                   "https://ig.me/m/maya.o", "https://www.linkedin.com/in/maya-okafor"] {
            XCTAssertTrue(CallLinks.isAllowed(URL(string: ok)!), ok)
        }
        for no in ["http://wa.me/15550001", "https://evil.test/", "https://wa.me.evil.test/15550001", "https://user@wa.me/15550001",
                   "https://wa.me:8443/15550001", "https://wa.me/15550001?text=hi", "file:///etc/passwd", "sms:15550001",
                   "javascript:alert(1)", "whatsapp://send?phone=1", "smb://x",
                   // Right scheme, wrong shape (M1).
                   "tg://msg?text=hi", "tg://resolve?domain=alice_example&text=hi", "slack://open", "slack://channel?team=T1&id=C1",
                   "mailto:a@b.test?body=hi", "mailto:a%40b@x.test", "tel:+15550001;ext=2", "tel:15550001", "tel:+0044791000000",
                   "facetime://+1555", "https://x.com/elonmusk", "https://www.linkedin.com/feed/"] {
            XCTAssertFalse(CallLinks.isAllowed(URL(string: no)!), no)
        }
        // Everything CallRoutes builds is allowed.
        for o in CallRoutes.options(contact: sampleContact()) { XCTAssertTrue(CallLinks.isAllowed(o.url), o.url.absoluteString) }
    }

    func testTrailingNewlinesLeadingZeroAndPercentAreRefused() {
        let c = CommsContact(
            phones: [.init(value: "0044791000000"), .init(value: "+0044791000000"), .init(value: "+15550001\n")],
            emails: [.init(value: "a%40b@x.test"), .init(value: "a@b.co\n")],
            handles: [.init(network: .slack, value: "T0A-U1\n", kind: .userId),
                      .init(network: .telegram, value: "@alice_example\n", kind: .username),
                      .init(network: .instagram, value: "maya\n", kind: .username),
                      .init(network: .linkedin, value: "maya-okafor\n", kind: .username)])
        XCTAssertEqual(CallRoutes.options(contact: c).map(\.url.absoluteString), [], "M2/M3/M4")
        XCTAssertNil(CallRoutes.mail(contact: c))
    }

    /// I1: Details unions the thread's own contact with the person's, so a person whose page
    /// lacks the DM counterpart's ghost facts (or is empty) never takes options away.
    func testMergedContactNeverShrinksTheOptions() {
        let thread = CommsContact(phones: [.init(label: "WhatsApp", value: "+15550001")],
                                  handles: [.init(network: .whatsapp, value: "+15550001", kind: .phone)])
        let before = CallRoutes.options(contact: thread)
        XCTAssertEqual(CallRoutes.options(contact: thread.merged(with: CommsContact())), before, "an empty person contact")
        let partial = CommsContact(phones: [.init(label: "mobile", value: "+1 555 0001")], emails: [.init(value: "a@example.test")],
                                   handles: [.init(network: .telegram, value: "@alice_example", kind: .username)])
        let merged = thread.merged(with: partial)
        XCTAssertEqual(merged.phones.count, 1, "the same number written differently is one phone")
        XCTAssertEqual(merged.emails.map(\.value), ["a@example.test"])
        XCTAssertEqual(Set(merged.handles.map(\.network)), [.whatsapp, .telegram])
        let after = CallRoutes.options(contact: merged)
        XCTAssertTrue(Set(before.map(\.id)).isSubset(of: Set(after.map(\.id))))
        XCTAssertEqual(thread.merged(with: nil), thread)
    }

    // MARK: Call options by source (owner 2026-12: "call them if it's an SMS, or FaceTime if
    // it's an iMessage, or call them in Telegram if it's Telegram")

    /// A merged person: an iMessage number that is also on the person note, an SMS-only
    /// number, a WhatsApp-only number, an iMessage address, a mail-only address, Telegram.
    private func mergedPerson() -> CommsContact {
        CommsContact(
            phones: [.init(value: "+15550001", sources: ["imessage", "contact"]),
                     .init(value: "+15550002", sources: ["sms"]),
                     .init(label: "WhatsApp", value: "+15550003", sources: ["whatsapp"])],
            emails: [.init(value: "kev@icloud.test", sources: ["imessage"]),
                     .init(value: "kev@work.test", sources: ["email"]),
                     .init(value: "kev@home.test", sources: ["contact"])],
            handles: [.init(network: .whatsapp, value: "+15550003", kind: .phone),
                      .init(network: .telegram, value: "@kev_example", kind: .username)])
    }

    func testEachOptionFollowsItsSource() {
        let o = CallRoutes.options(contact: mergedPerson())
        XCTAssertEqual(urls(o), [
            "facetime-audio://+15550001", "facetime://+15550001", "tel:+15550001", // iMessage + the person note
            "tel:+15550002",                                                       // SMS: a phone call
            "facetime-audio://kev@icloud.test", "facetime://kev@icloud.test",      // an iMessage address
            "https://wa.me/15550003", "tg://resolve?domain=kev_example",           // the apps
        ])
        XCTAssertEqual(o.map(\.title), ["FaceTime Audio", "FaceTime", "Phone", "Phone", "FaceTime Audio", "FaceTime", "Open in WhatsApp", "Open in Telegram"])
        // No real call link exists for these apps: they are labelled as what they do.
        XCTAssertEqual(o.filter { $0.kind == .app }.map(\.title), ["Open in WhatsApp", "Open in Telegram"])
        XCTAssertEqual(CallRoutes.mail(contact: mergedPerson())?.absoluteString, "mailto:kev@icloud.test", "mail is not a call: any address")
        for x in o { XCTAssertTrue(CallLinks.isAllowed(x.url), x.url.absoluteString) }
    }

    /// Owner 2026-12-07: an iMessage number is a phone number too, so it also offers Phone;
    /// an iMessage email address cannot be dialled and stays FaceTime only.
    func testAnIMessageNumberAlsoOffersPhoneAnIMessageAddressDoesNot() {
        let c = CommsContact(phones: [.init(value: "+15550007", sources: ["imessage"])], emails: [.init(value: "kev@icloud.test", sources: ["imessage"])])
        let o = CallRoutes.options(contact: c)
        XCTAssertEqual(urls(o), ["facetime-audio://+15550007", "facetime://+15550007", "tel:+15550007",
                                 "facetime-audio://kev@icloud.test", "facetime://kev@icloud.test"])
        // In the iMessage chat FaceTime still leads; Phone follows.
        XCTAssertEqual(urls(CallRoutes.audio(CallRoutes.options(contact: c, networks: [.imessage]))),
                       ["facetime-audio://+15550007", "facetime-audio://kev@icloud.test", "tel:+15550007"])
    }

    func testAWhatsAppOnlyContactOffersWhatsAppAndNothingElse() {
        let c = CommsContact(phones: [.init(label: "WhatsApp", value: "+15550003", sources: ["whatsapp"])],
                             handles: [.init(network: .whatsapp, value: "+15550003", kind: .phone)])
        let o = CallRoutes.options(contact: c)
        XCTAssertEqual(urls(o), ["https://wa.me/15550003"])
        XCTAssertEqual(CallRoutes.audio(o).map(\.title), ["Open in WhatsApp"])
        XCTAssertEqual(CallRoutes.video(o).map(\.title), ["Open in WhatsApp"])
        // A mail-thread address is not a FaceTime address.
        XCTAssertEqual(CallRoutes.options(contact: CommsContact(emails: [.init(value: "a@example.test", sources: ["email"])])), [])
        // A number on the person note alone is a phone number: a phone call.
        XCTAssertEqual(urls(CallRoutes.options(contact: CommsContact(phones: [.init(value: "+15550009", sources: ["contact"])]))), ["tel:+15550009"])
    }

    func testTheSameNumberFromTwoSourcesAppearsOnceWithEveryFittingOption() {
        // One list, the number written two ways.
        let twice = CommsContact(phones: [.init(value: "+15550001", sources: ["sms"]), .init(value: "+1 (555) 0001", sources: ["imessage"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: twice)), ["facetime-audio://+15550001", "facetime://+15550001", "tel:+15550001"])
        // Thread contact + person contact (Details): the sources unite.
        let merged = CommsContact(phones: [.init(value: "+15550001", sources: ["sms"])])
            .merged(with: CommsContact(phones: [.init(label: "mobile", value: "+1 555 0001", sources: ["imessage", "sms"])]))
        XCTAssertEqual(merged.phones, [.init(label: "mobile", value: "+15550001", sources: ["sms", "imessage"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: merged)), ["facetime-audio://+15550001", "facetime://+15550001", "tel:+15550001"])
        // The same address twice.
        let mail = CommsContact(emails: [.init(value: "A@example.test", sources: ["email"]), .init(value: "a@example.test", sources: ["imessage"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: mail)), ["facetime-audio://A@example.test", "facetime://A@example.test"])
    }

    /// Owner on 0.4.0 (20): "the call menu shows multiple FaceTime options". One per iMessage
    /// number and address is meant; what was missing is which one each row calls.
    func testRowsThatShareATitleNameTheirNumberOrAddress() {
        let c = CommsContact(phones: [.init(value: "+1 (555) 010-2233", sources: ["imessage"])], emails: [.init(value: "maya@example.test", sources: ["imessage"])])
        let o = CallRoutes.options(contact: c)
        XCTAssertEqual(o.map(\.label), [
            "FaceTime Audio · +15550102233", "FaceTime · +15550102233", "Phone",
            "FaceTime Audio · maya@example.test", "FaceTime · maya@example.test",
        ])
        XCTAssertEqual(o.map(\.title), ["FaceTime Audio", "FaceTime", "Phone", "FaceTime Audio", "FaceTime"], "titles stay plain")
        // Every menu built from them keeps the labels (the toolbar's is the one in the report).
        XCTAssertEqual(CallRoutes.toolbar(o).map(\.label), [
            "FaceTime · +15550102233", "FaceTime · maya@example.test",
            "FaceTime Audio · +15550102233", "Phone", "FaceTime Audio · maya@example.test",
        ])
        XCTAssertEqual(CallRoutes.video(o).map(\.label), ["FaceTime · +15550102233", "FaceTime · maya@example.test"])
        // One number or address: nothing to tell apart, the plain title.
        let one = CallRoutes.options(contact: CommsContact(phones: [.init(value: "+15550102233", sources: ["imessage"])]))
        XCTAssertEqual(one.map(\.label), ["FaceTime Audio", "FaceTime", "Phone"])
        XCTAssertEqual(one.map(\.titleRepeats), [false, false, false])
        // Two phone numbers: the Phone rows say which too.
        XCTAssertEqual(CallRoutes.options(contact: mergedPerson()).map(\.label), [
            "FaceTime Audio · +15550001", "FaceTime · +15550001", "Phone · +15550001", "Phone · +15550002",
            "FaceTime Audio · kev@icloud.test", "FaceTime · kev@icloud.test", "Open in WhatsApp", "Open in Telegram",
        ])
    }

    func testOneFaceTimePairPerDistinctNumberOrAddress() {
        // The same number in every spelling a contact carries, the same address in two cases.
        let c = CommsContact(
            phones: [.init(value: "+1 (555) 010-2233", sources: ["imessage"]), .init(value: "+15550102233", sources: ["sms"]),
                     .init(value: "1.555.010.2233", sources: ["contact"]), .init(label: "mobile", value: "(555) 010-2233", sources: ["contact"])],
            emails: [.init(value: "Maya@Example.test", sources: ["imessage"]), .init(value: " maya@example.test ", sources: ["imessage", "email"])])
        let o = CallRoutes.options(contact: c)
        XCTAssertEqual(urls(o), [
            "facetime-audio://+15550102233", "facetime://+15550102233", "tel:+15550102233",
            "facetime-audio://Maya@Example.test", "facetime://Maya@Example.test",
        ])
        XCTAssertEqual(o.filter { $0.title == "FaceTime" }.count, 2, "one per distinct number or address")
        XCTAssertEqual(Set(o.map(\.id)).count, o.count)
        // A number stored without its country code is the full number ending in it, whichever
        // comes first: the full number is the one called, and it takes both entries' sources.
        let bareFirst = CommsContact(phones: [.init(value: "555 010 2233", sources: ["contact"]), .init(value: "+15550102233", sources: ["imessage"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: bareFirst)), ["facetime-audio://+15550102233", "facetime://+15550102233", "tel:+15550102233"])
        XCTAssertEqual(CallRoutes.options(contact: bareFirst).map(\.label), ["FaceTime Audio", "FaceTime", "Phone"])
        let smsFull = CommsContact(phones: [.init(value: "+15550102233", sources: ["sms"]), .init(value: "5550102233", sources: ["imessage"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: smsFull)), ["facetime-audio://+15550102233", "facetime://+15550102233", "tel:+15550102233"])
        // Two full numbers that merely end alike are two numbers; so is a short one nothing ends in.
        let two = CommsContact(phones: [.init(value: "+15550102233", sources: ["sms"]), .init(value: "+445550102233", sources: ["sms"]), .init(value: "5550109999", sources: ["sms"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: two)), ["tel:+15550102233", "tel:+445550102233", "tel:+5550109999"])
        // Once a number is known in full, a longer full number ending in it is still another number.
        let known = CommsContact(phones: [.init(value: "15550102233", sources: ["sms"]), .init(value: "+15550102233", sources: ["sms"]), .init(value: "+4415550102233", sources: ["sms"])])
        XCTAssertEqual(urls(CallRoutes.options(contact: known)), ["tel:+15550102233", "tel:+4415550102233"])
    }

    func testAServerWithoutSourcesKeepsTheOldMenu() {
        // nil, empty and all-unknown sources: every call a number or address could take.
        for sources in [nil, [], ["future"]] as [[String]?] {
            let c = CommsContact(phones: [.init(value: "+15550001", sources: sources)], emails: [.init(value: "a@example.test", sources: sources)])
            XCTAssertEqual(urls(CallRoutes.options(contact: c)), [
                "facetime-audio://+15550001", "facetime://+15550001", "tel:+15550001",
                "facetime-audio://a@example.test", "facetime://a@example.test",
            ])
        }
    }

    func testTheOpenThreadsNetworkLeadsEveryMenu() {
        let c = mergedPerson()
        func first(_ networks: [CommsNetwork]) -> [String] {
            let o = CallRoutes.options(contact: c, networks: networks)
            return [o.first, CallRoutes.toolbar(o).first, CallRoutes.audio(o).first, CallRoutes.video(o).first].map { $0?.url.absoluteString ?? "-" }
        }
        XCTAssertEqual(first([.telegram]), Array(repeating: "tg://resolve?domain=kev_example", count: 4))
        XCTAssertEqual(first([.whatsapp]), Array(repeating: "https://wa.me/15550003", count: 4))
        // SMS: the phone call leads (the video menu has no phone call, so FaceTime leads there).
        XCTAssertEqual(first([.sms]), ["tel:+15550001", "tel:+15550001", "tel:+15550001", "facetime://+15550001"])
        // iMessage: FaceTime leads; the toolbar's video circle puts video before audio.
        XCTAssertEqual(first([.imessage]), ["facetime-audio://+15550001", "facetime://+15550001", "facetime-audio://+15550001", "facetime://+15550001"])
        // The rest keeps one stable order behind the thread's own.
        XCTAssertEqual(urls(CallRoutes.options(contact: c, networks: [.telegram])), [
            "tg://resolve?domain=kev_example",
            "facetime-audio://+15550001", "facetime://+15550001", "tel:+15550001", "tel:+15550002",
            "facetime-audio://kev@icloud.test", "facetime://kev@icloud.test", "https://wa.me/15550003",
        ])
        XCTAssertEqual(urls(CallRoutes.toolbar(CallRoutes.options(contact: c))), [
            "facetime://+15550001", "facetime://kev@icloud.test",
            "facetime-audio://+15550001", "tel:+15550001", "tel:+15550002", "facetime-audio://kev@icloud.test",
            "https://wa.me/15550003", "tg://resolve?domain=kev_example",
        ], "no thread: video, audio, apps as before")
    }

    /// The toolbar builds from the thread's contact, Details from thread + person, the person
    /// card from the person: for one person they offer the same options.
    func testToolbarDetailsAndPersonCardAgree() {
        let person = mergedPerson()
        // The server sends a DM the person's whole contact, the open chat's own ids first.
        let thread = CommsContact(phones: Array(person.phones.reversed()), emails: Array(person.emails.reversed()), handles: Array(person.handles.reversed()))
        let toolbar = CallRoutes.options(contact: thread, networks: [.telegram])
        let details = CallRoutes.options(contact: thread.merged(with: person), networks: [.telegram])
        let card = CallRoutes.options(contact: person)
        XCTAssertEqual(toolbar, details, "the same menu, in the same order")
        XCTAssertEqual(Set(toolbar.map(\.id)), Set(card.map(\.id)))
        XCTAssertEqual(toolbar.count, card.count, "nothing twice")
        XCTAssertEqual(toolbar.first?.title, "Open in Telegram")
    }

    func testUnknownStatusFromTheServerIsNeverAdmittedByAStatusFilter() {
        var t = FixtureMessages.thread(id: "f", title: "f")
        t.status = .unknown("snoozed")
        for choice in TriageFilter.menu { XCTAssertFalse(FilterState(triage: choice).admits(t), choice.label) }
        XCTAssertTrue(FilterState().admits(t), "no status filter: shown")
    }

    private func sampleContact() -> CommsContact {
        CommsContact(phones: [.init(value: "+15550001")], emails: [.init(value: "a@example.test")],
                     handles: [.init(network: .whatsapp, value: "+15550001", kind: .phone), .init(network: .signal, value: "+15550001", kind: .phone),
                               .init(network: .telegram, value: "@alice_example", kind: .username), .init(network: .slack, value: "T1A-U2B", kind: .userId),
                               .init(network: .x, value: "42", kind: .userId)])
    }

    // MARK: FilterState

    private func thread(_ id: String, status: String?, network: String = "whatsapp", folder: String = "inbox") -> CommsThread {
        var t = FixtureMessages.thread(id: id, title: id, network: network)
        t.status = status.map(CommsThreadStatus.init(wire:))
        t.folder = CommsFolder(wire: folder)
        return t
    }

    func testTriageFilterQueryAndAdmits() {
        XCTAssertEqual(FilterState(triage: .needsAttention).query(), CommsThreadQuery(attention: true))
        XCTAssertEqual(FilterState(unread: true, networks: [.telegram], triage: .status(.handled)).query(),
                       CommsThreadQuery(unreadOnly: true, networks: [.telegram], statuses: [.handled]))
        XCTAssertTrue(FilterState(triage: .status(.low)).isFiltering)

        let attention = FilterState(triage: .needsAttention)
        XCTAssertTrue(attention.admits(thread("u", status: "urgent")))
        XCTAssertTrue(attention.admits(thread("a", status: "action-required")))
        XCTAssertFalse(attention.admits(thread("i", status: "informational")))
        XCTAssertFalse(attention.admits(thread("n", status: nil)), "no status from an older server: not admitted")
        let social = FilterState(networks: [.telegram], triage: .status(.social))
        XCTAssertTrue(social.admits(thread("s", status: "social", network: "telegram")))
        XCTAssertFalse(social.admits(thread("s", status: "social", network: "whatsapp")), "stacks with networks")
        XCTAssertFalse(FilterState(triage: .status(.social)).admits(thread("s", status: "social", folder: "archived")), "keeps the folder")
        XCTAssertFalse(FilterState(triage: .status(.social)).admits(thread("f", status: "snoozed")))
    }

    // MARK: Multi-select (phase 2b C2)

    func testStatusesAndNetworksAreMultiSelect() {
        var f = FilterState()
        f.set(.status(.urgent), true)
        f.set(.status(.social), true)
        f.set(.whatsapp, true)
        f.set(.telegram, true)
        XCTAssertEqual(f.statuses, [.urgent, .social])
        XCTAssertEqual(f.query(), CommsThreadQuery(networks: [.telegram, .whatsapp], statuses: [.urgent, .social]))
        XCTAssertTrue(f.admits(thread("u", status: "urgent", network: "telegram")))
        XCTAssertTrue(f.admits(thread("s", status: "social", network: "whatsapp")))
        XCTAssertFalse(f.admits(thread("i", status: "informational", network: "whatsapp")), "status not chosen")
        XCTAssertFalse(f.admits(thread("u2", status: "urgent", network: "signal")), "network not chosen")
        XCTAssertFalse(f.isOn(.needsAttention), "only one of its two statuses")

        f.set(.needsAttention, true)
        XCTAssertTrue(f.isOn(.needsAttention))
        XCTAssertTrue(f.isOn(.status(.actionRequired)), "the preset turns on both statuses")
        XCTAssertEqual(f.query(), CommsThreadQuery(networks: [.telegram, .whatsapp], statuses: [.social], attention: true),
                       "the preset pair goes as attention=true, the rest as status=")
        f.set(.status(.urgent), false)
        XCTAssertFalse(f.isOn(.needsAttention), "a member off: the preset is off")
        XCTAssertEqual(f.query().statuses, [.actionRequired, .social])
        f.set(.needsAttention, false)
        XCTAssertEqual(f.statuses, [.social])
        f.set(.telegram, false)
        XCTAssertEqual(f.networks, [.whatsapp])

        f.clearFilters()
        XCTAssertFalse(f.isFiltering)
        XCTAssertEqual(f.folder, .inbox, "clearing keeps the folder")
    }

    func testLiveUpsertsRespectMultipleStatuses() async throws {
        let backend = try FixtureBackend(capabilities: .success(FixtureBackend.validCapabilities))
        backend.setFiltersThreadQuery(true)
        for t in [thread("a", status: "urgent"), thread("b", status: "social"), thread("c", status: "informational")] { backend.upsertThread(t) }
        let store = ThreadListStore(backend: backend, refetchDelay: .milliseconds(1))
        store.filter = FilterState(statuses: [.urgent, .social])
        await store.loadTask?.value
        XCTAssertEqual(Set(store.threads.map(\.id)), ["a", "b"], "the server query carries both statuses")
        backend.upsertThread(thread("c", status: "social"))
        await store.apply(CommsEvent(id: "e1", kind: .threadUpdated, payload: ["threadId": "c"])).value
        XCTAssertEqual(Set(store.threads.map(\.id)), ["a", "b", "c"])
        backend.upsertThread(thread("a", status: "handled"))
        await store.apply(CommsEvent(id: "e2", kind: .threadUpdated, payload: ["threadId": "a"])).value
        XCTAssertEqual(Set(store.threads.map(\.id)), ["b", "c"])
    }

    func testMenuAndSummary() {
        XCTAssertEqual(TriageFilter.menu.map(\.label), ["Needs attention", "Urgent", "Action required", "Needs triage",
                                                        "Informational", "Low priority", "Social", "Handled"])
        XCTAssertNil(FilterState().summary(networkName: \.displayName))
        XCTAssertNil(FilterState(folder: .spam).summary(networkName: \.displayName))
        XCTAssertEqual(FilterState(unread: true, networks: [.whatsapp, .telegram], triage: .status(.urgent)).summary(networkName: \.displayName),
                       "Urgent, Unread, Telegram, WhatsApp")
    }

    func testLiveUpsertsRespectTheTriageFilter() async throws {
        let backend = try FixtureBackend(capabilities: .success(FixtureBackend.validCapabilities))
        backend.setFiltersThreadQuery(true)
        for t in [thread("t_urgent", status: "urgent"), thread("t_info", status: "informational")] { backend.upsertThread(t) }
        let store = ThreadListStore(backend: backend, refetchDelay: .milliseconds(1))
        store.filter = FilterState(triage: .needsAttention)
        await store.loadTask?.value
        XCTAssertEqual(store.threads.map(\.id), ["t_urgent"])

        // The informational thread becomes urgent: it joins; the urgent one is handled: it leaves.
        backend.upsertThread(thread("t_info", status: "urgent"))
        await store.apply(CommsEvent(id: "e1", kind: .threadUpdated, payload: ["threadId": "t_info"])).value
        XCTAssertEqual(Set(store.threads.map(\.id)), ["t_urgent", "t_info"])
        backend.upsertThread(thread("t_urgent", status: "handled"))
        await store.apply(CommsEvent(id: "e2", kind: .threadUpdated, payload: ["threadId": "t_urgent"])).value
        XCTAssertEqual(store.threads.map(\.id), ["t_info"])
    }

    func testStatusBurstWithoutAThreadReloadsTheList() async throws {
        let backend = try FixtureBackend(capabilities: .success(FixtureBackend.validCapabilities))
        backend.setFiltersThreadQuery(true)
        backend.upsertThread(thread("t1", status: "informational"))
        let store = ThreadListStore(backend: backend, refetchDelay: .milliseconds(1))
        store.filter = FilterState(triage: .needsAttention)
        await store.loadTask?.value
        XCTAssertEqual(store.threads.map(\.id), [])
        backend.upsertThread(thread("t1", status: "urgent"))
        await store.apply(CommsEvent(id: "e9", kind: .threadUpdated, payload: ["threadId": .null, "reason": "status"])).value
        XCTAssertEqual(store.threads.map(\.id), ["t1"])
    }

    // MARK: People + demo

    func testDemoPersonListsEveryConversationSharedWithThem() async throws {
        let backend = try DemoBackend.make()
        let store = PersonStore(backend: backend, personID: DemoPeople.alice)
        await store.load()
        let alice = try XCTUnwrap(store.person)
        XCTAssertEqual(alice.name, "Alice Example")
        XCTAssertEqual(Set(alice.threads.map(\.id)), ["th_stg2", "th_demo_alice_tg", "th_stg1"], "her DMs on two networks and the group she is in")
        XCTAssertEqual(alice.threads.map(\.lastActivityAt), alice.threads.map(\.lastActivityAt).sorted(by: >), "newest first")
        XCTAssertFalse(store.sharedThreads(except: "th_stg2").contains { $0.id == "th_stg2" })
        XCTAssertFalse(CallRoutes.options(contact: alice.contact).isEmpty)

        let missing = PersonStore(backend: backend, personID: "p_nobody")
        await missing.load()
        XCTAssertNil(missing.person)
        XCTAssertEqual(missing.error, "This contact is no longer available.")
    }

    func testDemoTimelineCarriesTheContactAndMembersResolveToPeople() async throws {
        let backend = try DemoBackend.make()
        let dm = TimelineStore(backend: backend, threadID: DemoBackend.aliceThreadID)
        await dm.loadLatest()
        XCTAssertEqual(dm.contact?.phones.first?.value, "+15550001")
        XCTAssertEqual(dm.thread?.personId, DemoPeople.alice)
        let group = TimelineStore(backend: backend, threadID: "th_demo_climbers")
        await group.loadLatest()
        XCTAssertNil(group.contact)
        XCTAssertEqual(group.members.compactMap(\.personId).count, 3)
    }

    func testEveryStatusChoiceShowsSomethingInTheDemo() async throws {
        let backend = try DemoBackend.make()
        for choice in TriageFilter.menu {
            let page = try await backend.threads(FilterState(triage: choice).query())
            XCTAssertFalse(page.threads.isEmpty, choice.label)
            XCTAssertTrue(page.threads.allSatisfy { choice.admits($0.status) }, choice.label)
        }
        let people = try await backend.threads(CommsThreadQuery(person: DemoPeople.maya, anyFolder: true)).threads
        XCTAssertEqual(Set(people.map(\.id)), ["th_demo_maya", "th_demo_maya_wa", "th_demo_climbers"])
    }
}
