// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import PortholeCore
@testable import PortholeHostKit

final class ApprovalTests: XCTestCase {
    /// A listening device: what the hub sends arrives on `device`.
    private func pipe() -> (host: MessageChannel, device: MessageChannel) {
        let (a, b) = PipeStream.pair()
        return (MessageChannel(a), MessageChannel(b))
    }

    private func next<T: Decodable>(_ c: MessageChannel, _ type: MessageType, as: T.Type) async throws -> T {
        try await c.expect(type, as: T.self, timeout: .seconds(2))
    }

    private func request(_ id: String = UUID().uuidString, kind: ApprovalRequest.Kind = .device) -> ApprovalRequest {
        ApprovalRequest(id: id, kind: kind, from: "Phone", secondsLeft: 90)
    }

    func testWireTypesRoundTripAndUnknownKindsAreRefusedByOldDecoders() throws {
        let r = ApprovalRequest(id: "1", kind: .question, from: "Claude", question: "Send it?", secondsLeft: 100)
        XCTAssertEqual(try JSONDecoder().decode(ApprovalRequest.self, from: JSONEncoder().encode(r)), r)
        let hello = Hello(deviceID: nil, deviceName: "Phone", kind: .approve)
        XCTAssertEqual(try JSONDecoder().decode(Hello.self, from: JSONEncoder().encode(hello)).kind, .approve)
        XCTAssertEqual(MessageType(rawValue: 80), .approvalPending)
        XCTAssertEqual(MessageType(rawValue: 81), .approvalAnswer)
        XCTAssertEqual(MessageType(rawValue: 82), .approvalClosed)
        let refused = try JSONDecoder().decode(Refused.self, from: Data(#"{"reason":"x","code":"notAsked"}"#.utf8))
        XCTAssertEqual(refused.code, .notAsked)
    }

    func testRequestsAreCutToTheLimits() {
        let long = ApprovalRequest(id: "1", kind: .question, from: String(repeating: "a", count: 500),
                                   question: String(repeating: "q", count: 5000), secondsLeft: 99_999).checked
        XCTAssertEqual(long.from.count, ApprovalRequest.maxFrom)
        XCTAssertEqual(long.question?.count, ApprovalRequest.maxQuestion)
        XCTAssertEqual(long.secondsLeft, 600)
        XCTAssertEqual(ApprovalRequest(id: "1", kind: .device, from: "x", secondsLeft: -5).checked.secondsLeft, 0)
    }

    func testAListenerGetsWhatIsWaitingAndWhatComesLater() async throws {
        let hub = ApprovalHub()
        let first = request()
        hub.open(first, deadline: Date().addingTimeInterval(90)) { _ in }
        let p = pipe()
        _ = hub.attach(key: "d1", name: "Phone", channel: p.host)
        let got = try await next(p.device, .approvalPending, as: ApprovalRequest.self)
        XCTAssertEqual(got.id, first.id)
        XCTAssertGreaterThan(got.secondsLeft, 80)

        let second = request(kind: .question)
        hub.open(second, deadline: Date().addingTimeInterval(120)) { _ in }
        let got2 = try await next(p.device, .approvalPending, as: ApprovalRequest.self)
        XCTAssertEqual(got2.id, second.id)
        XCTAssertEqual(hub.waiting.map(\.id), [first.id, second.id])
    }

    func testTheFirstAnswerWinsAndEveryoneHearsItClosed() async throws {
        let hub = ApprovalHub()
        let a = pipe(), b = pipe()
        let la = hub.attach(key: "a", name: "iPhone", channel: a.host)
        let lb = hub.attach(key: "b", name: "iPad", channel: b.host)
        let answers = Answers()
        let r = request()
        hub.open(r, deadline: Date().addingTimeInterval(90)) { answers.add($0) }
        _ = try await next(a.device, .approvalPending, as: ApprovalRequest.self)
        _ = try await next(b.device, .approvalPending, as: ApprovalRequest.self)

        XCTAssertTrue(hub.answer(ApprovalAnswer(id: r.id, allow: true), from: la))
        XCTAssertFalse(hub.answer(ApprovalAnswer(id: r.id, allow: false), from: lb), "a second answer is too late")
        XCTAssertEqual(answers.all, [true])

        let closedA = try await next(a.device, .approvalClosed, as: ApprovalClosed.self)
        let closedB = try await next(b.device, .approvalClosed, as: ApprovalClosed.self)
        XCTAssertEqual(closedA, ApprovalClosed(id: r.id, yours: true))
        XCTAssertEqual(closedB, ApprovalClosed(id: r.id, yours: nil))
        XCTAssertTrue(hub.waiting.isEmpty)
    }

    func testOfManyAnswersArrivingTogetherExactlyOneIsTaken() async {
        let hub = ApprovalHub()
        let r = request()
        let calls = Counter()
        hub.open(r, deadline: Date().addingTimeInterval(90)) { _ in calls.add() }
        let ids = (0..<8).map { i in hub.attach(key: "d\(i)", name: "D\(i)", channel: pipe().host) }
        let taken = await withTaskGroup(of: Bool.self) { group in
            for id in ids { group.addTask { hub.answer(ApprovalAnswer(id: r.id, allow: true), from: id) } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        XCTAssertEqual(taken, 1)
        XCTAssertEqual(calls.value, 1)
    }

    func testAnAnswerAtTheMacClosesItOnDevices() async throws {
        let hub = ApprovalHub()
        let p = pipe()
        let l = hub.attach(key: "a", name: "iPhone", channel: p.host)
        let closed = Answers()
        hub.onClosed = { _ in closed.add(true) }
        let r = request()
        hub.open(r, deadline: Date().addingTimeInterval(90)) { _ in XCTFail("the device didn't answer") }
        _ = try await next(p.device, .approvalPending, as: ApprovalRequest.self)
        hub.close(r.id)
        hub.close(r.id)
        let closedNote = try await next(p.device, .approvalClosed, as: ApprovalClosed.self)
        XCTAssertEqual(closedNote.id, r.id)
        XCTAssertEqual(closed.all, [true], "closing twice tells the Mac app once")
        XCTAssertFalse(hub.answer(ApprovalAnswer(id: r.id, allow: true), from: l))
    }

    func testExpiredQuestionsAndStrangersCantBeAnswered() {
        let hub = ApprovalHub()
        let r = request()
        hub.open(r, deadline: Date().addingTimeInterval(-1)) { _ in XCTFail("expired") }
        let l = hub.attach(key: "a", name: "iPhone", channel: pipe().host)
        XCTAssertFalse(hub.answer(ApprovalAnswer(id: r.id, allow: true), from: l))
        let fresh = request()
        hub.open(fresh, deadline: Date().addingTimeInterval(90)) { _ in XCTFail("not a listener") }
        XCTAssertFalse(hub.answer(ApprovalAnswer(id: fresh.id, allow: true), from: UUID()))
    }

    func testADeviceHasOneListenerAndRemovedDevicesAreDropped() {
        let hub = ApprovalHub()
        let old = hub.attach(key: "a", name: "iPhone", channel: pipe().host)
        _ = hub.attach(key: "a", name: "iPhone", channel: pipe().host)
        _ = hub.attach(key: "b", name: "iPad", channel: pipe().host)
        XCTAssertEqual(hub.listenerCount, 2)
        let r = request()
        hub.open(r, deadline: Date().addingTimeInterval(90)) { _ in XCTFail("replaced listener") }
        XCTAssertFalse(hub.answer(ApprovalAnswer(id: r.id, allow: true), from: old))
        hub.detach { $0 == "a" }
        XCTAssertFalse(hub.isListening("a"))
        XCTAssertTrue(hub.isListening("b"))
        for i in 0..<20 { _ = hub.attach(key: "k\(i)", name: "x", channel: pipe().host) }
        XCTAssertEqual(hub.listenerCount, ApprovalHub.maxListeners)
    }

    func testOpeningReportsWhoIsListening() {
        let hub = ApprovalHub()
        _ = hub.attach(key: "a", name: "iPhone", channel: pipe().host)
        let seen = Answers()
        hub.onOpened = { _, keys in seen.add(keys == ["a"]) }
        hub.open(request(), deadline: Date().addingTimeInterval(90)) { _ in }
        XCTAssertEqual(seen.all, [true])
    }

    func testOnlyTheOwnersTailnetDevicesWithAnInstallIDCanAsk() {
        let id = InstallID.from(publicKey: "phone-key")
        let mine = TailnetDevice(id: id, name: "Phone", login: "you@example.com", allowedAt: Date())
        XCTAssertTrue(mine.canAsk(ownerLogin: "YOU@example.com"))
        XCTAssertFalse(mine.canAsk(ownerLogin: "someone@example.com"))
        XCTAssertFalse(mine.canAsk(ownerLogin: nil))
        XCTAssertFalse(TailnetDevice(id: "name:Phone", name: "Phone", login: "you@example.com", allowedAt: Date()).canAsk(ownerLogin: "you@example.com"))
        XCTAssertFalse(TailnetDevice(id: id, name: "Phone", login: nil, allowedAt: Date()).canAsk(ownerLogin: "you@example.com"))
    }

    func testDevicesWithoutTheFlagDecodeAsNotAsking() throws {
        let json = #"{"id":"x","name":"Phone","login":"you@example.com","allowedAt":0}"#
        XCTAssertNil(try JSONDecoder().decode(TailnetDevice.self, from: Data(json.utf8)).asks)
    }

    func testAskPersonIsAToolWithoutAScopePrompt() {
        let tool = AITools.all.first { $0.name == "ask_person" }
        XCTAssertNotNil(tool)
        XCTAssertEqual(tool?.readOnly, true)
    }
}

private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Bool] = []
    func add(_ b: Bool) { lock.withLock { list.append(b) } }
    var all: [Bool] { lock.withLock { list } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
