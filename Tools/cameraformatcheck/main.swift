import Foundation

// Checks the webcam size/speed message and the frame-rate fallback.

var failed = false
func expect(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); failed = true } }

for height in CameraFormat.heights {
    for fps in CameraFormat.frameRates {
        let format = CameraFormat(height: height, fps: fps)
        expect(CameraFormat(data: format.encoded()) == format, "round trip \(height)p\(fps)")
    }
}
expect(CameraFormat.standard == CameraFormat(height: 1080, fps: 30), "default stays 1080p30")
expect(CameraFormat.standard.bitrate == 8_000_000, "default keeps the old 8 Mbps")
expect(CameraFormat(height: 1080, fps: 60).bitrate > CameraFormat.standard.bitrate, "60 fps gets more bits")
expect(CameraFormat(height: 720, fps: 30).bitrate < CameraFormat.standard.bitrate, "720p gets fewer bits")
expect(CameraFormat(height: 720, fps: 30).width == 1280 && CameraFormat(height: 1080, fps: 30).width == 1920, "16:9 widths")

for (name, bytes) in [("too short", [1]), ("too long", [1, 30, 0]), ("height code 2", [2, 30]),
                      ("fps 25", [1, 25]), ("fps 0", [1, 0]), ("fps 120", [1, 120])] as [(String, [UInt8])] {
    expect(CameraFormat(data: Data(bytes)) == nil, "rejects \(name)")
}

expect(CameraFormat.bestFrameRate(wanted: 60, supports: { _ in true }) == 60, "60 when possible")
expect(CameraFormat.bestFrameRate(wanted: 60, supports: { $0 <= 30 }) == 30, "60 falls back to 30")
expect(CameraFormat.bestFrameRate(wanted: 60, supports: { $0 == 24 }) == 24, "falls back past 30 to 24")
expect(CameraFormat.bestFrameRate(wanted: 30, supports: { $0 == 60 }) == nil, "never goes faster than asked")
expect(CameraFormat.bestFrameRate(wanted: 24, supports: { $0 >= 30 }) == nil, "nothing slow enough gives nil")

if failed { exit(1) }
print("Camera format passed: all six size/speed pairs round trip, six malformed messages rejected, frame-rate fallback")
