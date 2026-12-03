import Foundation

// Checks the webcam adjustment message: every allowed value survives the trip, and anything
// outside its range is rejected whole so a damaged message can't change the picture.

var failed = false
func expect(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); failed = true } }

for exposure in CameraControls.exposureRange {
    for kelvin in [0, 2000, 3200, 5500, 10_000] {
        for zoom in [10, 15, 40] {
            for lock in [false, true] {
                var controls = CameraControls()
                controls.exposure = exposure
                controls.whiteBalance = kelvin
                controls.zoom = zoom
                controls.focusLocked = lock
                expect(CameraControls(data: controls.encoded()) == controls, "round trip \(controls)")
            }
        }
    }
}
expect(CameraControls().isNeutral, "default is neutral")
expect(CameraControls().exposureStops == 0 && CameraControls().zoomFactor == 1, "neutral means no change")
var darker = CameraControls(); darker.exposure = -3
expect(darker.exposureStops == -1.5, "exposure counts half-stops")

let rejected: [(String, [UInt8])] = [
    ("too short", [0, 0, 10]), ("too long", [0, 0, 10, 0, 0]), ("exposure too high", [5, 0, 10, 0]),
    ("exposure too low", [UInt8(bitPattern: -5), 0, 10, 0]), ("kelvin too low", [0, 10, 10, 0]),
    ("kelvin too high", [0, 120, 10, 0]), ("zoom below 1x", [0, 0, 9, 0]), ("zoom above 4x", [0, 0, 41, 0]),
    ("focus flag 2", [0, 0, 10, 2]),
]
for (name, bytes) in rejected {
    expect(CameraControls(data: Data(bytes)) == nil, "rejects \(name)")
}
if failed { exit(1) }
print("Camera controls passed: round trips, neutral default, half-stop exposure, nine malformed messages")
