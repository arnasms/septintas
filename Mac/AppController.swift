import AppKit
import ServiceManagement
import EventKit

/// The menu bar item, plus the decisions about what should be running right now.
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let link = PhoneLink()
    private let camera = VirtualCamera()
    private let decoder = CameraDecoder()
    private let calendarPermissionStore = EKEventStore()
    private var calendarRequestPending = false

    private var connection: WireConnection?
    private var mode: MacMode?
    private let modeLock = NSLock()

    private var backCamera: Bool {
        get { UserDefaults.standard.bool(forKey: "backCamera") }
        set { UserDefaults.standard.set(newValue, forKey: "backCamera") }
    }
    private func sendCameraPosition() {
        connection?.send(.setCameraPosition, Data([backCamera ? 1 : 0]))
    }

    private var cameraControls: CameraControls {
        get { UserDefaults.standard.data(forKey: "cameraControls").flatMap(CameraControls.init(data:)) ?? .neutral }
        set {
            UserDefaults.standard.set(newValue.encoded(), forKey: "cameraControls")
            sendCameraControls()
        }
    }
    private func sendCameraControls() {
        connection?.send(.setCameraControls, cameraControls.encoded())
    }

    private var cameraFormat: CameraFormat {
        get { UserDefaults.standard.data(forKey: "cameraFormat").flatMap(CameraFormat.init(data:)) ?? .standard }
        set {
            UserDefaults.standard.set(newValue.encoded(), forKey: "cameraFormat")
            sendCameraFormat()
        }
    }
    private func sendCameraFormat() {
        connection?.send(.setCameraFormat, cameraFormat.encoded())
    }

    private var cameraOn = false
    /// You turned the webcam off while an app still has it open, so don't turn it straight back on.
    private var cameraHeldOff = false
    private var cameraLastInUse = Date.distantPast
    /// Tells when the last app stops watching, so the webcam can turn itself off.
    private let viewers = CameraViewers()
    /// Whether Control Center last listed an app watching the OBS camera; nil until it has said anything.
    private var cameraWatched: Bool?
    /// An app has been seen watching since the webcam turned on. Turning off only follows an app
    /// letting go, so a client Control Center never lists keeps the webcam on as before.
    private var cameraHadViewer = false
    private var autoOff: DispatchWorkItem?
    private var loggedWebcamFrame = false
    /// An app holding the camera shouldn't turn the webcam straight back on as the Mac goes to sleep.
    private var asleep = false

    private var sleepPreventionEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "sleepPrevention") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sleepPrevention") }
    }

    private func sendSleepPrevention() {
        connection?.send(.setSleepPrevention, Data([sleepPreventionEnabled && !asleep ? 1 : 0]))
    }

    /// Also works when Launch Services starts the companion to handle the URL.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme?.lowercased() == "septintas", url.host == "sleep-prevention",
                  url.query == nil, url.fragment == nil, url.user == nil, url.password == nil,
                  url.port == nil else { continue }
            switch url.path {
            case "/on": sleepPreventionEnabled = true
            case "/off": sleepPreventionEnabled = false
            default: continue
            }
            sendSleepPrevention()
        }
    }

    private var selectedMode: ModeID {
        get {
            let raw = UserDefaults.standard.integer(forKey: "mode")
            guard let byte = UInt8(exactly: raw), let mode = ModeID(rawValue: byte),
                  ModeID.selectableCases.contains(mode) else { return .secondDisplay }
            return mode
        }
        set { UserDefaults.standard.set(Int(newValue.rawValue), forKey: "mode") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: "mode") == nil {
            selectedMode = .secondDisplay
        }
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        decoder.onFrame = { [weak self] frame in
            guard let self else { return }
            if !self.loggedWebcamFrame {
                self.loggedWebcamFrame = true
                NSLog("i7: first webcam frame, %dx%d", CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame))
            }
            self.camera.enqueue(frame)
        }
        decoder.onNeedsKeyframe = { [weak self] in self?.connection?.send(.cameraKeyframeRequest) }

        link.onConnected = { [weak self] connection in self?.attach(connection) }
        link.onDisconnected = { [weak self] in self?.detach() }
        link.start()

        // macOS reports the camera being opened right away. The timer picks up a camera that
        // appears after launch, and anything the report misses.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkCameraDemand() }
        viewers.onChange = { [weak self] cameras in self?.viewersChanged(cameras) }
        viewers.start()

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.asleep = true
            self?.sendSleepPrevention()
            self?.link.setSuspended(true)
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.asleep = false
            self?.link.setSuspended(false)
            self?.sendSleepPrevention()
            self?.checkCameraDemand()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewers.stop()
        camera.stop()
        mode?.stop()
    }

    // MARK: Connection

    private func attach(_ newConnection: WireConnection) {
        guard !asleep else { newConnection.close(); return }
        connection = newConnection
        newConnection.onMessage = { [weak self, weak newConnection] type, payload in
            guard let self, self.connection === newConnection else { return }
            self.received(type, payload)
        }
        newConnection.start()
        sendCameraPosition()
        sendCameraControls()
        sendCameraFormat()
        sendSleepPrevention()
        activate(selectedMode)
        if ProcessInfo.processInfo.environment["I7_TEST_CAMERA"] != nil {
            setCamera(true)
        }
        checkCameraDemand()
    }

    private func detach() {
        connection = nil
        deactivateMode()
        setCamera(false)
        cameraHeldOff = false
    }

    /// Runs on the connection's read thread.
    private func received(_ type: MessageType, _ payload: Data) {
        switch type {
        case .cameraVideo:
            guard let packet = VideoPacket(data: payload) else { return }
            decoder.decode(packet)
        case .modeData:
            modeLock.lock()
            let current = mode
            modeLock.unlock()
            current?.receive(payload)
        case .hello, .setMode, .setCamera, .cameraKeyframeRequest, .setSleepPrevention, .setCameraPosition, .setCameraControls, .setCameraFormat:
            break
        }
    }

    // MARK: Modes

    private func activate(_ id: ModeID) {
        guard let connection else { return }
        deactivateMode()
        // The phone gets its view ready first, so it's listening by the time data starts flowing.
        connection.send(.setMode, Data([id.rawValue]))
        let new = makeMacMode(id)
        modeLock.lock()
        mode = new
        modeLock.unlock()
        new.start { [weak connection] data, droppable in
            connection?.send(.modeData, data, droppable: droppable) ?? false
        }
    }

    private func deactivateMode() {
        modeLock.lock()
        let old = mode
        mode = nil
        modeLock.unlock()
        old?.stop()
    }

    // MARK: Webcam

    private func checkCameraDemand() {
        camera.watchUsage { [weak self] in self?.checkCameraDemand() }
        guard connection != nil, !cameraOn, !asleep else { return }
        if camera.isInUse {
            cameraLastInUse = Date()
            if !cameraHeldOff {
                // This also catches apps that open a camera for a moment just to look at it. Our own
                // feed keeps the camera "in use", so turning off follows Control Center instead.
                setCamera(true)
            }
        } else if Date().timeIntervalSince(cameraLastInUse) >= 2 {
            // An app can drop the camera for a moment when its feed stops, so "turned off" only
            // ends once the camera has stayed free. Turning on never waits for this.
            cameraHeldOff = false
        }
    }

    private func setCamera(_ on: Bool) {
        guard on != cameraOn else { return }
        NSLog("i7: webcam %@", on ? "on" : "off")
        if on {
            guard connection != nil, camera.start() else { return }
            cameraOn = true
            // Control Center may already have listed the app that opened the camera.
            cameraHadViewer = cameraWatched == true
            connection?.send(.setCamera, Data([1]))
        } else {
            cameraOn = false
            cameraHadViewer = false
            autoOff?.cancel()
            autoOff = nil
            connection?.send(.setCamera, Data([0]))
            camera.stop()
            decoder.reset()
        }
    }

    private func viewersChanged(_ cameras: Set<String>) {
        guard let id = camera.uniqueID else { return }
        cameraWatched = cameras.contains(id)
        if cameraWatched == true, cameraOn { cameraHadViewer = true }
        considerAutoOff()
    }

    /// Turns the webcam off a few seconds after the last app watching it lets go. The wait covers an
    /// app reopening the camera, or one app handing over to another.
    private func considerAutoOff() {
        guard cameraOn, cameraHadViewer, cameraWatched == false else {
            autoOff?.cancel()
            autoOff = nil
            return
        }
        guard autoOff == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoOff = nil
            guard self.cameraOn, self.cameraHadViewer, self.cameraWatched == false else { return }
            NSLog("i7: no app is watching the webcam any more")
            self.setCamera(false)
            // Our own feed can count as "in use" for a moment after it stops; don't turn back on for that.
            self.cameraHeldOff = true
        }
        autoOff = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Keep the app identity stable; webcam state is shown in the menu.
    private func updateIcon() {
        statusItem.button?.image = NSImage(
            systemSymbolName: "iphone.landscape",
            accessibilityDescription: "septintas")
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let phone = NSMenuItem(title: connection == nil ? "Waiting for the iPhone app…" : "iPhone connected", action: nil, keyEquivalent: "")
        phone.isEnabled = false
        menu.addItem(phone)
        menu.addItem(.separator())

        for id in ModeID.selectableCases {
            let item = NSMenuItem(title: id.title, action: #selector(pickMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(id.rawValue)
            item.state = id == selectedMode ? .on : .off
            menu.addItem(item)
        }

        let sizeItem = NSMenuItem(title: "Screen Size", action: nil, keyEquivalent: "")
        let sizes = NSMenu()
        for size in ScreenSize.allCases {
            let item = NSMenuItem(title: size.title, action: #selector(pickSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = size.rawValue
            item.state = size == ScreenSize.saved ? .on : .off
            sizes.addItem(item)
        }
        sizeItem.submenu = sizes
        menu.addItem(sizeItem)

        let accountsItem = NSMenuItem(title: "Dashboard Accounts", action: nil, keyEquivalent: "")
        let accounts = NSMenu()
        let available = DashboardAccounts.available()
        let picked = DashboardAccounts.selected(from: available)
        let hint = NSMenuItem(title: "Pick two to show", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        accounts.addItem(hint)
        for account in available {
            let item = NSMenuItem(title: account.menuTitle, action: #selector(pickAccount(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = account.id
            item.state = picked.contains(account) ? .on : .off
            accounts.addItem(item)
        }
        accountsItem.submenu = accounts
        menu.addItem(accountsItem)

        if !CGPreflightScreenCaptureAccess() {
            let item = NSMenuItem(title: "Allow Screen Recording…", action: #selector(askScreenRecording), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !FileManager.default.isExecutableFile(atPath: "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI") {
            let item = NSMenuItem(title: "Usage needs CodexBar — Setup…", action: #selector(showUsageSetup), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if let title = CalendarSetup(authorization: EKEventStore.authorizationStatus(for: .event)).menuTitle {
            let item = NSMenuItem(title: title, action: #selector(showCalendarSetup), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())

        if !camera.isAvailable {
            let item = NSMenuItem(title: "Webcam needs OBS — Setup…", action: #selector(showWebcamSetup), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        } else {
            let webcam = NSMenuItem(title: "Webcam", action: #selector(toggleCamera), keyEquivalent: "")
            webcam.target = self
            webcam.state = cameraOn ? .on : .off
            webcam.isEnabled = connection != nil
            menu.addItem(webcam)
            let lens = NSMenuItem(title: "Webcam Camera", action: nil, keyEquivalent: "")
            let choices = NSMenu()
            for (index, title) in ["Front", "Back"].enumerated() {
                let choice = NSMenuItem(title: title, action: #selector(pickCameraPosition(_:)), keyEquivalent: "")
                choice.target = self
                choice.tag = index
                choice.state = (index == 1) == backCamera ? .on : .off
                choices.addItem(choice)
            }
            lens.submenu = choices
            menu.addItem(lens)
            let video = NSMenuItem(title: "Webcam Video", action: nil, keyEquivalent: "")
            video.submenu = videoMenu()
            menu.addItem(video)
            let adjust = NSMenuItem(title: "Webcam Adjustments", action: nil, keyEquivalent: "")
            adjust.submenu = adjustmentsMenu()
            menu.addItem(adjust)
        }
        // The setup-checks branch supplies an actionable setup dialog instead.
        // Add inline requirements only to the passive placeholder used without that branch.
        if let item = menu.items.last, item.title == "Webcam needs OBS's virtual camera", item.action == nil {
            let requirements = NSMenu()
            for text in ["Install OBS and start its Virtual Camera once.",
                         "Allow the camera extension in System Settings.",
                         "OBS can then stay closed.",
                         "Display and dashboard work without OBS."] {
                let requirement = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                requirement.isEnabled = false
                requirements.addItem(requirement)
            }
            item.submenu = requirements
            item.isEnabled = true
        }
        menu.addItem(.separator())

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func pickMode(_ sender: NSMenuItem) {
        guard let id = ModeID(rawValue: UInt8(sender.tag)), id != selectedMode else { return }
        selectedMode = id
        activate(id)
    }

    @objc private func pickSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let size = ScreenSize(rawValue: raw) else { return }
        ScreenSize.saved = size
        (mode as? SecondDisplayMacMode)?.changeSize(size)
    }

    @objc private func pickAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let account = DashboardAccount(id: id) else { return }
        DashboardAccounts.toggle(account)
    }

    @objc private func askScreenRecording() {
        setupHelp("Allow Screen Recording", "Screen sharing needs Screen Recording access. In System Settings → Privacy & Security → Screen Recording (or Screen & System Audio Recording), enable septintas. Quit and reopen septintas if macOS asks, then reconnect the iPhone.")
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    private func setupHelp(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc private func showUsageSetup() {
        setupHelp("Usage numbers need CodexBar", "Install CodexBar at /Applications/CodexBar.app with its bundled Contents/Helpers/CodexBarCLI executable, then open CodexBar and configure your providers. If CodexBar is already installed, update or reinstall it to restore the CLI. CodexBar can stay closed afterward. Reopen this menu to check again. The other dashboard widgets work without it.")
    }

    @objc private func showWebcamSetup() {
        setupHelp("Set up the webcam", "Install OBS Studio 30 or later in Applications and open it. Click Start Virtual Camera in Controls and follow the extension approval prompt. On macOS 14, check System Settings → Privacy & Security → Security; on newer macOS, check General → Login Items & Extensions for OBS’s camera or media extension. Once installed, stop the virtual camera and quit OBS so septintas can supply its frames. Reopen this menu to check again, then select OBS Virtual Camera in your video app. The display and dashboard work without OBS.")
    }

    @objc private func showCalendarSetup() {
        let setup = CalendarSetup(authorization: EKEventStore.authorizationStatus(for: .event))
        switch setup {
        case .request, .upgrade:
            guard !calendarRequestPending else { return }
            calendarRequestPending = true
            // Retain the store until EventKit finishes, even if the controller goes away.
            let store = calendarPermissionStore
            store.requestFullAccessToEvents { [weak self, store] granted, error in
                DispatchQueue.main.async {
                    _ = store
                    guard let self else { return }
                    self.calendarRequestPending = false
                    if let error {
                        self.setupHelp("Calendar access failed", error.localizedDescription)
                    } else if granted {
                        self.setupHelp("Calendar access allowed", "Reconnect the iPhone to refresh the calendar. Reopen this menu to check setup again.")
                    } else {
                        self.setupHelp("Calendar needs Full Access", "Open System Settings → Privacy & Security → Calendars and give septintas Full Access. Add Events Only cannot read upcoming events. After changing access, reconnect the iPhone to refresh the calendar, then reopen this menu to check again.")
                    }
                }
            }
        case .settings:
            setupHelp("Calendar needs Full Access", "Open System Settings → Privacy & Security → Calendars and give septintas Full Access. Add Events Only cannot read upcoming events. After changing access, reconnect the iPhone to refresh the calendar, then reopen this menu to check again.")
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
        case .restricted:
            setupHelp("Calendar access is restricted", "macOS policy prevents Calendar access. Ask the administrator managing this Mac to allow Calendar access for septintas. The app cannot request permission while this restriction applies.")
        case .ready:
            break
        }
    }

    /// Each choice carries the change it makes; picking one applies it to the saved controls.
    private typealias ControlChange = (inout CameraControls) -> Void

    private func adjustmentsMenu() -> NSMenu {
        let current = cameraControls
        let menu = NSMenu()
        func group(_ title: String, _ choices: [(String, Bool, ControlChange)]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (name, selected, change) in choices {
                let choice = NSMenuItem(title: name, action: #selector(pickControl(_:)), keyEquivalent: "")
                choice.target = self
                choice.representedObject = change as ControlChange
                choice.state = selected ? .on : .off
                sub.addItem(choice)
            }
            item.submenu = sub
            menu.addItem(item)
        }
        group("Exposure", CameraControls.exposureRange.reversed().map { half in
            let title = half == 0 ? "Auto" : String(format: "%+.1f", Double(half) / 2)
            return (title, current.exposure == half, { $0.exposure = half })
        })
        let balances: [(String, Int)] = [("Auto", 0), ("Warm light (3200 K)", 3200), ("Fluorescent (4000 K)", 4000),
                                         ("Daylight (5500 K)", 5500), ("Cloudy (6500 K)", 6500), ("Shade (7500 K)", 7500)]
        group("White Balance", balances.map { name, kelvin in
            (name, current.whiteBalance == kelvin, { $0.whiteBalance = kelvin })
        })
        group("Zoom", [10, 15, 20, 30, 40].map { tenths in
            let title = tenths % 10 == 0 ? "\(tenths / 10)×" : String(format: "%.1f×", Double(tenths) / 10)
            return (title, current.zoom == tenths, { $0.zoom = tenths })
        })
        group("Focus", [("Auto", !current.focusLocked, { $0.focusLocked = false }),
                        ("Locked", current.focusLocked, { $0.focusLocked = true })])
        menu.addItem(.separator())
        let reset = NSMenuItem(title: "Reset", action: #selector(pickControl(_:)), keyEquivalent: "")
        reset.target = self
        reset.representedObject = { (controls: inout CameraControls) in controls = .neutral } as ControlChange
        reset.isEnabled = !current.isNeutral
        menu.addItem(reset)
        return menu
    }

    /// Picking a size, speed or bitrate restarts the phone's camera for a moment, unlike the live adjustments.
    private func videoMenu() -> NSMenu {
        let current = cameraFormat
        let menu = NSMenu()
        func group(_ title: String, _ choices: [(String, CameraFormat)]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (name, format) in choices {
                let choice = NSMenuItem(title: name, action: #selector(pickFormat(_:)), keyEquivalent: "")
                choice.target = self
                choice.representedObject = format.encoded()
                choice.state = format == current ? .on : .off
                sub.addItem(choice)
            }
            item.submenu = sub
            menu.addItem(item)
        }
        func with(_ change: (inout CameraFormat) -> Void) -> CameraFormat {
            var next = current
            change(&next)
            return next
        }
        group("Resolution", CameraFormat.heights.reversed().map { height in
            ("\(height)p", with { $0.height = height })
        })
        group("Frame Rate", CameraFormat.frameRates.reversed().map { fps in
            ("\(fps) fps", with { $0.fps = fps })
        })
        group("Bitrate", [("Auto", with { $0.bitrateKbps = 0 })] + CameraFormat.bitrates.map { kbps in
            (CameraFormat.bitrateTitle(kbps), with { $0.bitrateKbps = kbps })
        })
        return menu
    }

    @objc private func pickFormat(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? Data, let format = CameraFormat(data: data) else { return }
        cameraFormat = format
    }

    @objc private func pickControl(_ sender: NSMenuItem) {
        guard let change = sender.representedObject as? ControlChange else { return }
        var next = cameraControls
        change(&next)
        cameraControls = next
    }

    @objc private func pickCameraPosition(_ sender: NSMenuItem) {
        backCamera = sender.tag == 1
        sendCameraPosition()
    }

    @objc private func toggleCamera() {
        let turningOff = cameraOn
        setCamera(!cameraOn)
        cameraHeldOff = turningOff
    }

    @objc private func toggleLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }
}
