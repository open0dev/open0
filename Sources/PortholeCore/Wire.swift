// SPDX-License-Identifier: Apache-2.0
//
// Wire framing. Every message on a Porthole stream is:
//
//   +----------------+--------+-------------------+
//   | length (u32 BE)| type u8| payload (length-1)|
//   +----------------+--------+-------------------+
//
// `length` counts the type byte plus the payload. Control messages carry JSON
// payloads; video carries a compact binary payload (see Video.swift).

import Foundation

public let portholeProtocolVersion = 1

public enum MessageType: UInt8, Sendable {
    // Handshake
    case hello = 1          // client -> host   JSON Hello
    case challenge = 2      // host   -> client JSON Challenge
    case auth = 3           // client -> host   JSON Auth
    case authOK = 4         // host   -> client JSON AuthOK
    case pairRequest = 5    // client -> host   JSON PairRequest
    case pairResponse = 6   // host   -> client JSON PairResponse
    case refused = 7        // host   -> client JSON Refused (then close)
    case waiting = 8        // host   -> client empty: the Mac is asking its person (only if Hello.canWait)

    // Session
    case ping = 16          // either way, JSON Ping
    case pong = 17          // reply,      JSON Ping (echoed)
    case videoFormat = 32   // host -> client, binary VideoFormat
    case videoFrame = 33    // host -> client, binary VideoFrame
    case requestKeyframe = 34 // client -> host, empty
    case input = 48         // client -> host, JSON InputEvent
    case quality = 35       // client -> host, JSON QualityRequest, if acceptsQuality
    case videoLayout = 36   // phone -> helper, JSON VideoLayout (help sessions)
    case textFocus = 37     // host -> client, JSON TextFocusState
    case lockState = 38     // host -> client, JSON LockState
    case unlockReady = 39   // host -> client, JSON UnlockReady
    case unlockResult = 40  // host -> client, JSON UnlockResult
    case audioFormat = 41   // host -> client, binary AudioFormat
    case audioPacket = 42   // host -> client, one compressed packet
    case displays = 43      // host -> client, JSON DisplayList
    case pushGrant = 49     // client -> host, JSON PushGrant
    case unlockKey = 50     // client -> host, JSON UnlockKey, if acceptsUnlock
    case unlock = 51        // client -> host, JSON UnlockRequest, once per session

    case clipboardRequest = 52 // client -> host, empty, if acceptsClipboard
    case audio = 53         // client -> host, JSON AudioRequest, if acceptsAudio
    case selectDisplay = 54 // client -> host, JSON DisplayRequest, if acceptsDisplays
    case pointer = 55       // client -> host, JSON PointerRequest, if acceptsPointer

    // Terminal sessions (never mixed with video or input)
    case terminalData = 64   // either way, raw bytes
    case terminalResize = 65 // client -> host, JSON TerminalSize
    case terminalReplay = 66 // host -> client, raw bytes shown without answering queries in them
    case terminalExit = 67   // host -> client, JSON TerminalExit (then close)

    // Clipboard and files, if acceptsClipboard (either way)
    case clipboard = 72     // binary ClipboardContent
    case fileOffer = 73     // JSON FileOffer
    case fileAnswer = 74    // JSON FileAnswer: accept, refuse or cancel
    case fileData = 75      // binary: id u32 | bytes
    case fileAck = 76       // JSON FileAck: how much has been written

    // Approve sessions (Hello.kind = approve), see Approvals.swift
    case approvalPending = 80 // host -> client, JSON ApprovalRequest
    case approvalAnswer = 81  // client -> host, JSON ApprovalAnswer
    case approvalClosed = 82  // host -> client, JSON ApprovalClosed

    // Calls during a session, either way, if both sides said acceptsCalls (see Call.swift)
    case callInvite = 88      // JSON CallInvite
    case callAnswer = 89      // JSON CallAnswer
    case callEnd = 90         // JSON CallEnd
    case callState = 91       // JSON CallState
    case callVideoFormat = 92 // binary VideoFormat
    case callVideoFrame = 93  // binary VideoFrame
    case callKeyframe = 94    // empty
    case callAudioFormat = 95 // binary CallAudioFormat
    case callAudioPacket = 96 // one compressed packet; may be dropped
    case fragment = 97        // a piece of a large message, if `acceptsFragments` (Fragment.swift)
}

extension MessageType {
    /// Written before anything waiting in the normal lane (see `MessageChannel`). Only small messages whose order
    /// against everything else doesn't matter: a terminal's exit must not pass the output before it, and input must
    /// not pass the clipboard, display choice, unlock or file chunks sent before it (Command-V after a paste), so
    /// input, keyframe requests and quality stay in the normal lane.
    public var isUrgent: Bool {
        switch self {
        case .ping, .pong,
             .callInvite, .callAnswer, .callEnd, .callState, .callKeyframe, .callAudioFormat, .callAudioPacket:
            return true
        default:
            return false
        }
    }
}

public struct Frame: Sendable {
    public let type: MessageType
    public let payload: Data

    public init(type: MessageType, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    public func decodeJSON<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: payload)
    }
}

public enum WireError: Error, Equatable {
    case frameTooLarge(Int)
    case emptyFrame
    case unknownType(UInt8)
    case closed
    case unexpected(String)
}

public enum Wire {
    /// Upper bound for one frame (a 4K keyframe is well under this).
    public static let maxFrameLength = 16 * 1024 * 1024
    /// For peers that haven't proved who they are.
    public static let maxUnknownPeerFrame = 64 * 1024
    /// Pings are echoed, so a big one is not answered.
    public static let maxPing = 256

    public static func encode(_ type: MessageType, _ payload: Data = Data()) -> Data {
        let length = UInt32(payload.count + 1)
        var out = Data(capacity: 5 + payload.count)
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(type.rawValue)
        out.append(payload)
        return out
    }

    public static func encodeJSON<T: Encodable>(_ type: MessageType, _ value: T) throws -> Data {
        encode(type, try JSONEncoder().encode(value))
    }
}

/// Incremental decoder: append bytes as they arrive, pull complete frames out.
public struct FrameDecoder: Sendable {
    private var buffer: [UInt8] = []
    private var readIndex = 0
    /// Frames larger than this end the connection. Small until the peer is known.
    public var limit = Wire.maxFrameLength

    public init() {}

    public mutating func append(_ data: Data) {
        buffer.append(contentsOf: data)
    }

    /// Returns the next complete frame, or nil if more bytes are needed.
    public mutating func next() throws -> Frame? {
        while true {
            let available = buffer.count - readIndex
            guard available >= 4 else { compact(); return nil }
            let length = Int(buffer[readIndex]) << 24 | Int(buffer[readIndex + 1]) << 16
                | Int(buffer[readIndex + 2]) << 8 | Int(buffer[readIndex + 3])
            guard length >= 1 else { throw WireError.emptyFrame }
            guard length <= limit else { throw WireError.frameTooLarge(length) }
            guard available >= 4 + length else { compact(); return nil }

            let typeByte = buffer[readIndex + 4]
            let payloadStart = readIndex + 5
            let payloadEnd = readIndex + 4 + length
            let payload = Data(buffer[payloadStart..<payloadEnd])
            readIndex = payloadEnd
            guard let type = MessageType(rawValue: typeByte) else {
                continue        // skipped, so newer peers can add messages
            }
            return Frame(type: type, payload: payload)
        }
    }

    private mutating func compact() {
        if readIndex > 0 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
    }
}
