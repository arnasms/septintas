# septintas

Turns an old iPhone into a screen and a webcam for your Mac, at the same time, over the USB cable.

The name is Lithuanian for "seventh", after the iPhone 7 it was built on.

<!-- Demo video and screenshots go here. -->

## Why it exists

iOS only lets the foreground app use the camera, so running a webcam app like Camo means the phone can't also show anything useful. septintas is one app that does both jobs.

## What it does

- **Extended Display:** the iPhone becomes an extended display for the Mac. The display exists only while the mode is on, so windows return to your other screens when it stops.
- **Dashboard:** Claude and Codex usage limits and cost, what's playing, and your next calendar events.
- **Webcam:** the front camera can be used on the Mac for Zoom, Meet and the like. It runs underneath whichever mode is on screen.

## Before you try it

This is a personal project. I use it with TrollStore on my iPhone 7 and my Mac, and that's the only setup it has been tested on. You'll need:

- An iPhone 7 on iOS 15.8.6 with [TrollStore](https://github.com/opa334/TrollStore) installed. The phone app isn't on the App Store and is fakesigned for TrollStore.
- A Mac on macOS 14 or later, with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
- [OBS](https://obsproject.com) installed for the webcam. OBS itself can stay closed.
- [CodexBar](https://github.com/steipete/CodexBar) installed for the dashboard's usage numbers. It doesn't need to be running.

## Set up with an agent

Copy this prompt into a coding agent on your Mac that can run terminal commands. It will handle the setup it can automate and walk you through the steps that need your phone or a system permission.

```text
Set up septintas on my Mac and iPhone. Use https://github.com/arnasms/septintas:
if we're already in its checkout, use it and keep any existing changes; otherwise
clone it. Then follow docs/SETUP.md.
```

## Ways you can help out

### Pull requests
This project has only been tested on my personal iPhone 7 and Mac with Sequoia and my specific machine setup (OBS + CodexBar). 
Very appreciated PRs would be:
- making the layout work on other iPhones
- making the Mac companion app more independent from OBS and CodexBar

It already does everything I built it for, so I'm not planning new features myself. Feature PRs are still welcome, and widgets are modular, so you can add your own.

### Donations
Would go towards an Apple Developer account ($99/year), which would let the project:
1. ship a signed Mac app you can just download, instead of building and self-signing it yourself
2. have its own webcam instead of borrowing OBS's
3. get the phone app onto the App Store, so it works without TrollStore

## How it works

```
Mac menu bar app (Mac/)                          iPhone app (Phone/)
  Virtual display -> screen capture -> H.264  ---USB-->  decoder -> full-screen view
  OBS Virtual Camera <- decoder               <--USB---  H.264 <- front camera
```

- **USB link:** the phone listens on a port, and the Mac reaches it through usbmuxd. No Wi-Fi involved.
- **Webcam on/off:** it turns on the moment an app opens the camera, and off a few seconds after the last app closes it. macOS counts our own feed as using the camera, so the Mac learns when apps let go from the line Control Center logs for its camera indicator. Reading that line needs an admin account, and a macOS update could change it; then the webcam stays on until you turn it off from the menu. It also stops when the Mac sleeps.
- **Dashboard data:** the Mac gathers it in `Mac/DashboardMode.swift` and sends only what changed. The phone saves the last limits and calendar, so the mode can appear before fresh numbers arrive.
- **Now Playing:** runs `Helpers/NowPlaying` inside `/usr/bin/perl`, because macOS gives plain apps nothing.

Transitions, colour rules and other behaviour details are in [docs/DESIGN.md](docs/DESIGN.md).

## Building

```bash
./scripts/build-mac.sh
```

Builds the Mac app and signs it with a local certificate, so macOS keeps the Screen Recording permission between builds.

```bash
./scripts/build-phone.sh
```

Makes `build/i7.ipa`, without needing Xcode's iOS platform download. Install it with TrollStore, and install newer builds the same way to update.

## Automating iPhone sleep prevention

Other Mac apps, Shortcuts and scheduled jobs can call:

```bash
open 'septintas://sleep-prevention/off'  # Allow iPhone Auto-Lock
```

```bash
open 'septintas://sleep-prevention/on'   # Keep the iPhone awake
```

The built Mac app has to be registered with Launch Services first. The companion starts if necessary, and the choice persists across launches, so commands also work while the phone is disconnected.

`off` lets iOS use its configured Auto-Lock delay; it doesn't lock the phone immediately. Once the phone is locked, unlock it and bring septintas to the foreground to reconnect. The "Waiting for your Mac" screen always allows Auto-Lock.

## Adding a mode

A mode is anything the phone's screen shows. The connection, webcam and always-on screen keep running underneath.

1. Add a case to `ModeID` in `Shared/Wire.swift`, with its menu title.
2. Add a `PhoneMode` in `Phone/Modes.swift`: a view, what to do with data from the Mac, and a call to `onReady` once it has something to show.
3. Add a `MacMode` in `Mac/Modes.swift`: gathers the data and sends it with `send`.

The compiler flags the two `switch` statements to fill in (`makePhoneMode`, `makeMacMode`), and the menu lists the new mode by itself. Data travels as `MessageType.modeData`; the format is up to the mode.

## Adding a dashboard widget

The dashboard has two equal slots, controlled on the phone. Swipe up for the next widget or down
for the previous one. Both slots use the same circular list: Usage, Calendar and music, Clock.
Each slot remembers its choice across app launches and reconnects. Duplicates are allowed; changing
one slot never changes the other. Calendar and its expanding/collapsing music card stay together.
Clock uses the phone's local time and date, without any Mac data.

1. Add a self-contained `DashboardWidget` in `Phone/` (see `ClockDashboardWidget` in
   `Phone/DashboardWidgets.swift`). Return its view, lay out within its bounds, implement
   `setWidgetBackgroundAlpha` for the entrance/exit, and optionally implement `tick()` and
   `apply(_:)`. The dashboard handles foreground colour transitions and the shared pixel shift.
2. Register a factory in `dashboardWidgets` at the end of `Phone/DashboardMode.swift`. Give it a
   unique, stable ID, an accessibility title and a position in the swipe order. Factories must create
   independent instances because both slots can show the same widget. Keep registered IDs stable
   to preserve saved choices; removed IDs fall back to the slot's default.
3. If it needs new Mac data, add optional fields to `DashboardUpdate` in `Shared/Dashboard.swift`
   and gather/send them from `Mac/DashboardMode.swift`. No Mac controls are needed.
4. Add a `previewWidgets` case to `Tools/dashcheck/main.swift` and run
   `./scripts/check-dashboard.sh`. Check actual swipes on the phone too.

Widgets are retained and updated in each slot so adjacent pages are ready before a drag begins.
Only the current page and its two neighbours are attached as visible pages. Mac sources continue
running while Dashboard is active, including for widgets currently off screen. This keeps swipes
instant and data fresh, and avoids restarting the usage CLI/calendar/helper on every swipe. The
existing polling intervals and stop-on-mode-exit behaviour are unchanged.

## Testing without the phone

`Tools/fakephone` stands in for the iPhone on the Mac. Start it, then open the Mac app with `I7_DIRECT_PORT=27077` to connect to it instead of USB. `I7_TEST_CAMERA=1` also starts the webcam straight away.

`Tools/dashcheck` draws the phone's real dashboard to a PNG, and `Tools/shadercheck` renders the waiting screen and transitions frame by frame. Run `./scripts/check-dashboard.sh` to render the dashboard variants and check calendar capacity.
Live mode swaps and widget swipes still need checking on the phone.

Landscape layout checks in `check-dashboard.sh` cover SE (568×320), iPhone 7, Plus, mini, asymmetric left/right notches, and Max (932×430), with explicit safe-area insets. They assert slot containment, the original iPhone 7 frames, and unclipped waiting/welcome text after live resizing. PNGs in `build/widget-check` include widget combinations and music. Insets are injected only by the check harness; the app uses UIKit’s live safe area. Metal backgrounds are not captured by these layer renders. Physical-device rotation, notch/home-indicator behavior, swipe feel, and entrance/disconnect animations still need device checks.

### Phone webcam controls

Choose Front or Back in the Mac menu’s Webcam Camera submenu. The choice is saved on the Mac and sent again on reconnect; it does not turn the webcam on. The phone shows no webcam controls or status overlay. Switching cameras or landscape orientation restarts capture and H.264 with a fresh keyframe, without changing the wire protocol.

Webcam Adjustments in the same menu sets Exposure (±2 stops in half-stop steps), White Balance (Auto or 3200–7500 K), Zoom (1–4×) and Focus (Auto or Locked); Reset returns everything to automatic. The Mac saves the choices and sends them on every connect and change, and the phone applies them live, including after a Front/Back switch, limited to what that lens supports (the front camera has no focus control, for example). They don't turn the webcam on. Physical-device check: change each setting while a Mac camera client is open and confirm the picture changes without a restart, on both lenses.

Webcam Video in the same menu sets Resolution (1080p, 720p, 480p, 360p, 240p or 144p), Frame Rate (60, 30, 24, 15 or 10 fps) and Bitrate (Auto, or a fixed 4 Mbps down to 50 kbps). The default is 1080p at 30 fps with Auto bitrate, as before. Picking one restarts the phone's camera for a moment. The lens captures at 1080p or 720p; anything smaller is captured at 720p and shrunk on the phone before encoding, and the Mac stretches it back to 720p before handing it to the OBS camera, so it looks low-res while apps still get a normal frame size. The phone uses the closest frame rate the lens can really do (the wanted one or the nearest slower one). Auto bitrate follows the size: 8 Mbps at 1080p, 5 at 720p, 2.5 at 480p, 1.2 at 360p, 0.6 at 240p, 0.3 at 144p, 1.5× that at 60 fps. A fixed bitrate is a cap, so low ones give heavy blocking, but the hardware encoder has a floor per size: on a Mac encoder, 1080p doesn't go below about 1.7 Mbps and 720p below about 0.9, while 144p holds 50 kbps. For the most damage, drop the resolution too. Physical-device check: try the sizes and the lowest bitrates on both lenses with a Mac camera client open, confirm the picture resumes, and watch whether the iPhone 7 encoder holds 50 kbps at 1080p without the webcam stopping.

Camera interruptions or startup failures may require turning webcam off and on from the Mac menu. Backgrounding or disconnecting stops capture.

Device validation checklist: switch Front/Back repeatedly while a Mac camera client is open; rotate between landscape orientations; unplug during switching; background and reconnect; deny camera permission; interrupt capture with another camera user. Confirm the first picture after each switch decodes, the selected lens matches the picture, and capture stops on disconnect/background. These require physical-device testing.
