import Foundation
import CoreMedia

/// Converts 4-byte length-prefixed AVCC H.264 NAL units emitted by Apple VideoToolbox into
/// Annex-B start-code (`0x00 0x00 0x00 0x01`) NAL units expected by WebRTC RTP H.264 packetizers,
/// reusing a pre-allocated contiguous buffer to eliminate per-frame heap allocations.
public final class H264AnnexBPacketizer {
    private static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
    private var scratchBuffer: ContiguousArray<UInt8>

    public init(initialCapacity: Int = 512 * 1024) {
        self.scratchBuffer = ContiguousArray<UInt8>()
        self.scratchBuffer.reserveCapacity(initialCapacity)
    }

    /// Converts a raw AVCC buffer + optional SPS/PPS parameter sets into Annex-B inside `scratchBuffer`
    /// and invokes `body` with an unsafe buffer view without copying.
    public func convertInPlace(
        avccBytes: UnsafeRawBufferPointer,
        nalLengthHeaderBytes: Int = 4,
        isKeyframe: Bool,
        sps: UnsafeRawBufferPointer? = nil,
        pps: UnsafeRawBufferPointer? = nil,
        _ body: (UnsafeBufferPointer<UInt8>) -> Void
    ) -> Bool {
        scratchBuffer.removeAll(keepingCapacity: true)

        if isKeyframe {
            if let sps, sps.count > 0 {
                scratchBuffer.append(contentsOf: Self.startCode)
                scratchBuffer.append(contentsOf: sps.bindMemory(to: UInt8.self))
            }
            if let pps, pps.count > 0 {
                scratchBuffer.append(contentsOf: Self.startCode)
                scratchBuffer.append(contentsOf: pps.bindMemory(to: UInt8.self))
            }
        }

        guard nalLengthHeaderBytes == 4 || nalLengthHeaderBytes == 2 || nalLengthHeaderBytes == 1 else {
            return false
        }

        var offset = 0
        let total = avccBytes.count
        let rawPtr = avccBytes.bindMemory(to: UInt8.self)

        while offset + nalLengthHeaderBytes <= total {
            let nalLength: Int
            switch nalLengthHeaderBytes {
            case 4:
                nalLength = (Int(rawPtr[offset]) << 24)
                    | (Int(rawPtr[offset + 1]) << 16)
                    | (Int(rawPtr[offset + 2]) << 8)
                    | Int(rawPtr[offset + 3])
            case 2:
                nalLength = (Int(rawPtr[offset]) << 8) | Int(rawPtr[offset + 1])
            default:
                nalLength = Int(rawPtr[offset])
            }
            offset += nalLengthHeaderBytes

            guard nalLength > 0, offset + nalLength <= total else {
                return false
            }

            scratchBuffer.append(contentsOf: Self.startCode)
            let slice = UnsafeBufferPointer(rebasing: rawPtr[offset..<(offset + nalLength)])
            scratchBuffer.append(contentsOf: slice)
            offset += nalLength
        }

        guard offset == total, !scratchBuffer.isEmpty else {
            return false
        }

        scratchBuffer.withUnsafeBufferPointer { ptr in
            body(ptr)
        }
        return true
    }

    /// Pure convenience helper used by cross-platform unit test vectors.
    public static func convertAVCCToAnnexB(
        avccData: Data,
        isKeyframe: Bool,
        sps: Data? = nil,
        pps: Data? = nil
    ) -> Data? {
        let packetizer = H264AnnexBPacketizer(initialCapacity: avccData.count + 128)
        var result: Data?
        let ok = avccData.withUnsafeBytes { avccRaw in
            if let sps, let pps {
                return sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw in
                        packetizer.convertInPlace(
                            avccBytes: avccRaw,
                            isKeyframe: isKeyframe,
                            sps: spsRaw,
                            pps: ppsRaw
                        ) { outBuf in
                            result = Data(buffer: outBuf)
                        }
                    }
                }
            } else {
                return packetizer.convertInPlace(
                    avccBytes: avccRaw,
                    isKeyframe: isKeyframe,
                    sps: nil,
                    pps: nil
                ) { outBuf in
                    result = Data(buffer: outBuf)
                }
            }
        }
        return ok ? result : nil
    }
}
