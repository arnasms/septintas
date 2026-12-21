import Foundation

/// How the phone's camera should look. The Mac menu owns the choice and sends it; the phone applies
/// whatever the lens supports and ignores the rest.
struct CameraControls: Equatable {
    /// Exposure compensation in half-stops: -4 darker ... +4 brighter. 0 leaves auto exposure alone.
    var exposure = 0
    /// White balance in kelvin, or 0 for automatic.
    var whiteBalance = 0
    /// Zoom in tenths: 10 is 1x.
    var zoom = 10
    /// Stops autofocus from hunting.
    var focusLocked = false

    static let neutral = CameraControls()
    static let exposureRange = -4...4
    static let zoomRange = 10...40
    static let kelvinRange = 2000...10_000

    var isNeutral: Bool { self == .neutral }

    var exposureStops: Float { Float(exposure) / 2 }
    var zoomFactor: Float { Float(zoom) / 10 }

    /// Four bytes: exposure (signed), white balance in hundreds of kelvin, zoom in tenths, focus lock.
    func encoded() -> Data {
        Data([UInt8(bitPattern: Int8(exposure)), UInt8(whiteBalance / 100), UInt8(zoom), focusLocked ? 1 : 0])
    }

    init() {}

    /// Nil unless every value is inside its range, so a damaged message changes nothing.
    init?(data: Data) {
        guard data.count == 4 else { return nil }
        let bytes = Array(data)
        let stops = Int(Int8(bitPattern: bytes[0]))
        let kelvin = Int(bytes[1]) * 100
        guard Self.exposureRange.contains(stops),
              kelvin == 0 || Self.kelvinRange.contains(kelvin),
              Self.zoomRange.contains(Int(bytes[2])),
              bytes[3] <= 1 else { return nil }
        exposure = stops
        whiteBalance = kelvin
        zoom = Int(bytes[2])
        focusLocked = bytes[3] == 1
    }
}
