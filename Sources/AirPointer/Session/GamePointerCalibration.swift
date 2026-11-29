import AppKit
import ApplicationServices
import Carbon

struct GamePointerProfile: Codable {
    static let minecraftPresetID = "minecraft-java"
    static let cameraPresetID = "camera-test"

    let id: String
    let name: String
    var sensitivity: Double = 1
    var countsPerDegree: Double?
    fileprivate var linkedApp: GamePointerApplicationIdentity?

    var effectiveCoefficient: Double { countsPerDegree ?? (id == Self.cameraPresetID ? 20.0 / 3.0 : 1) }

    static func validCoefficient(_ value: Double) -> Bool {
        let eventCounts = value * GamePointerMotion.maxEventDegrees
        return eventCounts.isFinite && (1...Double(Int32.max)).contains(eventCounts)
    }
}

fileprivate struct GamePointerApplicationIdentity: Codable, Hashable {
    let bundleIdentifier: String
    let path: String

    init(bundleIdentifier: String, path: String) {
        self.bundleIdentifier = bundleIdentifier
        self.path = path
    }

    private enum CodingKeys: String, CodingKey { case bundleIdentifier, path }
    private enum LegacyKeys: String, CodingKey { case windowTitle }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let hadTitle = legacy.contains(.windowTitle) && (try? legacy.decodeNil(forKey: .windowTitle)) != true
        bundleIdentifier = (try? values.decode(String.self, forKey: .bundleIdentifier)) ?? ""
        path = hadTitle ? "" : (try? values.decode(String.self, forKey: .path)) ?? ""
    }

    var isValid: Bool {
        guard !bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, path.hasPrefix("/") else {
            return false
        }
        let url = URL(fileURLWithPath: path)
        return url.pathExtension.lowercased() == "app" && url.standardizedFileURL.resolvingSymlinksInPath().path == path
    }

    static func current(for app: NSRunningApplication) -> Self? {
        guard let identifier = app.bundleIdentifier, let url = app.bundleURL, url.isFileURL else { return nil }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let identity = Self(bundleIdentifier: identifier, path: canonical.path)
        guard identity.isValid, Bundle(url: canonical)?.bundleIdentifier == identifier else { return nil }
        return identity
    }
}

private struct LegacyGamePointerProfile: Decodable {
    let id: String
    let name: String
    let speed: Double
    let countsPerDegree: Double?

    var current: GamePointerProfile {
        GamePointerProfile(id: id, name: name, sensitivity: speed / 720,
                           countsPerDegree: countsPerDegree)
    }
}

struct GamePointerWindow: Hashable {
    let pid: pid_t
    let id: CGWindowID

    private var windowInfo: [String: Any]? {
        let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] ?? []
        return windows.first {
            ($0[kCGWindowNumber as String] as? CGWindowID) == id &&
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
        }
    }

    var isOpen: Bool { windowInfo != nil }

    func contains(_ anchor: CGPoint) -> Bool {
        guard let windowInfo, let frame = Self.frame(of: windowInfo) else { return false }
        return frame.contains(anchor)
    }

    private var activeFrame: CGRect? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        guard let frontWindow = Self.frontWindowInfo(pid),
              (frontWindow[kCGWindowNumber as String] as? CGWindowID) == id else { return nil }
        return Self.frame(of: frontWindow)
    }

    var isFrontmost: Bool { activeFrame != nil }

    func isFrontmost(containing anchor: CGPoint) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        return Self.selectionMatches(self, at: anchor, in: Self.onscreenWindows())
    }

    fileprivate static func current(pid: pid_t) -> Self? {
        guard pid != getpid(), let info = frontWindowInfo(pid),
              let id = info[kCGWindowNumber as String] as? CGWindowID else { return nil }
        return Self(pid: pid, id: id)
    }

    private static func frontWindowInfo(_ pid: pid_t) -> [String: Any]? {
        onscreenWindows().first {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && isUsable($0)
        }
    }

    private static func onscreenWindows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                   kCGNullWindowID) as? [[String: Any]] ?? []
    }

    fileprivate static func selectionMatches(_ target: Self, at point: CGPoint, in windows: [[String: Any]]) -> Bool {
        let front = windows.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == target.pid && isUsable($0) }
        guard (front?[kCGWindowNumber as String] as? CGWindowID) == target.id else { return false }
        // Check the ordered hits so an overlapping window cannot redirect a relative event.
        guard let hit = windows.first(where: {
            ($0[kCGWindowOwnerPID as String] as? pid_t) != getpid()
                && (0...NSWindow.Level.modalPanel.rawValue).contains($0[kCGWindowLayer as String] as? Int ?? Int.max)
                && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
                && frame(of: $0)?.contains(point) == true
        }) else { return false }
        return (hit[kCGWindowOwnerPID as String] as? pid_t) == target.pid
            && (hit[kCGWindowNumber as String] as? CGWindowID) == target.id
    }

    private static func isUsable(_ window: [String: Any]) -> Bool {
        window[kCGWindowLayer as String] as? Int == 0
            && (window[kCGWindowAlpha as String] as? Double ?? 1) > 0
            && frame(of: window) != nil
    }

    private static func frame(of window: [String: Any]) -> CGRect? {
        guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              frame.width > 0, frame.height > 0, !frame.isInfinite,
              frame.minX.isFinite, frame.minY.isFinite, frame.maxX.isFinite, frame.maxY.isFinite else { return nil }
        return frame
    }
}

