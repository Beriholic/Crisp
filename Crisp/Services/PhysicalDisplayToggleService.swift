import Foundation
import CoreGraphics
import ColorSync
import IOKit.pwr_mgt

/// Disconnects / reconnects REAL (physical) displays on the fly, the way BetterDisplay's
/// "Disconnect Display" works. This is fundamentally different from VirtualDisplayService:
/// there we create/destroy a CGVirtualDisplay object; here we toggle an existing hardware
/// display in/out of the layout via the private SkyLight API `SLSConfigureDisplayEnabled`.
///
/// PLATFORM: Apple Silicon + macOS 13+ ONLY. On Intel the API does not perform a true
/// disconnect. Everything is gated behind `isSupported`.
///
/// KEY QUIRK: once a display is disabled it disappears from `CGGetOnlineDisplayList`
/// (and `CGGetActiveDisplayList`). To reconnect it we must find it again via
/// `SLSGetDisplayList`, which still enumerates disabled displays. Because the disconnected
/// display is also gone from DisplayManager's list, this service keeps its own snapshot
/// (`disconnected`) of what we turned off so the UI can still offer a Reconnect action.
@MainActor
final class PhysicalDisplayToggleService: ObservableObject {
    static let shared = PhysicalDisplayToggleService()
    private init() {
        loadDesired()
    }

    /// Snapshot of a display we disconnected — kept because a disconnected display no longer
    /// appears in DisplayManager.displays, so we need its metadata to render a Reconnect row.
    struct DisconnectedDisplay: Identifiable, Codable, Sendable, Equatable {
        let uuid: String            // stable identity across CGDirectDisplayID reassignment
        var displayID: CGDirectDisplayID  // last-known ID (used to reconnect)
        var name: String
        var width: Int
        var height: Int
        /// True for the laptop's own screen — it gets auto-reconnected when no other
        /// physical display is active, so the machine can never stay blacked out.
        let isBuiltin: Bool
        var id: String { uuid }

        init(uuid: String, displayID: CGDirectDisplayID, name: String, width: Int, height: Int, isBuiltin: Bool) {
            self.uuid = uuid
            self.displayID = displayID
            self.name = name
            self.width = width
            self.height = height
            self.isBuiltin = isBuiltin
        }

