import Foundation

/// The size and speed of the webcam picture. The Mac menu owns the choice and sends it; the phone
/// uses the closest thing its lens can really do.
struct CameraFormat: Equatable {
    /// Picture height in pixels; the width is always 16:9.
    var height = 1080
    var fps = 30

    static let standard = CameraFormat()
    static let heights = [720, 1080]
    static let frameRates = [24, 30, 60]

    var width: Int { height * 16 / 9 }

    /// Video bits per second. 1080p at 30 fps is the long-standing 8 Mbps; the rest scale from it.
    var bitrate: Int {
        let base = height == 720 ? 5_000_000 : 8_000_000
        return fps == 60 ? base * 3 / 2 : base
    }

    /// Two bytes: height code (0 for 720p, 1 for 1080p), then frames per second.
    func encoded() -> Data { Data([height == 720 ? 0 : 1, UInt8(fps)]) }

    init() {}

    init(height: Int, fps: Int) {
        self.height = height
        self.fps = fps
    }

    /// Nil unless both values are ones the menu offers, so a damaged message changes nothing.
    init?(data: Data) {
        guard data.count == 2, data[data.startIndex] <= 1,
              Self.frameRates.contains(Int(data[data.startIndex + 1])) else { return nil }
        height = Self.heights[Int(data[data.startIndex])]
        fps = Int(data[data.startIndex + 1])
    }

    /// The wanted frame rate if the camera can do it, otherwise the nearest slower one it can.
    /// Nil when it can't do any of them.
    static func bestFrameRate(wanted: Int, supports: (Int) -> Bool) -> Int? {
        frameRates.filter { $0 <= wanted }.reversed().first(where: supports)
    }
}
