import Foundation

/// The size, speed and bitrate of the webcam picture. The Mac menu owns the choice and sends it;
/// the phone uses the closest thing its lens can really do, and shrinks the picture itself for
/// sizes below what the lens offers.
struct CameraFormat: Equatable {
    /// Picture height in pixels; the width is always 16:9.
    var height = 1080
    var fps = 30
    /// Kilobits per second, or 0 for automatic (follows size and speed).
    var bitrateKbps = 0

    static let standard = CameraFormat()
    static let heights = [144, 240, 360, 480, 720, 1080]
    /// Sizes the lens itself captures at. Anything smaller is scaled down from 720p.
    static let lensHeights = [720, 1080]
    static let frameRates = [10, 15, 24, 30, 60]
    /// Fixed bitrates the menu offers, highest first. 0 (automatic) is offered separately.
    static let bitrates = [4000, 2000, 1000, 500, 250, 100, 50]

    /// Wire codes for heights. 720p and 1080p keep their original codes so older saved settings still read.
    private static let heightCodes = [720, 1080, 480, 360, 240, 144]
    private static let bitrateCodes = [0] + bitrates

    /// 16:9, rounded to an even number because the encoder needs one.
    var width: Int { (height * 16 / 9 + 1) & ~1 }

    /// The lens size to capture at: the wanted one if the lens has it, else the smallest one above it.
    var captureHeight: Int { Self.lensHeights.first { $0 >= height } ?? Self.lensHeights.last! }

    /// Video bits per second. Automatic keeps 1080p at 30 fps on the long-standing 8 Mbps and
    /// scales the rest from it; a fixed choice is used as is.
    var bitrate: Int {
        if bitrateKbps > 0 { return bitrateKbps * 1000 }
        let base: Int
        switch height {
        case 1080: base = 8_000_000
        case 720: base = 5_000_000
        case 480: base = 2_500_000
        case 360: base = 1_200_000
        case 240: base = 600_000
        default: base = 300_000
        }
        return fps == 60 ? base * 3 / 2 : base
    }

    /// Three bytes: height code, frames per second, bitrate code (0 automatic).
    func encoded() -> Data {
        Data([UInt8(Self.heightCodes.firstIndex(of: height) ?? 1), UInt8(fps),
              UInt8(Self.bitrateCodes.firstIndex(of: bitrateKbps) ?? 0)])
    }

    init() {}

    init(height: Int, fps: Int, bitrateKbps: Int = 0) {
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
    }

    /// Nil unless every value is one the menu offers, so a damaged message changes nothing.
    /// Two bytes (no bitrate) is the older form and means automatic bitrate.
    init?(data: Data) {
        let bytes = Array(data)
        guard bytes.count == 2 || bytes.count == 3,
              Int(bytes[0]) < Self.heightCodes.count,
              Self.frameRates.contains(Int(bytes[1])) else { return nil }
        if bytes.count == 3 {
            guard Int(bytes[2]) < Self.bitrateCodes.count else { return nil }
            bitrateKbps = Self.bitrateCodes[Int(bytes[2])]
        }
        height = Self.heightCodes[Int(bytes[0])]
        fps = Int(bytes[1])
    }

    /// The wanted frame rate if the camera can do it, otherwise the nearest slower one it can.
    /// Nil when it can't do any of them.
    static func bestFrameRate(wanted: Int, supports: (Int) -> Bool) -> Int? {
        frameRates.filter { $0 <= wanted }.reversed().first(where: supports)
    }

    /// Menu label for a bitrate in kilobits per second.
    static func bitrateTitle(_ kbps: Int) -> String {
        kbps >= 1000 ? "\(kbps / 1000) Mbps" : "\(kbps) kbps"
    }
}
