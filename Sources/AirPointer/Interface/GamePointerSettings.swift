import AppKit

// The game settings share the pointer settings page but keep each game’s calibration and rate separate.
final class GamePointerSettingsView: NSStackView {
    private let settings = GamePointerSettings.shared
    private let games = NSPopUpButton()
    private let add = RemoteButton("Add…", style: .tertiary, height: 30)
    private let link = RemoteButton("Link Game…", style: .tertiary, height: 30)
    private let speed = NSSlider(value: 1, minValue: 0, maxValue: GamePointerMotion.maxSensitivity,
                                 target: nil, action: nil)
    private let speedValue = rkLabel("", 13, .medium)
    private let help = rkWrap("", 12)
    private let status = rkWrap("", 12, .labelColor)
    private let measure = RemoteButton("Calibrate…", style: .secondary, height: 32)
    private let cancel = RemoteButton("Cancel", style: .tertiary, height: 32)
    private let save = RemoteButton("Save", style: .secondary, height: 32)
    private let tryTurn = RemoteButton("Try a 90° Turn", style: .tertiary, height: 32)
    private let actualAngle = NSTextField()
    private let applyAngle = RemoteButton("Use Angle", style: .secondary, height: 30)
    private var observer: NSObjectProtocol?
    private lazy var resultRow = rkHStack([save, tryTurn], spacing: 8)
    private lazy var angleRow = rkHStack([actualAngle, applyAngle], spacing: 8)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        detachesHiddenViews = true
        games.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        games.cell?.lineBreakMode = .byTruncatingTail
        games.target = self
        games.action = #selector(selectGame)
        games.setAccessibilityLabel("Game profile")
        add.target = self
        add.action = #selector(addGame)
        link.target = self
        link.action = #selector(linkGame)

        speed.target = self
        speed.action = #selector(sliderChanged)
        speed.isContinuous = true
        speed.setAccessibilityLabel("Game sensitivity")
        speedValue.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        speedValue.setContentHuggingPriority(.required, for: .horizontal)
        measure.target = self
        measure.action = #selector(arm)
        cancel.target = self
        cancel.action = #selector(cancelMeasurement)
        save.target = self
        save.action = #selector(saveMeasurement)
        tryTurn.target = self
        tryTurn.action = #selector(armTrial)
        actualAngle.placeholderString = "Actual angle in degrees"
        actualAngle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actualAngle.setAccessibilityLabel("Actual test turn in degrees")
        actualAngle.target = self
        actualAngle.action = #selector(applyTrialAngle)
        applyAngle.target = self
        applyAngle.action = #selector(applyTrialAngle)

        addRow(rkWrap("Place the cursor inside the game and press fn ⌥. If asked, press it again to use that window for this session.", 12))
        addRow(rkHStack([games, add, link]))
        addRow(rkHStack([speed, speedValue], spacing: 12))
        addRow(help)
        addRow(rkHStack([measure, cancel, rkSpacer()], spacing: 8))
        addRow(status)
        addRow(resultRow)
        addRow(angleRow)

        observer = NotificationCenter.default.addObserver(forName: GamePointerSettings.didChange,
                                                           object: settings, queue: .main) { [weak self] _ in
            self?.render()
        }
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func addRow(_ row: NSView) {
        row.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    private func render() {
        let profile = settings.profile
        if games.itemTitles != settings.profiles.map(\.name) {
            games.removeAllItems()
            games.addItems(withTitles: settings.profiles.map(\.name))
        }
        if let index = settings.profiles.firstIndex(where: { $0.id == profile.id }) { games.selectItem(at: index) }

        speed.doubleValue = profile.sensitivity
        let counts = profile.effectiveCoefficient * profile.sensitivity
        let sensitivity = String(format: "%.2f× · %.2f counts/°", profile.sensitivity, counts)
        rkSetText(speedValue, sensitivity)
        speed.setAccessibilityValueDescription(sensitivity)
        let explanation = profile.countsPerDegree == nil
            ? "Counts sent per degree of case rotation. Adjust by feel or measure a full turn with a real mouse."
            : "At 1×, the camera follows the case angle. Measure again after changing the game’s mouse sensitivity."
        rkSetText(help, explanation)

        let busy = settings.isCalibrating || settings.isLinkingGame
        link.title = settings.isSelectedProfileLinked ? "Relink Game…" : "Link Game…"
        for control in [games, add, link, speed] as [NSControl] { control.isEnabled = !busy }
        measure.isEnabled = !busy
        measure.title = settings.result == nil ? "Calibrate…" : "Measure Again"
        cancel.isHidden = !busy
        resultRow.isHidden = settings.result == nil || busy
        tryTurn.isEnabled = settings.result?.window != nil
        angleRow.isHidden = settings.result?.trialCounts == nil || busy
        if angleRow.isHidden { actualAngle.stringValue = "" }
        rkSetText(status, settings.status)
        status.isHidden = settings.status.isEmpty
    }

    @objc private func selectGame() {
        guard settings.profiles.indices.contains(games.indexOfSelectedItem) else { return }
        settings.selectProfile(settings.profiles[games.indexOfSelectedItem].id)
    }

    @objc private func addGame() {
        guard let window else { return }
        let prompt = NSAlert()
        prompt.messageText = "Add Game"
        prompt.informativeText = "Choose a name for this game’s sensitivity settings."
        let name = NSTextField(frame: CGRect(x: 0, y: 0, width: 230, height: 24))
        name.placeholderString = "Game name"
        name.setAccessibilityLabel("Game name")
        prompt.accessoryView = name
        prompt.addButton(withTitle: "Add")
        prompt.addButton(withTitle: "Cancel")
        prompt.window.initialFirstResponder = name
        prompt.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.settings.addProfile(name.stringValue) }
        }
    }

    @objc private func linkGame() { settings.armGameLink() }
    @objc private func sliderChanged() { settings.setSensitivity(speed.doubleValue) }
    @objc private func arm() { settings.armMeasurement() }
    @objc private func cancelMeasurement() { settings.cancelCalibration() }
    @objc private func saveMeasurement() { settings.saveResult() }
    @objc private func armTrial() { settings.armTrial() }

    @objc private func applyTrialAngle() {
        let text = actualAngle.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = Double(text) ?? Double(text.replacingOccurrences(of: ",", with: "."))
        settings.applyTrialAngle(parsed ?? .nan)
    }
}