// Game input targets the foreground normal window. The application name is only shown for confirmation.
private struct GamePointerForeground {
    let window: GamePointerWindow
    let identity: GamePointerApplicationIdentity?
    var appName = "The foreground app"

    static func current() -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.activationPolicy != .prohibited,
              let window = GamePointerWindow.current(pid: app.processIdentifier) else { return nil }
        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(window: window, identity: GamePointerApplicationIdentity.current(for: app),
                    appName: name.flatMap { $0.isEmpty ? nil : $0 } ?? "The foreground app")
    }
}

private struct GamePointerMeasurement {
    let startedAt: UInt64
    private(set) var counts = 0.0

    mutating func record(dx: Int64, timestamp: UInt64, sourcePID: Int64, sourceTag: Int64) {
        // Hardware events have no user process as their source. Exclude AirPointer’s own events explicitly.
        guard timestamp > startedAt, sourcePID == 0, sourceTag != GamePointerEvent.sourceTag else { return }
        counts += Double(dx)
    }

    var coefficient: Double? {
        let value = abs(counts) / 360
        return GamePointerProfile.validCoefficient(value) ? value : nil
    }
}

// The game stays active throughout a measurement. This controller owns only its temporary input tap and trial timer.
final class GamePointerSettings {
    static let shared = GamePointerSettings()
    static let didChange = Notification.Name("AirPointerGameSettingsDidChange")
    static let calibrationKey = "⌃⇧K"
    private static let profilesKey = "airPointerGameProfiles"
    private static let selectionKey = "airPointerSelectedGameProfile"
    private static let builtInProfiles = [
        GamePointerProfile(id: GamePointerProfile.minecraftPresetID, name: "Minecraft Java"),
        GamePointerProfile(id: GamePointerProfile.cameraPresetID, name: "AirPointer Camera Test"),
    ]

    struct Result {
        let profileID: String
        var window: GamePointerWindow? = nil
        var countsPerDegree: Double
        var trialCounts: Double?
    }

    private struct Trial {
        var motion = GamePointerMotion()
        let anchor: CGPoint
        let countsPerDegree: Double
        var sent = 0.0
    }

    private struct ForegroundConfirmation {
        let window: GamePointerWindow
        let profileID: String
        let expires: Double

        func matches(window: GamePointerWindow, profileID: String, now: Double) -> Bool {
            self.window == window && self.profileID == profileID && now < expires
        }
    }

    private enum Phase {
        case armed, recording(GamePointerMeasurement), trialArmed, trial(Trial)

        var needsForeground: Bool {
            switch self {
            case .armed, .trialArmed: return false
            case .recording, .trial: return true
            }
        }
    }

    private let defaults: UserDefaults
    private let observeWorkspace: Bool
    private(set) var profiles: [GamePointerProfile]
    private(set) var selectedProfileID: String
    private var windowProfiles: [GamePointerWindow: String] = [:]
    private var boundWindow: GamePointerWindow?
    private var linkingProfileID: String?
    private var foregroundConfirmation: ForegroundConfirmation?
    private var confirmationTimer: Timer?
    private var activeWindow: GamePointerWindow?
    private var phase: Phase?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var windowCheck: Timer?
    private var trialTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private(set) var result: Result?
    private(set) var status = ""
    var onSuspendPointer: (() -> Void)?
    var onNotice: ((String, String) -> Void)?

