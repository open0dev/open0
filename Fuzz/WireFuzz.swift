// SPDX-License-Identifier: Apache-2.0
// libFuzzer target for what the Mac reads from a peer before it knows who the peer is:
// frame decoding, the handshake JSON and the binary payloads. Built and run by
// .github/workflows/fuzz.yml (Linux, swiftc -sanitize=fuzzer,address); see Fuzz/README.md.

import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzz(_ start: UnsafePointer<UInt8>, _ count: Int) -> CInt {
    let bytes = Data(bytes: start, count: count)
    guard let first = bytes.first else { return 0 }

    // Feed the stream in chunks of a size taken from the input, as the network would.
    var decoder = FrameDecoder()
    var assembler = FragmentAssembler()
    decoder.limit = first & 1 == 0 ? Wire.maxUnknownPeerFrame : Wire.maxFrameLength
    let chunk = Int(first >> 1) + 1
    var offset = 1
    while offset < bytes.count {
        let end = min(offset + chunk, bytes.count)
        decoder.append(bytes.subdata(in: offset..<end))
        offset = end
        do {
            while let frame = try decoder.next() {
                handle(frame)
                // Pieces of a large message, put back together as MessageChannel does.
                if frame.type == .fragment, let whole = try assembler.add(frame.payload, limit: decoder.limit) {
                    precondition(whole.payload.count + 1 <= decoder.limit, "a reassembled message passed the limit")
                    handle(whole)
                }
            }
        } catch {
            return 0       // the host closes the connection here
        }
    }
    return 0
}

private func handle(_ frame: Frame) {
    switch frame.type {
    case .hello: _ = try? frame.decodeJSON(Hello.self)
    case .auth: _ = try? frame.decodeJSON(Auth.self)
    case .pairRequest: _ = try? frame.decodeJSON(PairRequest.self)
    case .videoFormat: _ = try? VideoFormat(decoding: frame.payload)
    case .videoFrame: _ = try? VideoFrame(decoding: frame.payload)
    case .clipboard: _ = try? ClipboardContent(decoding: frame.payload)
    case .callInvite: _ = try? frame.decodeJSON(CallInvite.self)
    case .callAnswer: _ = try? frame.decodeJSON(CallAnswer.self)
    case .callEnd: _ = try? frame.decodeJSON(CallEnd.self)
    case .callState: _ = try? frame.decodeJSON(CallState.self)
    case .callVideoFormat: _ = try? VideoFormat(decoding: frame.payload)
    case .callVideoFrame: _ = try? VideoFrame(decoding: frame.payload)
    case .callAudioFormat: _ = try? CallAudioFormat(decoding: frame.payload)
    default: break
    }
    // Encoding what was decoded must give the same bytes back.
    let again = Wire.encode(frame.type, frame.payload)
    var check = FrameDecoder()
    check.append(again)
    guard let round = try? check.next(), round.type == frame.type, round.payload == frame.payload else {
        fatalError("frame did not survive a round trip")
    }
}
