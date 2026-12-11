import AppKit
import IOKit
import IOKit.pwr_mgt
import Foundation
import os
import LogoCore
import LogoMusic

final class AppModel: ObservableObject {
    enum Choice: String, CaseIterable, Identifiable {
        case system, custom, music, off
        var id: String { rawValue }
        var title: String { ["system": "Default", "custom": "Custom", "music": "Music", "off": "Off"][rawValue]! }
        var drivesPWM: Bool { self == .custom || self == .music }
    }

    static let shared = AppModel()

    @Published var choice: Choice { didSet { if choice != oldValue { save(); apply() } } }
    /// 0–100, for Custom and as the peak in Music.
    @Published var percent: Double {
        didSet {
            guard percent != oldValue else { return }
            save()
            if choice == .custom { apply() }
            follower?.peakPercent = percent
        }
    }
    @Published var useModeWithLidClosed: Bool {
        didSet {
            guard useModeWithLidClosed != oldValue else { return }
            defaults.set(useModeWithLidClosed, forKey: "useModeWithLidClosed")
            reassert()
        }
    }
    @Published private(set) var lastError: String?
    private(set) var isSupported = true

    @Published private(set) var musicHint: String?

    private var logo: LogoController?
    private var follower: MusicFollower?
    private var timer: Timer?
    private var screensAsleep = false
    private var systemAsleep = false
    private let defaults = UserDefaults.standard
    /// LOGOLIGHT_TEST_BEAT=1: Music follows a synthetic beat, for testing without audio permission.
    private let testBeat = ProcessInfo.processInfo.environment["LOGOLIGHT_TEST_BEAT"] == "1"

    private init() {
        choice = Choice(rawValue: defaults.string(forKey: "choice") ?? "") ?? .system
        percent = min(max(defaults.object(forKey: "percent") as? Double ?? 50, 0), 100)
        useModeWithLidClosed = defaults.bool(forKey: "useModeWithLidClosed")
        do {
            logo = try LogoController()
        } catch {
            isSupported = false
            Self.log.error("logo control unavailable: \(String(describing: error), privacy: .public)")
            lastError = "This Mac doesn't have an Apple logo LogoLight can control. It needs a MacBook Pro with OLED display."
        }
        observeSystem()
        // macOS may take the logo back (e.g. on wake), so re-check regularly.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reassert() }
        if choice != .system { apply() }
        refreshStatus()
    }

    private func save() {
        defaults.set(choice.rawValue, forKey: "choice")
        defaults.set(percent, forKey: "percent")
    }

    private func allowsLightOutput(lidClosed: Bool) -> Bool {
        guard !systemAsleep else { return false }
        return lidClosed ? useModeWithLidClosed : !screensAsleep
    }

    private func apply(lidClosed: Bool = LogoController.isLidClosed() == true) {
        guard let logo else { return }
        if choice != .music { stopMusic() }
        defer { refreshStatus() }
        if choice.drivesPWM && !allowsLightOutput(lidClosed: lidClosed) {
            pauseOutput()
            return
        }
        do {
            switch choice {
            case .system: try logo.setDefault()
            case .off: try logo.setOff()
            case .custom: try logo.setBrightness(percent: percent)
            case .music: try startMusic()
            }
            lastError = nil
        } catch {
            report(error, choice == .music ? Self.musicFailed : Self.changeFailed)
        }
    }

    private static let changeFailed = "Couldn't change the logo. Try Default, or quit and reopen LogoLight."
    private static let musicFailed = "Couldn't start Music. Try another mode, or quit and reopen LogoLight."

    private func report(_ error: Error, _ message: String) {
        Self.log.error("\(message, privacy: .public) (\(String(describing: error), privacy: .public))")
        if lastError != message { lastError = message }
    }

    private func startMusic() throws {
        guard follower == nil, let logo else { return }
        let source: AudioLevelSource = testBeat ? TestBeatSource() : SystemAudioTap()
        let f = MusicFollower(logo: logo, source: source, peakPercent: percent)
        f.onError = { [weak self] err in DispatchQueue.main.async { self?.report(err, Self.changeFailed) } }
        try f.start()
        follower = f
        Self.log.notice("music started (\(self.testBeat ? "test beat" : "system audio", privacy: .public))")
    }

    private func stopMusic() {
        guard let f = follower else { return }
        f.stop()
        follower = nil
        musicHint = nil
        Self.log.notice("music stopped")
    }