    var profile: GamePointerProfile { profiles[profileIndex] }
    var selectedWindow: GamePointerWindow? {
        guard let boundWindow, windowProfiles[boundWindow] == selectedProfileID else { return nil }
        return boundWindow
    }
    var isCalibrating: Bool { phase != nil }
    var isLinkingGame: Bool { linkingProfileID != nil }
    var isAwaitingForegroundConfirmation: Bool {
        foregroundConfirmation.map { ProcessInfo.processInfo.systemUptime < $0.expires } ?? false
    }
    var isSelectedProfileLinked: Bool { profile.linkedApp != nil }
    var target: (window: GamePointerWindow, sensitivity: Double, countsPerDegree: Double)? {
        guard let selectedWindow else { return nil }
        let profile = self.profile
        return (selectedWindow, profile.sensitivity, profile.effectiveCoefficient)
    }

    private var profileIndex: Int { profiles.firstIndex { $0.id == selectedProfileID } ?? 0 }

    private init(defaults: UserDefaults = .standard, observeWorkspace: Bool = true) {
        self.defaults = defaults
        self.observeWorkspace = observeWorkspace
        profiles = Self.loadProfiles(from: defaults)
        let chosen = defaults.string(forKey: Self.selectionKey)
        selectedProfileID = profiles.first { $0.id == chosen }?.id ?? GamePointerProfile.minecraftPresetID
        if observeWorkspace { installWorkspaceObservers() }
    }