        // Records persisted before isBuiltin existed decode as external (false);
        // autoReconnectIfAlone also re-checks CGDisplayIsBuiltin to cover them.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            uuid = try c.decode(String.self, forKey: .uuid)
            displayID = try c.decode(CGDirectDisplayID.self, forKey: .displayID)
            name = try c.decode(String.self, forKey: .name)
            width = try c.decode(Int.self, forKey: .width)
            height = try c.decode(Int.self, forKey: .height)
            isBuiltin = try c.decodeIfPresent(Bool.self, forKey: .isBuiltin) ?? false
        }
    }

    enum ToggleError: Error, Sendable, CustomStringConvertible {
        case unsupportedPlatform
        case wouldLeaveNoActiveDisplay
        case configurationFailed(CGError)
        case displayNotFound

        var description: String {
            switch self {
            case .unsupportedPlatform:
                return String(localized: "Physical display disconnect requires Apple Silicon (macOS 13+).")
            case .wouldLeaveNoActiveDisplay:
                return String(localized: "Refusing to disconnect: it would leave no active display.")
            case .configurationFailed(let err):
                return String(localized: "Display configuration failed (CGError \(String(err.rawValue))).")
            case .displayNotFound:
                return String(localized: "Display not found.")
            }
        }
    }

    // MARK: - State

    /// Displays the user has disconnected and can reconnect. Persisted (by UUID) so wake and
    /// relaunch can restore the intended state.
    @Published private(set) var disconnected: [DisconnectedDisplay] = []

    private let desiredKey = "crisp.PhysicalDisconnectedUUIDs"

    // MARK: - Support gate

    /// True only on Apple Silicon. The disconnect API is a no-op / misbehaves on Intel.
    let isSupported: Bool = {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }()

    // MARK: - Queries

    /// True if the display is currently in our disconnected set.
    func isDisconnected(uuid: String) -> Bool {
        disconnected.contains { $0.uuid == uuid }
    }

    /// True if disconnecting `display` right now would leave no *viewable* screen.
    /// Virtual displays are excluded from the count on purpose: they are headless,
    /// so leaving only a virtual display still blacks out the physical machine.
    func wouldLeaveNoActiveDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsActive(displayID) != 0 && physicalActiveDisplayCount() <= 1
    }

    /// All display IDs known to the window server, INCLUDING ones disabled via
    /// `SLSConfigureDisplayEnabled` (which `CGGetOnlineDisplayList` omits).
    private func allDisplaysIncludingDisabled() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard SLSGetDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard SLSGetDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Count of active displays that are real viewable screens, excluding:
    /// - virtual displays managed by VirtualDisplayService (active in
    ///   CGGetActiveDisplayList but not a viewable screen)
    /// - the WindowServer's headless placeholder display, which macOS creates when the
    ///   last real display is removed. It keeps a framebuffer active so the window server
    ///   never sits at zero displays, but it is not viewable.
    private func physicalActiveDisplayCount() -> Int {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return 0 }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return 0 }
        let virtual = VirtualDisplayService.shared
        return ids.prefix(Int(count)).filter {
            !virtual.isVirtualDisplay($0) && !isPlaceholderDisplay($0)
        }.count
    }

    /// True for the WindowServer's headless placeholder — macOS creates it when the last
    /// real display is removed so the window server always has an active framebuffer.
    /// Fingerprint (observed on macOS 26): vendor "unkn" (0x756E6B6E), model "virt"
    /// (0x76697274), empty name. It is active but not viewable.
    private func isPlaceholderDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(displayID) == 0x756E6B6E && CGDisplayModelNumber(displayID) == 0x76697274
    }

    private func uuid(for displayID: CGDirectDisplayID) -> String {
        if let cf = CGDisplayCreateUUIDFromDisplayID(displayID),
           let s = CFUUIDCreateString(nil, cf.takeRetainedValue()) {
            return s as String
        }
        return "id-\(displayID)"
    }

    // MARK: - Disconnect / Reconnect

    /// Disconnects a physical display and records a snapshot for later reconnect. Refuses if it
    /// would leave zero active displays, so the user can never black out their only screen.
    @discardableResult
    func disconnect(_ display: DisplayInfo) async -> Result<Void, ToggleError> {
        guard isSupported else { return .failure(.unsupportedPlatform) }
        let displayID = display.displayID
        if wouldLeaveNoActiveDisplay(displayID) { return .failure(.wouldLeaveNoActiveDisplay) }

        // Snapshot BEFORE disabling — afterwards the display is gone from the normal APIs.
        let snapshot = DisconnectedDisplay(
            uuid: display.displayUUID,
            displayID: displayID,
            name: display.name,
            width: display.pixelWidth,
            height: display.pixelHeight,
            isBuiltin: display.isBuiltin
        )

        let result = await setEnabled(false, displayID: displayID)
        if case .success = result {
            disconnected.removeAll { $0.uuid == snapshot.uuid }
            disconnected.append(snapshot)
            saveDesired()
            syncSafetyNet()
        }
        return result
    }

    /// Reconnects a previously disconnected display and drops it from the disconnected set.
    @discardableResult
    func reconnect(uuid: String) async -> Result<Void, ToggleError> {
        await reconnect(uuid: uuid, preferredID: nil)
    }

    /// `preferredID` lets the safety net supply a fresher ID than UUID re-resolution would
    /// find — covering the case where a stale record's ID was reassigned and the UUID lookup
    /// on the disabled display fails.
    private func reconnect(uuid: String, preferredID: CGDirectDisplayID?) async -> Result<Void, ToggleError> {
        guard isSupported else { return .failure(.unsupportedPlatform) }
        guard let record = disconnected.first(where: { $0.uuid == uuid }) else {
            return .failure(.displayNotFound)
        }
        // The CGDirectDisplayID can be reassigned; re-resolve by UUID against the full list.
        let targetID = preferredID ?? (resolveCurrentID(for: record) ?? record.displayID)
        let result = await setEnabled(true, displayID: targetID)
        if case .success = result {
            disconnected.removeAll { $0.uuid == uuid }
            saveDesired()
            syncSafetyNet()
        }
        return result
    }

    /// Finds the current CGDirectDisplayID for a disconnected record by matching its UUID
    /// across the full (incl. disabled) display list.
    private func resolveCurrentID(for record: DisconnectedDisplay) -> CGDirectDisplayID? {
        allDisplaysIncludingDisabled().first { uuid(for: $0) == record.uuid }
    }

    /// Runs SLSConfigureDisplayEnabled inside a CG configuration transaction.
    /// `.permanently` is the flag the proven implementations (Lunar BlackOut, screen_tune,
    /// BetterDisplay) use — it commits the change so the disconnect actually takes effect.
    private func setEnabled(_ enabled: Bool, displayID: CGDirectDisplayID) async -> Result<Void, ToggleError> {
        let result: Result<Void, ToggleError> = await CGHelpers.runWithTimeout(seconds: 10, fallback: .failure(.configurationFailed(.failure))) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
                return .failure(.configurationFailed(.failure))
            }
            let setErr = SLSConfigureDisplayEnabled(cfg, displayID, enabled)
            guard setErr == .success else {
                CGCancelDisplayConfiguration(cfg)
                return .failure(.configurationFailed(setErr))
            }
            let complete = CGCompleteDisplayConfiguration(cfg, .permanently)
            guard complete == .success else {
                CGCancelDisplayConfiguration(cfg)
                return .failure(.configurationFailed(complete))
            }
            return .success(())
        }
        return result
    }

    // MARK: - Reconcile / Wake restore

    /// Drops records for displays that are back online (e.g. physically re-plugged, or macOS
    /// re-enabled them). Called from DisplayManager.refreshDisplays so the UI stays honest.
    func reconcile() {
        syncSafetyNet()
        guard !disconnected.isEmpty else { return }
        var onlineCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &onlineCount)
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: Int(onlineCount))
        CGGetOnlineDisplayList(onlineCount, &onlineIDs, &onlineCount)
        let onlineUUIDs = Set(onlineIDs.prefix(Int(onlineCount)).map { uuid(for: $0) })

        let before = disconnected.count
        disconnected.removeAll { onlineUUIDs.contains($0.uuid) }
        if disconnected.count != before {
            saveDesired()
        }
    }

    /// Safety net: when no real display is active (external unplugged or turned off) and we
    /// hold disconnected records, bring one back so the machine is never left with no
    /// viewable screen. Priority: the built-in first (it is always physically present), then
    /// the most recently disconnected external — the case that matters on Macs without a
    /// built-in panel (mini/Studio). Called from DisplayManager.refreshDisplays (display
    /// add/remove, wake, launch) and from the safety poll (safetyTick) — whichever observes
    /// the zero-display state first. Virtual displays and the WindowServer placeholder
    /// don't count as viewable, matching wouldLeaveNoActiveDisplay.
    func autoReconnectIfAlone() async {
        guard isSupported, !safetyReconnectInFlight else { return }
        guard physicalActiveDisplayCount() == 0 else { return }
        safetyReconnectInFlight = true
        defer { safetyReconnectInFlight = false }

        // Built-in records first; the CGDisplayIsBuiltin re-check also covers
        // pre-upgrade records that lack isBuiltin.
        for record in disconnected where record.isBuiltin || CGDisplayIsBuiltin(record.displayID) != 0 {
            if await tryReconnect(record) { return }
        }
        // Remaining externals, most recently disconnected first (append order).
        for record in disconnected.reversed() where !(record.isBuiltin || CGDisplayIsBuiltin(record.displayID) != 0) {
            if await tryReconnect(record) { return }
        }
    }

    /// Attempts to reconnect one record. Returns true on success (the record was
    /// removed by reconnect).
    private func tryReconnect(_ record: DisconnectedDisplay) async -> Bool {
        // Disabled displays keep their ID while physically connected, so the record's
        // ID works; the UUID re-resolution covers reassigned IDs.
        let targetID = resolveCurrentID(for: record) ?? record.displayID
        let result = await reconnect(uuid: record.uuid, preferredID: targetID)
        if case .failure = result { return false }
        return true
    }

    // MARK: - Safety poll + sleep assertion

    private var safetyTimer: Timer?
    /// Guards against overlapping reconnect transactions (poll tick + reconfig fast path).
    private var safetyReconnectInFlight = false
    private var noDisplaySleepAssertion: IOPMAssertionID = 0

    /// Starts/stops the safety poll and refreshes the idle-sleep assertion. Called whenever
    /// the disconnected set changes (disconnect, reconnect, reconcile, launch). The poll
    /// runs while any disconnected record exists.
    private func syncSafetyNet() {
        if !disconnected.isEmpty {
            if safetyTimer == nil {
                // .common mode so the poll keeps ticking during menu tracking.
                let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.safetyTick() }
                }
                RunLoop.main.add(timer, forMode: .common)
                safetyTimer = timer
            }
            safetyTick()
        } else {
            safetyTimer?.invalidate()
            safetyTimer = nil
            zeroDisplaySince = nil
            releaseNoDisplaySleepAssertion()
        }
    }

    /// Debounce for the zero-display observation: the state must persist ~1.5s before we
    /// reconnect, so a transient blip (unplugging the last cable to move it, a dock
    /// handshake) doesn't pop a deliberately disconnected display back on.
    private var zeroDisplaySince: Date?

    /// Checks the zero-real-display condition and reconnects a disconnected display once it
    /// has persisted past the debounce. Called from DisplayManager.refreshDisplays (the
    /// reconfig fast path) and by the safety poll — whichever observes the state first;
    /// the debounce keeps them from double-firing.
    func safetyTick() {
        guard !disconnected.isEmpty else { return }
        if physicalActiveDisplayCount() == 0 {
            if zeroDisplaySince == nil {
                zeroDisplaySince = Date()
                return
            }
            guard Date().timeIntervalSince(zeroDisplaySince!) >= 1.5 else { return }
            // While we're in the no-display limbo, don't let macOS drop into idle sleep
            // before the reconnect lands (the poll retries every 2s on failure).
            takeNoDisplaySleepAssertion()
            Task { await autoReconnectIfAlone() }
        } else {
            zeroDisplaySince = nil
            releaseNoDisplaySleepAssertion()
        }
    }

    private func takeNoDisplaySleepAssertion() {
        guard noDisplaySleepAssertion == 0 else { return }
        let name = "Crisp: no display active, built-in reconnect pending" as CFString
        guard IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            name,
            &noDisplaySleepAssertion
        ) == kIOReturnSuccess else { return }
    }

    private func releaseNoDisplaySleepAssertion() {
        guard noDisplaySleepAssertion != 0 else { return }
        IOPMAssertionRelease(noDisplaySleepAssertion)
        noDisplaySleepAssertion = 0
    }

    /// Re-applies disconnect for displays macOS re-enabled after wake-from-sleep. Called from
    /// AppDelegate.onWake after WindowServer settles.
    func reapplyOnWake() async {
        guard isSupported, !disconnected.isEmpty else { return }
        var onlineCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &onlineCount)
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: Int(onlineCount))
        CGGetOnlineDisplayList(onlineCount, &onlineIDs, &onlineCount)
        let onlineByUUID = Dictionary(uniqueKeysWithValues:
            onlineIDs.prefix(Int(onlineCount)).map { (uuid(for: $0), $0) })

        for record in disconnected {
            // Only re-disconnect ones macOS brought back online, and never the last screen.
            guard let liveID = onlineByUUID[record.uuid] else { continue }
            guard !wouldLeaveNoActiveDisplay(liveID) else { continue }
            _ = await setEnabled(false, displayID: liveID)
        }
    }

    // MARK: - Persistence

    private func saveDesired() {
        guard let data = try? JSONEncoder().encode(disconnected) else { return }
        UserDefaults.standard.set(data, forKey: desiredKey)
    }

    private func loadDesired() {
        guard let data = UserDefaults.standard.data(forKey: desiredKey),
              let decoded = try? JSONDecoder().decode([DisconnectedDisplay].self, from: data)
        else { return }
        disconnected = decoded
        // By design we do NOT auto-disconnect on launch — restarting the app must never
        // black out a screen on its own. The loaded list only populates the "Disconnected"
        // UI so the user can reconnect (or ignore) at their choice. Only the sleep/wake path
        // re-applies disconnect, via reapplyOnWake().
        // But if the built-in was left disconnected and no other display is active, the
        // safety net brings it right back.
        syncSafetyNet()
    }
}