    private func reassert(lidClosed: Bool = LogoController.isLidClosed() == true) {
        defer { refreshStatus() }
        guard let logo, !systemAsleep else { return }
        if choice.drivesPWM && !allowsLightOutput(lidClosed: lidClosed) {
            pauseOutput()
            return
        }
        switch choice {
        case .system where lidClosed && useModeWithLidClosed && logo.mode != .system:
            apply(lidClosed: lidClosed)
        case .custom:
            if !logo.isShowing(percent: percent) { apply(lidClosed: lidClosed) }
        case .off where (lidClosed ? useModeWithLidClosed : !screensAsleep) && logo.mode != .off:
            apply(lidClosed: lidClosed)
        case .music:
            if let follower {
                if follower.isPaused || logo.mode != .custom { follower.setPaused(false) }
            } else {
                apply(lidClosed: lidClosed)
            }
        default: break
        }
    }

    func restoreOnQuit() {
        stopMusic()
        guard choice != .system, let logo else { return }
        do { try logo.setDefault() } catch {
            Self.log.error("restoring Default on quit failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: lid / sleep / display sleep
    //
    // In mode 0 macOS doesn't turn the logo off on lid close or sleep, so the app does it and re-applies on wake/open.

    private static let kIOMessageCanSystemSleep: UInt32 = 0xE000_0270
    private static let kIOMessageSystemWillSleep: UInt32 = 0xE000_0280
    private static let kIOMessageSystemHasPoweredOn: UInt32 = 0xE000_0300
    private static let kIOPMMessageClamshellStateChange: UInt32 = 0xE003_4100   // iokit_family_msg(sub_iokit_powermanagement, 0x100)

    private var rootPort: io_connect_t = 0
    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var clamshellNotifyPort: IONotificationPortRef?
    private var clamshellNotifier: io_object_t = 0
    private static let log = Logger(subsystem: "io.github.jaxmef.LogoLight", category: "control")

    private func pauseOutput() {
        guard choice.drivesPWM, let logo else { return }
        if let follower, !follower.isPaused { follower.setPaused(true) }
        guard logo.mode != .off else { return }
        do { try logo.setOff() } catch {
            Self.log.error("turning the logo off failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func reassertAfter(_ delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reassert()
        }
    }

    private func observePower() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &powerNotifyPort, { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let model = Unmanaged<AppModel>.fromOpaque(refcon).takeUnretainedValue()
            switch messageType {
            case AppModel.kIOMessageCanSystemSleep:
                IOAllowPowerChange(model.rootPort, Int(bitPattern: messageArgument))
            case AppModel.kIOMessageSystemWillSleep:
                model.systemAsleep = true
                model.pauseOutput()
                IOAllowPowerChange(model.rootPort, Int(bitPattern: messageArgument))
            case AppModel.kIOMessageSystemHasPoweredOn:
                model.systemAsleep = false
                model.reassertAfter(1.0)
            default: break
            }
        }, &powerNotifier)
        if let p = powerNotifyPort { IONotificationPortSetDispatchQueue(p, .main) }

        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return }
        defer { IOObjectRelease(root) }
        clamshellNotifyPort = IONotificationPortCreate(kIOMainPortDefault)
        guard let cp = clamshellNotifyPort else { return }
        IONotificationPortSetDispatchQueue(cp, .main)
        IOServiceAddInterestNotification(cp, root, kIOGeneralInterest, { refcon, _, messageType, messageArgument in
            guard let refcon, messageType == AppModel.kIOPMMessageClamshellStateChange else { return }
            let model = Unmanaged<AppModel>.fromOpaque(refcon).takeUnretainedValue()
            let closed = (UInt(bitPattern: messageArgument) & 1) != 0          // kClamshellStateBit
            if closed { model.reassert(lidClosed: true) } else { model.reassertAfter(0.5) }
        }, refcon, &clamshellNotifier)
    }

    private func observeSystem() {
        observePower()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true
            self?.reassert()
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = false
            self?.reassertAfter(0.8)
        }
    }

    /// Runs every 2 s. Assigns only on change: @Published fires even for identical values, which re-renders the popover.
    func refreshStatus() {
        var newHint: String?
        if choice == .music, let f = follower, !testBeat, f.secondsSinceAudio > 5 {
            newHint = "No audio heard. If something is playing, allow LogoLight in System Settings › Privacy & Security › Screen & System Audio Recording (System Audio Recording Only)."
        }
        if musicHint != newHint { musicHint = newHint }
    }
}