    private static func loadProfiles(from defaults: UserDefaults) -> [GamePointerProfile] {
        let decoder = JSONDecoder()
        let saved = defaults.data(forKey: profilesKey).flatMap { data in
            (try? decoder.decode([GamePointerProfile].self, from: data))
                ?? (try? decoder.decode([LegacyGamePointerProfile].self, from: data).map(\.current))
        } ?? []
        var seen = Set<String>()
        var linkedIdentities = Set<GamePointerApplicationIdentity>()
        var profiles = saved.compactMap { profile -> GamePointerProfile? in
            guard !profile.id.isEmpty, !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(profile.id).inserted else { return nil }
            var fixed = profile
            fixed.sensitivity = profile.sensitivity.isFinite
                ? max(0, min(GamePointerMotion.maxSensitivity, profile.sensitivity)) : 1
            fixed.countsPerDegree = profile.countsPerDegree.flatMap { GamePointerProfile.validCoefficient($0) ? $0 : nil }
            fixed.linkedApp = profile.linkedApp.flatMap {
                $0.isValid && linkedIdentities.insert($0).inserted ? $0 : nil
            }
            return fixed
        }
        profiles.append(contentsOf: builtInProfiles.filter { !seen.contains($0.id) })
        return profiles
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: Self.profilesKey) }
    }

    func selectProfile(_ id: String) {
        guard !isCalibrating, !isLinkingGame, id != selectedProfileID,
              profiles.contains(where: { $0.id == id }) else { return }
        setSelectedProfile(id)
        defaults.set(id, forKey: Self.selectionKey)
        announceChange()
    }

    private func setSelectedProfile(_ id: String) {
        guard id != selectedProfileID else { return }
        clearForegroundConfirmation()
        selectedProfileID = id
        result = nil
        status = ""
    }

    func addProfile(_ label: String) {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isCalibrating, !isLinkingGame, !name.isEmpty else { return }
        if let existing = profiles.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            selectProfile(existing.id)
            return
        }
        let profile = GamePointerProfile(id: UUID().uuidString, name: name)
        profiles.append(profile)
        persist()
        selectProfile(profile.id)
    }

    func armGameLink() {
        guard !isCalibrating, !isLinkingGame else { return }
        clearForegroundConfirmation()
        linkingProfileID = selectedProfileID
        setStatus("Switch to the game and press fn ⌥ to use this profile there.")
    }

    // Called on the manual entry shortcut. Focus notifications can only stop output, never bind a game.
    func bindForegroundGame() -> Bool {
        guard !isCalibrating else { return false }
        guard let foreground = GamePointerForeground.current(), let cursor = GamePointerEvent.captureAnchor(),
              foreground.window.isFrontmost(containing: cursor) else {
            clearForegroundConfirmation()
            setStatus("Put the cursor inside the front game window, then press fn ⌥.")
            return false
        }
        return bindGame(foreground)
    }

    private func linkedProfileID(for foreground: GamePointerForeground) -> String? {
        guard let identity = foreground.identity else { return nil }
        return profiles.first { $0.linkedApp == identity }?.id
    }

    private func bindGame(_ foreground: GamePointerForeground, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        let linkedID = linkedProfileID(for: foreground)
        if let linkID = linkingProfileID {
            guard linkedID == nil || linkedID == linkID else {
                setStatus("This game already has a profile. Switch to the game you want to link.")
                return false
            }
            linkingProfileID = nil
            attachWindow(foreground.window, to: linkID)
            if let identity = foreground.identity, identity.isValid {
                profiles[profileIndex].linkedApp = identity
                persist()
                setStatus("Game linked to \(profile.name).")
            } else {
                setStatus("Using \(profile.name) for this window until it closes.")
            }
            return true
        }
        if let matchedID = windowProfiles[foreground.window] ?? linkedID {
            clearForegroundConfirmation()
            attachWindow(foreground.window, to: matchedID)
            setStatus("")
            return true
        }
        guard foregroundConfirmation?.matches(window: foreground.window, profileID: selectedProfileID, now: now) == true else {
            clearForegroundConfirmation()
            foregroundConfirmation = ForegroundConfirmation(window: foreground.window, profileID: selectedProfileID, expires: now + 6)
            if observeWorkspace {
                confirmationTimer = startTimer(every: 0.1) { [weak self] in self?.validateForegroundConfirmation() }
            }
            setStatus("\(foreground.appName) is in front. Press fn ⌥ again to use this window.")
            return false
        }
        clearForegroundConfirmation()
        attachWindow(foreground.window, to: selectedProfileID)
        setStatus("")
        return true
    }

    private func attachWindow(_ window: GamePointerWindow, to profileID: String) {
        setSelectedProfile(profileID)
        windowProfiles[window] = profileID
        boundWindow = window
    }

    private func clearForegroundConfirmation() {
        foregroundConfirmation = nil
        confirmationTimer?.invalidate()
        confirmationTimer = nil
    }

    private func cancelForegroundConfirmation() {
        guard foregroundConfirmation != nil else { return }
        clearForegroundConfirmation()
        setStatus("")
    }

    private func validateForegroundConfirmation() {
        guard let confirmation = foregroundConfirmation else { return }
        if !isAwaitingForegroundConfirmation || !confirmation.window.isFrontmost {
            cancelForegroundConfirmation()
        }
    }

    func setSensitivity(_ value: Double) {
        guard !isCalibrating, !isLinkingGame, value.isFinite else { return }
        let clamped = max(0, min(GamePointerMotion.maxSensitivity, value))
        let sensitivity = (clamped * 100).rounded() / 100
        guard profile.sensitivity != sensitivity else { return }
        profiles[profileIndex].sensitivity = sensitivity
        persist()
        announceChange()
    }

    func armMeasurement() {
        arm(.armed, instruction: "Return to the game, place the cursor inside its window, then press \(Self.calibrationKey) to start.")
    }

    func armTrial() {
        guard result?.window != nil else { return }
        guard CGPreflightPostEventAccess() else { setStatus("Allow AirPointer in Accessibility to try a turn."); return }
        arm(.trialArmed, instruction: "Note the starting heading in the game, then press \(Self.calibrationKey) to try a 90° turn.")
    }

    func cancelCalibration() {
        if isCalibrating {
            finish("Game calibration canceled.")
        } else if isLinkingGame {
            linkingProfileID = nil
            setStatus("Game linking canceled.")
        } else {
            cancelForegroundConfirmation()
        }
    }

    func applyTrialAngle(_ actualAngle: Double) {
        guard !isCalibrating, var result, result.profileID == selectedProfileID,
              let trialCounts = result.trialCounts else { return }
        let degrees = abs(actualAngle)
        guard degrees.isFinite, degrees > 0, degrees <= 360,
              GamePointerProfile.validCoefficient(trialCounts / degrees) else {
            setStatus("Enter the measured turn in degrees, greater than 0 and no more than 360.")
            return
        }
        result.countsPerDegree = trialCounts / degrees
        result.trialCounts = nil
        self.result = result
        setStatus("The measured turn corrected the sensitivity. Save to use it in this game.")
    }

    func saveResult() {
        guard !isCalibrating, let result, result.profileID == selectedProfileID else { return }
        profiles[profileIndex].countsPerDegree = result.countsPerDegree
        self.result = nil
        persist()
        setStatus("Game calibration saved.")
    }

    private func arm(_ phase: Phase, instruction: String) {
        guard !isCalibrating, !isLinkingGame else { return }
        guard CGPreflightListenEventAccess() || CGRequestListenEventAccess() else {
            setStatus("Allow AirPointer in System Settings › Privacy & Security › Input Monitoring, then try again.")
            return
        }
        let types: [CGEventType] = [.keyDown, .mouseMoved]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            if let context {
                Unmanaged<GamePointerSettings>.fromOpaque(context).takeUnretainedValue().receive(type, event)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            setStatus("AirPointer could not listen to mouse movement. Check Input Monitoring and try again.")
            return
        }
        self.tap = tap
        tapSource = source
        clearForegroundConfirmation()
        self.phase = phase
        onSuspendPointer?()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        setStatus(instruction)
    }

    private func installWorkspaceObservers() {
        let notifications = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(notifications.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                             object: nil, queue: .main) { [weak self] notice in
            guard let self, let app = notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if let confirmation = self.foregroundConfirmation, confirmation.window.pid != app.processIdentifier {
                self.cancelForegroundConfirmation()
            }
            guard let window = self.activeWindow, self.phase?.needsForeground == true,
                  app.processIdentifier != window.pid else { return }
            self.finish("The game lost focus. Start again to measure or try a turn.")
        })
        workspaceObservers.append(notifications.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification,
                                                             object: nil, queue: .main) { [weak self] notice in
            guard let self, let app = notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  self.foregroundConfirmation?.window.pid == app.processIdentifier else { return }
            self.cancelForegroundConfirmation()
        })
        workspaceObservers.append(notifications.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                             object: nil, queue: .main) { [weak self] notice in
            guard let self, let app = notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if self.foregroundConfirmation?.window.pid == app.processIdentifier { self.cancelForegroundConfirmation() }
            let windowCount = self.windowProfiles.count
            self.windowProfiles = self.windowProfiles.filter { $0.key.pid != app.processIdentifier }
            if self.boundWindow?.pid == app.processIdentifier { self.boundWindow = nil }
            if self.activeWindow?.pid == app.processIdentifier {
                self.finish("The game closed. Open it again before calibrating.")
            } else if self.windowProfiles.count != windowCount {
                self.announceChange()
            }
        })
    }

    private func validateWindow() {
        guard let window = activeWindow else { return }
        if !window.isOpen {
            windowProfiles.removeValue(forKey: window)
            if boundWindow == window { boundWindow = nil }
            finish("The game window closed. Open it again before calibrating.")
        } else if phase?.needsForeground == true, !window.isFrontmost {
            finish("The game lost focus. Start again to measure or try a turn.")
        }
    }

    private func isFrontmost(_ window: GamePointerWindow) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
    }

    private func calibrationForeground(requireMeasuredWindow: Bool = false) -> GamePointerWindow? {
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let window = GamePointerWindow.current(pid: pid), let cursor = GamePointerEvent.captureAnchor(),
           window.isFrontmost(containing: cursor), !requireMeasuredWindow || isTrialWindow(window) {
            return window
        }
        let windowDescription = requireMeasuredWindow ? "the window you measured" : "the game window"
        let instruction = "Put the cursor inside \(windowDescription) and press \(Self.calibrationKey)."
        setStatus(instruction)
        onNotice?("Bring the game to the front", instruction)
        return nil
    }

    private func isTrialWindow(_ window: GamePointerWindow) -> Bool {
        result?.profileID == selectedProfileID && result?.window == window
    }

    private func lockCalibrationWindow(_ window: GamePointerWindow) {
        activeWindow = window
        windowCheck = startTimer(every: 0.15) { [weak self] in self?.validateWindow() }
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            finish("Input monitoring stopped. Start the measurement again.")
            return
        }
        guard let phase else { return }
        if phase.needsForeground {
            guard let window = activeWindow, isFrontmost(window) else {
                finish("The game lost focus. Start again to measure or try a turn.")
                return
            }
        }
        if type == .mouseMoved, case .recording(var measurement) = phase {
            let dx = event.getIntegerValueField(.mouseEventDeltaX)
            guard dx != 0 else { return }
            guard let window = activeWindow, window.isFrontmost else {
                finish("The selected game window lost focus. Start again to measure a turn.")
                return
            }
            measurement.record(dx: dx, timestamp: event.timestamp,
                               sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
                               sourceTag: event.getIntegerValueField(.eventSourceUserData))
            self.phase = .recording(measurement)
            return
        }
        guard type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == kVK_ANSI_K,
              event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
              event.flags.intersection([.maskControl, .maskShift, .maskCommand, .maskAlternate, .maskSecondaryFn])
                  == [.maskControl, .maskShift] else { return }
        switch phase {
        case .armed:
            guard let window = calibrationForeground() else { return }
            lockCalibrationWindow(window)
            result?.trialCounts = nil
            self.phase = .recording(GamePointerMeasurement(startedAt: event.timestamp))
            setStatus("Recording. Turn 360° in one direction and press \(Self.calibrationKey) at the landmark.")
            onNotice?("Recording game turn", "Turn a full circle, then press \(Self.calibrationKey).")
        case .recording(let measurement):
            guard let window = activeWindow, window.isFrontmost else {
                finish("The selected game window lost focus. Start again to measure a turn.")
                return
            }
            guard let coefficient = measurement.coefficient else {
                finish("Too little horizontal movement was recorded. Turn a full circle and try again.")
                onNotice?("Measure again", "Return to Settings to start another turn.")
                return
            }
            result = Result(profileID: selectedProfileID, window: window, countsPerDegree: coefficient)
            finish("Full turn recorded. Save the measurement or try a 90° turn.")
            onNotice?("Game turn recorded", "Return to Settings to review the result.")
        case .trialArmed:
            guard let window = calibrationForeground(requireMeasuredWindow: true) else { return }
            guard let result, let anchor = GamePointerEvent.captureAnchor(), window.contains(anchor) else {
                finish("Could not start the test turn. Try again with the game in front.")
                return
            }
            var trial = Trial(anchor: anchor, countsPerDegree: result.countsPerDegree)
            trial.motion.enqueue(SIMD2(90, 0))
            lockCalibrationWindow(window)
            self.result?.trialCounts = nil
            self.phase = .trial(trial)
            trialTimer = startTimer(every: GamePointerMotion.sendInterval) { [weak self] in self?.sendTrial() }
            setStatus("Sending the test turn.")
            onNotice?("Sending the test turn", "Let the camera settle before reading its heading.")
        case .trial:
            break
        }
    }

    private func sendTrial() {
        guard case .trial(var trial) = phase, let window = activeWindow else { return }
        guard isFrontmost(window) else { finish("The game lost focus before the test turn finished."); return }
        let now = ProcessInfo.processInfo.systemUptime
        if let counts = trial.motion.nextEvent(now: now, speed: GamePointerMotion.maxSpeed,
                                               countsPerDegree: trial.countsPerDegree) {
            guard window.isFrontmost(containing: trial.anchor) else {
                finish("The selected game window moved or lost focus during the test turn.")
                return
            }
            guard GamePointerEvent.post(counts, at: trial.anchor) else {
                finish("The test turn could not send mouse input. Check Accessibility and try again.")
                return
            }
            trial.motion.commit(counts, now: ProcessInfo.processInfo.systemUptime, countsPerDegree: trial.countsPerDegree)
            trial.sent += Double(counts.x)
        }
        if trial.motion.hasSendableMotion(countsPerDegree: trial.countsPerDegree) {
            phase = .trial(trial)
        } else {
            result?.trialCounts = abs(trial.sent)
            finish("Test turn sent. Read the actual turn in the game, then enter it here.")
            onNotice?("Test turn sent", "Read the actual turn before returning to Settings.")
        }
    }

    private func startTimer(every seconds: TimeInterval, action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in action() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func finish(_ message: String) {
        phase = nil
        activeWindow = nil
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tapSource = nil
        tap = nil
        windowCheck?.invalidate()
        windowCheck = nil
        trialTimer?.invalidate()
        trialTimer = nil
        setStatus(message)
    }

    private func setStatus(_ message: String) {
        status = message
        announceChange()
    }

    private func announceChange() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    static func runChecks() throws {
        var measurement = GamePointerMeasurement(startedAt: 100)
        measurement.record(dx: 2400, timestamp: 99, sourcePID: 0, sourceTag: 0)
        measurement.record(dx: 2400, timestamp: 110, sourcePID: 7, sourceTag: 0)
        measurement.record(dx: 2400, timestamp: 120, sourcePID: 0, sourceTag: GamePointerEvent.sourceTag)
        guard measurement.coefficient == nil else { throw LessonError.message("Calibration admitted input outside the physical measurement.") }
        measurement.record(dx: -2500, timestamp: 130, sourcePID: 0, sourceTag: 0)
        measurement.record(dx: 100, timestamp: 140, sourcePID: 0, sourceTag: 0)
        guard measurement.coefficient == 2400.0 / 360 else { throw LessonError.message("Calibration did not preserve the signed horizontal sum.") }

        let suite = "airpointer.check-game-profiles.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw LessonError.message("Could not isolate game settings checks.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("bad profile data".utf8), forKey: profilesKey)
        let settings = GamePointerSettings(defaults: defaults, observeWorkspace: false)
        settings.setSensitivity(3)
        settings.result = Result(profileID: settings.selectedProfileID, countsPerDegree: measurement.coefficient!, trialCounts: 600)
        settings.applyTrialAngle(75)
        settings.saveResult()
        settings.selectProfile("camera-test")
        settings.setSensitivity(0.5)
        let reloaded = GamePointerSettings(defaults: defaults, observeWorkspace: false)
        guard reloaded.profile.id == "camera-test", reloaded.profile.sensitivity == 0.5, reloaded.profile.countsPerDegree == nil else {
            throw LessonError.message("Game profiles should persist independent settings and their selected profile.")
        }
        reloaded.selectProfile("minecraft-java")
        guard reloaded.profile.sensitivity == 3, reloaded.profile.countsPerDegree == 8 else {
            throw LessonError.message("Saving a calibration should retain the selected game’s slider and measured trial correction.")
        }
        defaults.set(Data(#"[{"id":"minecraft-java","name":"Minecraft Java","speed":360,"countsPerDegree":8}]"#.utf8), forKey:profilesKey)
        let migrated=GamePointerSettings(defaults:defaults,observeWorkspace:false)
        guard migrated.profile.sensitivity==0.5,migrated.profile.countsPerDegree==8 else{
            throw LessonError.message("A saved speed slider must migrate to its original sensitivity and keep calibration.")
        }
        migrated.selectProfile(GamePointerProfile.cameraPresetID)
        guard migrated.profile.effectiveCoefficient == 20.0 / 3.0,
              migrated.selectedWindow == nil else {
            throw LessonError.message("The camera preset must provide its calibrated coefficient without binding an app.")
        }
        migrated.selectProfile(GamePointerProfile.minecraftPresetID)

        let legacyLinks = Data(#"[{"id":"legacy","name":"Legacy Java","sensitivity":2,"countsPerDegree":8,"linkedApp":{"bundleIdentifier":"old.java","path":"/Applications/Java.app","windowTitle":"Old title"}},{"id":"legacy-executable","name":"Legacy executable","sensitivity":3,"linkedApp":{"path":"/usr/bin/java"}}]"#.utf8)
        defaults.set(legacyLinks, forKey: profilesKey)
        let cleaned = GamePointerSettings(defaults: defaults, observeWorkspace: false)
        let legacy = cleaned.profiles.first(where: { $0.id == "legacy" })
        guard legacy?.linkedApp == nil, legacy?.countsPerDegree == 8, legacy?.sensitivity == 2,
              cleaned.profiles.first(where: { $0.id == "legacy-executable" })?.linkedApp == nil else {
            throw LessonError.message("Migrate away window-title and executable links while retaining profile values.")
        }
        migrated.persist()

        let stableIdentity = GamePointerApplicationIdentity(bundleIdentifier: "example.game",
                                                            path: "/Applications/Example Game.app")
        let runtimeIdentity = GamePointerApplicationIdentity(bundleIdentifier: "old.java", path: "/usr/bin/java")
        guard stableIdentity.isValid, !runtimeIdentity.isValid,
              !GamePointerApplicationIdentity(bundleIdentifier: "", path: "/Applications/Game.app").isValid else {
            throw LessonError.message("Only a canonical application bundle and nonempty bundle identifier can be linked.")
        }
        let unknown = GamePointerForeground(window: .init(pid: 13, id: 103), identity: stableIdentity)
        let runtime = GamePointerForeground(window: .init(pid: 15, id: 105), identity: nil, appName: "java")
        let otherWindow = GamePointerForeground(window: .init(pid: 15, id: 106), identity: nil, appName: "java")
        let now = ProcessInfo.processInfo.systemUptime
        migrated.addProfile("Example Game")
        let customID = migrated.selectedProfileID
        migrated.setSensitivity(2)
        guard !migrated.bindGame(unknown, now: now), migrated.selectedWindow == nil else {
            throw LessonError.message("A fresh application must not get a profile on the first press.")
        }
        migrated.armGameLink()
        guard migrated.bindGame(runtime), !migrated.isLinkingGame, !migrated.isSelectedProfileLinked,
              migrated.target?.window == runtime.window else {
            throw LessonError.message("An unbundled game must retain session-only selection.")
        }
        migrated.armGameLink()
        guard migrated.bindGame(unknown), migrated.isSelectedProfileLinked,
              migrated.target?.window == unknown.window else {
            throw LessonError.message("Explicit linking must pair a stable bundle with the selected profile.")
        }
        let reopened = GamePointerSettings(defaults: defaults, observeWorkspace: false)
        reopened.selectProfile(GamePointerProfile.minecraftPresetID)
        let restarted = GamePointerForeground(window: .init(pid: 14, id: 104), identity: stableIdentity)
        guard reopened.bindGame(restarted), reopened.selectedProfileID == customID,
              reopened.target?.window == restarted.window, reopened.profile.sensitivity == 2,
              defaults.string(forKey: selectionKey) == GamePointerProfile.minecraftPresetID else {
            throw LessonError.message("Bundle links survive restart without saving the automatically chosen selection.")
        }

        reopened.addProfile("Runtime window profile")
        let sessionID = reopened.selectedProfileID
        guard !reopened.bindGame(runtime, now: now), reopened.selectedWindow == nil,
              !reopened.bindGame(otherWindow, now: now + 1), reopened.selectedWindow == nil else {
            throw LessonError.message("An unnamed game and each changed foreground window need their own confirmation.")
        }
        reopened.cancelForegroundConfirmation()
        guard !reopened.bindGame(otherWindow, now: now + 2),
              !reopened.bindGame(otherWindow, now: now + 9),
              reopened.bindGame(otherWindow, now: now + 10),
              reopened.target?.window == otherWindow.window, !reopened.isSelectedProfileLinked,
              !reopened.bindGame(runtime, now: now + 11),
              reopened.bindGame(runtime, now: now + 12) else {
            throw LessonError.message("Only a matching second press within six seconds can create a session binding.")
        }
        reopened.result = Result(profileID: sessionID, window: runtime.window, countsPerDegree: 8)
        guard reopened.isTrialWindow(runtime.window), !reopened.isTrialWindow(otherWindow.window) else {
            throw LessonError.message("A calibration trial must return to the exact window measured by the user.")
        }
        reopened.selectProfile(GamePointerProfile.cameraPresetID)
        let renamed = GamePointerForeground(window: otherWindow.window, identity: nil, appName: "Renamed window owner")
        guard reopened.bindGame(renamed, now: now + 13), reopened.selectedProfileID == sessionID,
              reopened.target?.window == otherWindow.window,
              defaults.string(forKey: selectionKey) == GamePointerProfile.cameraPresetID else {
            throw LessonError.message("A confirmed window should re-enter using its session profile even if the visible name changes.")
        }
        let fresh = GamePointerSettings(defaults: defaults, observeWorkspace: false)
        guard fresh.selectedProfileID == GamePointerProfile.cameraPresetID, fresh.target == nil,
              !fresh.bindGame(otherWindow, now: now + 14), !fresh.isSelectedProfileLinked else {
            throw LessonError.message("Runtime window and automatic profile selection must stay out of preferences.")
        }
        fresh.selectProfile(GamePointerProfile.minecraftPresetID)
        guard !fresh.isAwaitingForegroundConfirmation, !fresh.bindGame(otherWindow, now: now + 15) else {
            throw LessonError.message("Changing profiles must invalidate a pending confirmation.")
        }

        func row(_ window: GamePointerWindow, width: Double = 80, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
            [kCGWindowOwnerPID as String: window.pid, kCGWindowNumber as String: window.id,
             kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: ["X": 0.0, "Y": 0.0, "Width": width, "Height": 75.0]]
        }
        let point = CGPoint(x: 30, y: 25)
        let uncovered = row(runtime.window)
        let overlay = row(unknown.window, layer: NSWindow.Level.floating.rawValue)
        let serverSurface = row(unknown.window, layer: Int(Int32.max) - 17)
        guard GamePointerWindow.selectionMatches(runtime.window, at: point, in: [uncovered]),
              GamePointerWindow.selectionMatches(runtime.window, at: point, in: [serverSurface, uncovered]),
              !GamePointerWindow.selectionMatches(runtime.window, at: point, in: [overlay, uncovered]),
              !GamePointerWindow.selectionMatches(runtime.window, at: point, in: [row(otherWindow.window), uncovered]),
              !GamePointerWindow.selectionMatches(runtime.window, at: CGPoint(x: 150, y: 25), in: [uncovered]),
              !GamePointerWindow.selectionMatches(runtime.window, at: point, in: [row(runtime.window, width: 0)]) else {
            throw LessonError.message("The cursor must hit the exact, visible foreground window without an overlapping interactive window.")
        }
        print("PASS: calibration and trial, sensitivity migration, title-free foreground targeting, session reuse and explicit bundle linking")
    }
}

func runGamePointerCalibrationChecks() throws {
    try GamePointerSettings.runChecks()
}
