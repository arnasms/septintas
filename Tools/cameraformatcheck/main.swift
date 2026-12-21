import Foundation

// Checks the webcam size/speed/bitrate message, the capture-size choice and the frame-rate fallback.

var failed = false
func expect(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); failed = true } }

var pairs = 0
for height in CameraFormat.heights {
    for fps in CameraFormat.frameRates {
        for kbps in [0] + CameraFormat.bitrates {
            let format = CameraFormat(height: height, fps: fps, bitrateKbps: kbps)
            expect(CameraFormat(data: format.encoded()) == format, "round trip \(height)p\(fps) \(kbps)k")
            pairs += 1
        }
    }
}
expect(CameraFormat.standard == CameraFormat(height: 1080, fps: 30), "default stays 1080p30")
expect(CameraFormat.standard.bitrate == 8_000_000, "default keeps the old 8 Mbps")
expect(CameraFormat(height: 1080, fps: 60).bitrate > CameraFormat.standard.bitrate, "60 fps gets more bits")
expect(CameraFormat(height: 720, fps: 30).bitrate < CameraFormat.standard.bitrate, "720p gets fewer bits")
expect(CameraFormat(height: 144, fps: 30).bitrate < CameraFormat(height: 240, fps: 30).bitrate, "144p gets fewer bits than 240p")
expect(CameraFormat(height: 1080, fps: 30, bitrateKbps: 50).bitrate == 50_000, "fixed bitrate is used as is")

// Older Macs send two bytes; 720p and 1080p keep their codes.
expect(CameraFormat(data: Data([0, 30])) == CameraFormat(height: 720, fps: 30), "old 720p message")
expect(CameraFormat(data: Data([1, 24])) == CameraFormat(height: 1080, fps: 24), "old 1080p message")

let widths = Dictionary(uniqueKeysWithValues: CameraFormat.heights.map { ($0, CameraFormat(height: $0, fps: 30).width) })
expect(widths == [144: 256, 240: 426, 360: 640, 480: 854, 720: 1280, 1080: 1920], "16:9 even widths \(widths)")
for height in CameraFormat.heights {
    let capture = CameraFormat(height: height, fps: 30).captureHeight
    expect(capture == (height == 1080 ? 1080 : 720), "\(height)p captures at \(capture)p")
}

for (name, bytes) in [("too short", [1]), ("too long", [1, 30, 0, 0]), ("height code 6", [6, 30]),
                      ("fps 25", [1, 25]), ("fps 0", [1, 0]), ("fps 120", [1, 120]),
                      ("bitrate code 8", [1, 30, 8])] as [(String, [UInt8])] {
    expect(CameraFormat(data: Data(bytes)) == nil, "rejects \(name)")
}

expect(CameraFormat.bestFrameRate(wanted: 60, supports: { _ in true }) == 60, "60 when possible")
expect(CameraFormat.bestFrameRate(wanted: 60, supports: { $0 <= 30 }) == 30, "60 falls back to 30")
expect(CameraFormat.bestFrameRate(wanted: 60, supports: { $0 == 24 }) == 24, "falls back past 30 to 24")
expect(CameraFormat.bestFrameRate(wanted: 30, supports: { $0 == 60 }) == nil, "never goes faster than asked")
expect(CameraFormat.bestFrameRate(wanted: 10, supports: { $0 >= 15 }) == nil, "nothing slow enough gives nil")

if failed { exit(1) }
print("Camera format passed: \(pairs) size/speed/bitrate combos round trip, old two-byte messages read, seven malformed messages rejected, capture sizes, frame-rate fallback")
