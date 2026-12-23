import Foundation
import Observation
import UIKit

// v90.35.3.24.34: share exactly the same adapter Wi-Fi defaults between the
// editable UI and automatic, recovery, and manual Map Mode startup paths.
// An unset SSID inherits the previously displayed NISSAN68 default; an
// explicitly cleared SSID is intentionally invalid. Never default a password.
enum HUDU2WAdapterWiFiCredentials {
    static let ssidKey = "HUD.U2WHomeProbe.ssid"
    static let passwordKey = "HUD.U2WHomeProbe.password"
    static let defaultSSID = "NISSAN68"

    static func current(defaults: UserDefaults = .standard) -> (ssid: String, password: String) {
        let ssid = (defaults.string(forKey: ssidKey) ?? defaultSSID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let password = defaults.string(forKey: passwordKey) ?? ""
        return (ssid, password)
    }

    static func missingField(defaults: UserDefaults = .standard) -> String? {
        let credentials = current(defaults: defaults)
        if credentials.ssid.isEmpty { return "network name" }
        if credentials.password.isEmpty { return "password" }
        return nil
    }

    static func save(ssid: String, password: String, defaults: UserDefaults = .standard) {
        defaults.set(ssid.trimmingCharacters(in: .whitespacesAndNewlines), forKey: ssidKey)
        defaults.set(password, forKey: passwordKey)
    }
}

@MainActor
@Observable
final class AppState {
    let logger: LogManager
    let bluetooth: HudBluetoothManager
    let navigation: HudNavigationController
    let routeGuidance: RouteGuidanceAdapterClient
    let nowPlaying: CarPlayNowPlayingClient
    let obd: HudOBDController
    let speedEngine: OriginalSpeedLimitEngine
    let ambientLight: AmbientLightMonitor
    let maintenance: HudMaintenanceManager
    let settings = HudSettings()
    let mapModeSettings = HudMapModeSettings()
    let mapModeCastServer = HudMapModeCastServer()
    let liveMapDiagnostics: LiveMapDiagnosticRecorder
    let mainVideo: U2WMainVideoClient
    let mainVideoDiagnostic: U2WMainVideoDiagnosticClient
    let hudU2WFrameRelay: U2WHUDFrameRelayClient
    let directELM: DirectELM327Manager
    private var mapModeFrameTask: Task<Void, Never>?
    private var mapModeOBDOverlayTask: Task<Void, Never>?
    private var mapModeDirectOBDOwnershipTask: Task<Void, Never>?
    private(set) var mapModeDirectOBDOwnershipStatus = "HUD owns OBD"
    private var mapModeFrozenSnapshot: HudMapModeSnapshot?
    private var mapModeFrozenSourceImage: UIImage?
    private(set) var mapModeActive = false
    private(set) var mapModeStatus = "Map Mode off"
    private(set) var mapModeLastNetworkEvent = "Cast server idle"
    private(set) var hudU2WSTAStatus = "Not tested"
    private(set) var hudU2WSTAAddress = ""
    private(set) var hudU2WSTAReason = ""
    private(set) var hudU2WSTAConnected = false
    private var hudU2WSTAStatusTask: Task<Void, Never>?
    private var hudU2WRelayFrameTask: Task<Void, Never>?
    private var hudU2WKivicKickTask: Task<Void, Never>?
    private var hudU2WKivicKickCount = 0
    private var hudU2WAutomaticViewerRecoveryCount = 0
    private var hudU2WAutomaticJoinRecoveryCount = 0
    private var hudU2WJoinRecoveryTask: Task<Void, Never>?
    private var hudU2WLastManualDisplayRetryAt = Date.distantPast
    private var hudU2WSTAResetInProgress = false
    private var hudU2WIgnoreEmptyStatusUntil = Date.distantPast
    // v90.35.3.24.8: current-session readiness in v8.15.1 is a one-time latch,
    // not proof that the physical HUD is still consuming MJPEG frames.  Once a
    // session has really displayed a live frame, periodically verify the HUD's
    // stock STA state. Two consecutive no-address results (or a missing STA
    // response for >12 s) fail safe to stock Navigation/Freeride and perform one
    // bounded viewer rejoin without disturbing MainVideo or the iPhone renderer.
    private var hudU2WDisplayHealthTask: Task<Void, Never>?
    // v24.52: Existing health monitor starts only AFTER current-session ready.
    // Monitor never-ready automatic starts separately (e.g. U2W replugged
    // after the HUD joined) without touching established/healthy sessions.
    private var hudU2WPendingSessionMonitorTask: Task<Void, Never>?
    private var hudU2WDisplayRecoveryTask: Task<Void, Never>?
    private var hudU2WCurrentSessionWasReady = false
    private var hudU2WReadySessionID = "—"
    private var hudU2WConsecutiveUnhealthySTAStatus = 0
    private var hudU2WLastSTAStatusAt = Date.distantPast
    private var hudU2WDisplayRecoveryCount = 0
    private(set) var hudU2WLiveRelayActive = false
    // Desired mode is persisted separately from the physical session and survives
    // HUD power cycles. Actual relay activity is NOT persisted as a preference.
    private(set) var automaticMapModeEnabled = UserDefaults.standard.bool(forKey: "HUD.MapMode.autoEnabled")
    private var automaticMapModeStartTask: Task<Void, Never>?
    private var automaticMapModeScheduleGeneration: UInt64 = 0
    private var automaticMapModeAttemptedOnThisConnection = false
    // v24.35: one bounded 90-second readiness window per BLE connection/explicit retry.
    private var automaticMapModeRetryDeadline = Date.distantPast
    private var nativeMapModeMessageStage = ""
    private(set) var adapterWiFiCredentialsStatus = HUDU2WAdapterWiFiCredentials.missingField().map { "Wi-Fi \($0) required — enter it below and save" } ?? "Adapter Wi-Fi credentials saved"
    private(set) var mainVideoPreviewActive = false
    private(set) var liveMapDiagnosticStatus = "One-drive recorder armed"
    private(set) var liveMapDiagnosticBundleURL: URL?
    private(set) var liveMapDiagnosticCollecting = false
    private(set) var liveMapColorMarkerStatus = "No color comparison captured yet"
    private var liveMapColorMarkerCount = 0
    private var hudU2WMapModeAttemptGeneration: UInt64 = 0

    // v90.35.3.11 read-only/temporary topology experiment: while the proven
    // U2W relay infrastructure stays alive, switch the physical HUD from mode 6
    // back to mode 4 and ask the stock WifiSTAStatusEventPacket whether the HUD
    // retained its 192.168.50.x station association. No credentials are cleared.
    private(set) var hudSTAPersistenceTestStatus = "Not tested"
    private(set) var hudSTAPersistenceTestActive = false
    private var hudSTAPersistenceTestTask: Task<Void, Never>?
    private var hudSTAPersistenceTestExpectedAddress = ""
    private var hudSTAPersistenceTestSawStatusEvent = false
    private var hudSTAPersistenceTestLastLinkUp = false
    private var hudSTAPersistenceTestLastAddress = ""

    // Optional visual probe for tomorrow's road test. This does not decode OBD
    // speed into the iPhone. It temporarily hides the JPEG's GPS speed and asks
    // the stock HUD layer for OBD_DRIVING_VELOCITY so we can learn whether mode 6
    // can composite the HUD's internally decoded true vehicle speed over KivicCast.
    private(set) var hudU2WNativeOBDProbeEnabled = false
    private(set) var hudU2WNativeOBDProbeActive = false
    private(set) var hudU2WNativeOBDProbePending = false
    private(set) var hudU2WNativeOBDProbeStatus = "Not running"
    private var hudU2WNativeOBDProbeTask: Task<Void, Never>?

    // v90.35.3.24.6.1 deeper OBD probe. This intentionally shares no state
    // with MainVideo beyond running during the same road session. It records
    // HUD RX frames in memory, correlates raw/scaled/lagged fields against GPS,
    // and keeps the existing HUD-managed OBD connection authoritative.
    private(set) var hudOBDDeepProbeV3Active = false
    private(set) var hudOBDDeepProbeV3Status = "Not run"
    private var hudOBDDeepProbeV3Task: Task<Void, Never>?

    // v90.35.3.24.7 HUD-internal OBD probe. The prior v3 road tests proved that
    // ordinary HUD→iPhone events do not expose a usable vehicle-speed field. v4
    // instead timestamps/stimulates the HUD's own stock OBD speed path during the
    // drive, then requests LOG_CATEGORY_OBD after parking so we can inspect the
    // HUD-side ELM/ECU subsystem without opening a competing iPhone→OBD link.
    private(set) var hudOBDInternalProbeV4Active = false
    private(set) var hudOBDInternalProbeV4Status = "Not run"
    private(set) var hudOBDInternalProbeV4ReportURL: URL?
    private var hudOBDInternalProbeV4Task: Task<Void, Never>?
    // v90.35.3.24.21: one-tap parked export for the automatic passive whole-drive OBD recorder.
    private(set) var hudOBDDriveBundleCollecting = false
    private var hudOBDDriveBundleTask: Task<Void, Never>?
    private(set) var externalCapture27: Any?
    private var musicFilterInitialized = false
    private var hudRehydrateTask: Task<Void, Never>?
    private var hudReassertTask: Task<Void, Never>?
    private var hudWiFiExposureTask: Task<Void, Never>?
    private var firmwareMaintenanceTask: Task<Void, Never>?
    private var displayScaleApplyTask: Task<Void, Never>?
    private var displayPerspectiveApplyTask: Task<Void, Never>?
    private var timeWeatherPostDashboardTask: Task<Void, Never>?
    private var timeWeatherColdOffSyncTask: Task<Void, Never>?

    // v90.34.9 persistent stock-music experiment. Static inspection of the
    // HUDWAY Drive launcher shows MusicNotificationPacket is consumed directly
    // by MainActivity and fed into the stock full/mini music views; there is no
    // public broadcast carrying the parsed metadata. The least-invasive way to
    // test persistence is therefore to reassert the existing native music packet
    // before the launcher's shared notification timeout expires.
    private var persistentMusicTask: Task<Void, Never>?
    private(set) var persistentMusicActive = false
    private(set) var persistentMusicMini = false
    private(set) var persistentMusicStatus = "Persistent music stopped"
    private let persistentMusicRefreshInterval: Duration = .seconds(5)

    // v90.34.5 lane-presentation coordinator. The stock HUD auto-hides lane
    // graphics, so active lanes are reasserted while the selected policy says
    // they should remain visible. No HUD firmware write is involved.
    private var laneGuidanceRefreshTask: Task<Void, Never>?
    private var activeLaneGuidance: [HudCommands.NativeLane] = []
    /// Shared-position ETA must use the exact same visibility decision as the
    /// custom lane renderer. `shouldDisplayActiveLanes()` is the single source of truth.
    private var activeLaneDistanceMeters = 0
    private var activeLaneContext = ""
    private var activeLaneIsLive = false
    private var activeLiveLaneManeuverIndex: Int?
    private var activeLiveLaneGuidanceIndex: Int?
    private var activeLiveLaneEventIndex: Int?
    private let laneGuidanceRefreshInterval: Duration = .milliseconds(1500)
    // v90.34.10: safe stock-widget probe for the user's requested right-side
    // lane placement. No firmware/APK write is performed. While active we
    // temporarily replace the normal Navigation dashboard with an isolated
    // side-widget factory probe so a lane packet can reveal whether the stock
    // launcher has any hidden right-side lane-capable renderer.
    private var laneRightSideProbeActive = false
    private var laneRightSideProbeWidget: String?
    // v90.35.3.23: the stock HUD can redraw an old lane layer when a new
    // maneuver packet arrives. Track a generation so a delayed post-maneuver
    // clear cannot erase genuinely new lane guidance that arrives meanwhile.
    private var postManeuverLaneClearTask: Task<Void, Never>?
    // v90.35.3.24.3: field evidence showed that an empty lane packet can be
    // transmitted successfully while the physical HUD keeps the previous lane
    // layer. Recreate the stock Navigation widget after a live lane lifetime
    // ends, then re-send the current maneuver and one final empty-lane packet.
    // A generation guard/cancellation prevents this recovery sequence from
    // deleting genuinely new lanes that arrive during the short reset window.
    private var laneRendererResetTask: Task<Void, Never>?
    private var lanePresentationGeneration: UInt64 = 0


    // Legacy U2W v8.7 fallback cache. v8.7 incorrectly labeled the 0x5204
    // composed-guidance-event id as a route maneuver index and retained only the
    // last event in a pre-cache burst. U2W v8.8 does not use this cache: it
    // resolves the active event on the adapter via 0x5201 InfoType 16.
    private struct LiveLaneCacheEntry: Equatable {
        var laneSequence: Int
        var lanes: [HudCommands.NativeLane]
        var rawSummary: String
    }
    private var liveLaneCacheByManeuver: [Int: LiveLaneCacheEntry] = [:]
    private var liveLaneCurrentManeuverIndex: Int?
    private var liveLaneSource: String?
    private var liveLaneLastRouteState: Int?
    private var liveLaneSessionActive = false
    private var loggedLegacyV87LaneSchema = false

    // HUD Wi-Fi/AP exposure. This uses only stock BLE HUD-mode/hotspot packets;
    // it never sends the SoftwareUpdate start packet or any bytes to TCP/7980.
    private let hudWiFiRecoveryKey = "HUD.WiFiExposureRecoveryNeeded"
    private(set) var hudWiFiExposureActive = false
    private(set) var hudWiFiExposureStatus = "HUD Wi-Fi not forced"
    private(set) var firmwareMaintenanceActive = false

    init() {
        let logger = LogManager()
        self.logger = logger
        let liveMapDiagnostics = LiveMapDiagnosticRecorder()
        self.liveMapDiagnostics = liveMapDiagnostics
        let mainVideo = U2WMainVideoClient(logger: logger, diagnosticRecorder: liveMapDiagnostics)
        self.mainVideo = mainVideo
        // v24.32 production behavior: Keep Decoder + BG Task is fixed.
        // Hardware/suspend probe choices are no longer user-selectable.
        mainVideo.configureBackgroundProbe(mode: .keepDecoderBackgroundTask)
        let mainVideoDiagnostic = U2WMainVideoDiagnosticClient(logger: logger)
        self.mainVideoDiagnostic = mainVideoDiagnostic
        let hudU2WFrameRelay = U2WHUDFrameRelayClient(logger: logger)
        self.hudU2WFrameRelay = hudU2WFrameRelay
        let directELM = DirectELM327Manager(logger: logger, diagnostics: liveMapDiagnostics)
        self.directELM = directELM
        let maintenance = HudMaintenanceManager(logger: logger)
        self.maintenance = maintenance
        let bluetooth = HudBluetoothManager(logger: logger)
        self.bluetooth = bluetooth
        let navigation = HudNavigationController(bluetooth: bluetooth, logger: logger)
        let showCurrentStreetKey = "HUD.Settings.navigationShowCurrentStreet"
        navigation.showCurrentStreet = UserDefaults.standard.object(forKey: showCurrentStreetKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: showCurrentStreetKey)
        let showCurrentTurnTextKey = "HUD.Settings.navigationShowCurrentTurnText"
        navigation.showCurrentTurnText = UserDefaults.standard.object(forKey: showCurrentTurnTextKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: showCurrentTurnTextKey)
        self.navigation = navigation
        let routeGuidance = RouteGuidanceAdapterClient(logger: logger, navigation: navigation)
        self.routeGuidance = routeGuidance
        routeGuidance.onAdapterReachable = { [weak logger, weak liveMapDiagnostics] in
            // v90.35.3.24.21 keeps the navigation-priority boundary: ordinary
            // Route Guidance NEVER starts MainVideo. The low-frequency passive
            // v8.27.2 source/topology observer is diagnostic-only and does not
            // hook, signal, or restart AppleCarPlay.
            logger?.log("NAV PRIORITY", "Route Guidance endpoint reachable; MainVideo intentionally idle unless Map Mode is explicitly enabled")
            liveMapDiagnostics?.record("adapter", "route_guidance_reachable_passive_probe_ensure")
            // v24.33: no automatic codec/topology archive download during the
            // first maneuver/voice prompt. Parked Live Map Diagnostic ZIP still
            // captures evidence on explicit user request.
        }
        let nowPlaying = CarPlayNowPlayingClient(logger: logger)
        self.nowPlaying = nowPlaying
        let obd = HudOBDController(bluetooth: bluetooth, logger: logger)
        self.obd = obd
        routeGuidance.onWillActivate = { [weak obd] in
            obd?.applyNavigationWidgets()
        }
        let speedEngine = OriginalSpeedLimitEngine(bluetooth: bluetooth, logger: logger)
        self.speedEngine = speedEngine
        directELM.hudOBDConnectedProvider = { [weak bluetooth] in bluetooth?.hudOBDConnectionConfirmed ?? false }
        directELM.gpsSpeedMphProvider = { [weak speedEngine] in speedEngine?.currentSpeedMph ?? 0 }
        navigation.onNavigationModeChanged = { [weak speedEngine] active in
            // The stock HUD can instantiate a fresh gauge renderer when the
            // active dashboard mode changes. Re-send the original HUDWAY
            // DisplaySpeedWarning threshold shortly afterward so the stock
            // warning state is available to a fresh Freeride Simple or Navigation
            // Speedo renderer. Physical red-arc ownership remains under test.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                speedEngine?.reassertOriginalSpeedMarker(
                    reason: active ? "Navigation renderer activated" : "Freeride renderer activated"
                )
            }
        }
        routeGuidance.onRoadContextChanged = { [weak speedEngine] context in
            speedEngine?.updateCarPlayRouteContext(context)
        }
        routeGuidance.vehicleSpeedMphProvider = { [weak speedEngine] in
            speedEngine?.currentSpeedMph ?? 0
        }
        let ambientLight = AmbientLightMonitor(bluetooth: bluetooth, logger: logger)
        self.ambientLight = ambientLight
        navigation.physicalNavigationModeAllowed = { [weak self] in
            guard let self else { return true }
            return !self.hudU2WLiveRelayActive
        }
        obd.onDashboardProfileApplied = { [weak self] profile in
            self?.scheduleTimeWeatherPostDashboardReassert(reason: "\(profile) dashboard profile applied")
        }
        routeGuidance.onLaneGuidanceChanged = { [weak self] state in
            self?.receiveLiveLaneGuidance(state)
        }
        routeGuidance.onManeuverDelivered = { [weak self] maneuverIndex in
            self?.reassertLiveLaneAfterManeuverDelivery(maneuverIndex: maneuverIndex)
        }
        if #available(iOS 27.0, *) {
            self.externalCapture27 = ExternalNavigationCapture(logger: logger, navigation: self.navigation)
        }

        if UserDefaults.standard.bool(forKey: hudWiFiRecoveryKey) {
            hudWiFiExposureStatus = "Wi-Fi release armed for next HUD BLE connection"
        }

        obd.onConnectionChanged = { [weak self, weak ambientLight] connected in
            // OBD remains useful telemetry/diagnostic state, but v90.29 no longer
            // uses it as permission for ambient animation. HUD transport readiness
            // is the reliable automatic-animation session gate.
            ambientLight?.obdPowerSignal(connected)
            // v90.35.3.18: the item-10 Map Mode compositor experiment is retired.
            // OBD connection changes no longer alter the Map Mode image/layers.
        }

        bluetooth.onWiFiSTAStatusEvent = { [weak self] status, reason, address in
            guard let self else { return }
            self.hudU2WLastSTAStatusAt = Date()

            // Field evidence from v90.35.3.4: the HUD can report stock status=6
            // ("Empty network") while simultaneously returning a valid DHCP address
            // such as 192.168.50.100. U2W's ARP table also shows that peer. Therefore
            // status=6 is not a reliable link-layer disconnect signal on this firmware.
            // The 2026-09-19 field run also produced status=4 ("Address search timeout")
            // together with a real 192.168.50.x HUD address. While Map Mode is active,
            // a valid DHCP address on status 4/6 is therefore enough to enter the bounded
            // current-session viewer monitor. That monitor still requires an actual HUD
            // client + live frame before declaring success, so a stale address cannot
            // create a false-positive Map Mode session.
            let hasAddress = self.isUsableHUDSTAAddress(address)
            let softAddressLink = self.hudU2WLiveRelayActive && hasAddress && (status == 4 || status == 6)
            let linkUp = status == 1 || softAddressLink

            self.hudU2WSTAConnected = linkUp
            if !address.isEmpty {
                self.hudU2WSTAAddress = address
            }
            self.hudU2WSTAReason = reason

            switch status {
            case 1:
                self.hudU2WSTAStatus = self.hudU2WLiveRelayActive ? "Wi-Fi connected — starting HUD display…" : "Connected"
            case 2:
                self.hudU2WSTAStatus = "Disconnected"
            case 3:
                self.hudU2WSTAStatus = "HUD requested hotspot"
            case 4 where linkUp:
                self.hudU2WSTAStatus = "HUD has Wi-Fi IP — verifying current display session…"
            case 4:
                self.hudU2WSTAStatus = "Address search timeout"
            case 5:
                self.hudU2WSTAStatus = "Invalid network info"
            case 6 where linkUp:
                self.hudU2WSTAStatus = "Wi-Fi IP acquired — starting HUD display…"
            case 6:
                self.hudU2WSTAStatus = "Joining U2W Wi-Fi…"
            default:
                self.hudU2WSTAStatus = "Status \(status)"
            }

            if self.hudU2WLiveRelayActive, self.hudU2WCurrentSessionWasReady {
                // Once U2W proved currentSessionReady (clientSeen + liveFrameSent),
                // BLE STA status becomes diagnostic only. Never bounce mode 6/4 from
                // a weak/missing status packet; the first Sep-27 drive proved that
                // policy can hide a healthy physical stream.
                self.logger.log("HUD/U2W HEALTH", "post-ready STA diagnostic only status=\(status) linkUp=\(linkUp ? 1 : 0) address=\(address.isEmpty ? "—" : address); no automatic mode change")
            }

            if self.hudU2WLiveRelayActive, linkUp {
                // A positive HUD STA/DHCP event is a deterministic recovery
                // checkpoint for the independent iPhone -> U2W JPEG ingress.
                self.hudU2WFrameRelay.ensureConnection(reason: "HUD STA link-up status=\(status)")
            }

            if self.hudU2WLiveRelayActive, linkUp, self.hudU2WKivicKickCount == 0 {
                self.primeHUDU2WKivicViewer(
                    reason: status == 1
                        ? "STA status=1 connected"
                        : "STA has DHCP address despite status=\(status)"
                )
            }


            if self.hudSTAPersistenceTestActive {
                self.hudSTAPersistenceTestSawStatusEvent = true
                self.hudSTAPersistenceTestLastLinkUp = linkUp
                self.hudSTAPersistenceTestLastAddress = address
                let expected = self.hudSTAPersistenceTestExpectedAddress
                let sameAddress = !expected.isEmpty && address == expected
                self.hudSTAPersistenceTestStatus = linkUp
                    ? "Mode 4 status event: STA still up at \(address.isEmpty ? "unknown IP" : address)\(sameAddress ? " • same IP" : "")"
                    : "Mode 4 status event: STA reported down (status \(status))"
                self.logger.log(
                    "HUD STA TEST",
                    "mode4 statusEvent=\(status) linkUp=\(linkUp ? 1 : 0) address=\(address.isEmpty ? "—" : address) expected=\(expected.isEmpty ? "—" : expected) reason=\(reason.isEmpty ? "—" : reason)"
                )
            }

            self.logger.log(
                "HUD/U2W STA",
                "event status=\(status) linkUp=\(linkUp) address=\(address.isEmpty ? "—" : address) reason=\(reason.isEmpty ? "—" : reason)"
            )
        }

        speedEngine.onSpeedStateChanged = { [weak ambientLight, weak bluetooth] speedMph, limitMph, available in
            ambientLight?.updateOverspeedWarning(
                gpsSpeedMph: speedMph,
                speedLimitMph: limitMph,
                limitAvailable: available
            )
            bluetooth?.updateOBDTraceReferenceSpeed(gpsMph: speedMph)
        }

        nowPlaying.onTrackChanged = { [weak self] artist, track in
            self?.pushNowPlayingMetadataToHUD(artist: artist, track: track)
        }

        bluetooth.onTransportReady = { [weak self] in
            guard let self else { return }
            self.ambientLight.hudTransportPowerSignal(true)
            self.speedEngine.primeRectangularStyle()
            self.routeGuidance.start(reason: "HUD BLE transport ready")
            self.nowPlaying.start(reason: "HUD BLE transport ready")
            // v90.35.3.24.15: MainVideo deliberately remains OFF in ordinary
            // Navigation/Freeride. Only an explicit Map Mode attempt may start it.
            self.logger.log("NAV PRIORITY", "HUD BLE ready; Route Guidance + Now Playing active; automaticMapMode=\(self.automaticMapModeEnabled ? 1 : 0)")

            if UserDefaults.standard.bool(forKey: self.hudWiFiRecoveryKey),
               !self.hudWiFiExposureActive {
                self.disableHUDWiFiExposure(reason: "BLE transport recovery")
            }

            self.scheduleHUDRehydration(reason: "BLE transport ready")
            self.scheduleAutomaticMapModeStart(reason: "HUD BLE transport ready")
        }

        bluetooth.onHUDSessionReset = { [weak self] in
            guard let self else { return }
            self.speedEngine.primeRectangularStyle()
            self.scheduleHUDRehydration(reason: "HUD firmware hello / physical session reset")
            // Mode 6 can emit a firmware hello. The guarded reconciler will not
            // restart a live/current attempt or issue duplicate enable requests.
            self.scheduleAutomaticMapModeStart(reason: "HUD physical session reset")
        }

        bluetooth.onTransportDisconnected = { [weak self] in
            guard let self else { return }
            // Ambient animation is gated by the actual HUD transport session.
            // Any HUD disconnect closes that gate; courtesy lights may remain on,
            // but automatic Breath waits for the next HUD transport connection.
            self.ambientLight.hudTransportPowerSignal(false)
            self.automaticMapModeScheduleGeneration &+= 1
            self.automaticMapModeStartTask?.cancel()
            self.automaticMapModeStartTask = nil
            self.automaticMapModeAttemptedOnThisConnection = false
            self.automaticMapModeRetryDeadline = .distantPast
            self.nativeMapModeMessageStage = ""
            self.hudU2WMapModeAttemptGeneration &+= 1
            self.hudRehydrateTask?.cancel()
            self.hudRehydrateTask = nil
            self.hudReassertTask?.cancel()
            self.hudReassertTask = nil
            self.timeWeatherPostDashboardTask?.cancel()
            self.timeWeatherPostDashboardTask = nil
            self.timeWeatherColdOffSyncTask?.cancel()
            self.timeWeatherColdOffSyncTask = nil
            self.hudU2WSTAStatusTask?.cancel()
            self.hudU2WSTAStatusTask = nil
            self.hudU2WJoinRecoveryTask?.cancel()
            self.hudU2WJoinRecoveryTask = nil
            self.hudU2WPendingSessionMonitorTask?.cancel()
            self.hudU2WPendingSessionMonitorTask = nil
            self.hudSTAPersistenceTestTask?.cancel()
            self.hudSTAPersistenceTestTask = nil
            self.hudSTAPersistenceTestActive = false
            self.hudU2WNativeOBDProbeTask?.cancel()
            self.hudU2WNativeOBDProbeTask = nil
            self.hudU2WNativeOBDProbeActive = false
            self.hudU2WNativeOBDProbePending = false
            self.hudU2WNativeOBDProbeStatus = "Stopped — HUD BLE disconnected"
            self.hudOBDDeepProbeV3Task?.cancel()
            self.hudOBDDeepProbeV3Task = nil
            if self.hudOBDDeepProbeV3Active {
                self.bluetooth.endOBDDeepSpeedProbe(reason: "HUD BLE disconnected")
            }
            self.hudOBDDeepProbeV3Active = false
            self.hudOBDDeepProbeV3Status = "Stopped — HUD BLE disconnected"
            self.hudOBDInternalProbeV4Task?.cancel()
            self.hudOBDInternalProbeV4Task = nil
            self.hudOBDInternalProbeV4Active = false
            self.hudOBDInternalProbeV4Status = "Stopped — HUD BLE disconnected"
            self.hudU2WRelayFrameTask?.cancel()
            self.hudU2WRelayFrameTask = nil
            self.hudU2WFrameRelay.stop(reason: "HUD BLE transport disconnected")
            // v24.38: A HUD BLE disconnect ends physical Map Mode ownership.
            // Invalidate the direct ELM generation synchronously so its production
            // watchdog never keeps scanning for hours after the car/HUD is gone.
            self.mapModeDirectOBDOwnershipTask?.cancel()
            self.mapModeDirectOBDOwnershipTask = nil
            self.directELM.releaseMapModeOwnership()
            self.obd.clearDirectELMOwnershipSuspensionAfterHUDDisconnect(reason: "HUD BLE disconnected")
            self.mapModeDirectOBDOwnershipStatus = "HUD offline • iPhone OBD released"
            self.logger.log("OBD OWNERSHIP", "HUD BLE disconnect: direct ELM ownership and recovery cancelled; stock HUD OBD will rehydrate on reconnect")
            self.hudU2WLiveRelayActive = false
            self.updateMapModeIdleTimerPolicy(reason: "HUD BLE disconnected")
            self.hudU2WSTAConnected = false
            self.laneGuidanceRefreshTask?.cancel()
            self.laneGuidanceRefreshTask = nil
            self.postManeuverLaneClearTask?.cancel()
            self.postManeuverLaneClearTask = nil
            self.laneRendererResetTask?.cancel()
            self.laneRendererResetTask = nil
            self.laneRightSideProbeActive = false
            self.laneRightSideProbeWidget = nil
            self.hudWiFiExposureTask?.cancel()
            self.hudWiFiExposureTask = nil
            self.firmwareMaintenanceTask?.cancel()
            self.firmwareMaintenanceTask = nil
            self.stopPersistentMusic(sendRestorePackets: false, reason: "HUD BLE transport disconnected")
            if self.firmwareMaintenanceActive {
                self.firmwareMaintenanceActive = false
                self.maintenance.disconnectADB()
            }
            if self.hudWiFiExposureActive {
                self.hudWiFiExposureActive = false
                self.hudWiFiExposureStatus = "BLE lost — Wi-Fi release armed for reconnect"
                UserDefaults.standard.set(true, forKey: self.hudWiFiRecoveryKey)
            }
            self.obd.transportDisconnected()
            self.routeGuidance.stop(reason: "HUD BLE transport disconnected")
            self.nowPlaying.stop(reason: "HUD BLE transport disconnected")
            self.mainVideoPreviewActive = false
            self.mainVideo.stop(reason: "HUD BLE transport disconnected — navigation-priority fail closed")
            self.logger.log(
                "HUD SESSION",
                "BLE transport disconnected; experimental MainVideo stopped so no adapter video relay remains active"
            )

            if self.mapModeActive {
                self.mapModeFrameTask?.cancel()
                self.mapModeFrameTask = nil
                self.mapModeOBDOverlayTask?.cancel()
                self.mapModeOBDOverlayTask = nil
                self.mapModeCastServer.stop()
                self.mapModeActive = false
                self.mapModeStatus = "Map Mode stopped — HUD BLE disconnected; restore armed for reconnect"
                UserDefaults.standard.set(true, forKey: self.hudWiFiRecoveryKey)
            }
        }

        mapModeCastServer.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleMapModeCastEvent(event)
            }
        }

        // v24.33: App Intents may run in the background. Share the already-running
        // AppState if available; the saved preference remains authoritative if not.
        HUDMapModeShortcutCoordinator.shared.activeState = self
        // do NOT start MainVideo at app launch. Auto ON is a saved preference;
        // actual live-video work starts only when the HUD transport is ready.
    }

    /// The original HUDWAY protocol separates dashboard profile configuration
    /// (`HudWidgetCommandPacket`, type 0/1) from the active Navigation/Freeride
    /// mode (`navigationState`). Rehydrating both profiles must therefore finish by
    /// restoring the actual active mode; otherwise a firmware/session reset can
    /// leave the HUD center presentation in the wrong state even though the
    /// Freeride type-0 profile itself is correct.
    private func restoreDashboardOperatingMode(reason: String) {
        guard bluetooth.state == .connected else { return }
        if navigation.navigationActive {
            bluetooth.enqueue(
                HudCommands.navigationState(true),
                label: "Restore dashboard mode → Navigation ON"
            )
            // The CarPlay adapter feed owns maneuver re-delivery. Do not
            // fabricate/resend the controller's default instruction.
            logger.log("DASHBOARD MODE", "Restored Navigation ON after profile rehydration reason=\(reason)")
        } else {
            bluetooth.enqueue(
                HudCommands.navigationState(false),
                label: "Restore dashboard mode → Freeride (Navigation OFF)"
            )
            logger.log(
                "DASHBOARD MODE",
                "Restored original Freeride active mode via Navigation OFF after profile rehydration reason=\(reason)"
            )
        }
    }


    func initializeHUD() {
        logger.log("APP", "Initialize HUD requested")
        bluetooth.initializeHUD()
    }

    /// Persistent top-bar shortcut for adapter-only CarPlay Route Guidance.
    /// It never starts ScreenCaptureKit and never forces Navigation ON without
    /// a fresh active adapter route. If the feed is absent, HUD remains Freeride.
    func quickStartNavigation() {
        logger.log("QUICK ACTION", "Navigation shortcut tapped — adapter-only Route Guidance refresh")
        routeGuidance.start(reason: "Navigation shortcut")
        routeGuidance.refreshNow()
    }

    /// Persistent top-bar shortcut: refresh the passive CarPlay Now Playing feed.
    /// No media-app authorization or app switching is required.
    func quickRefreshNowPlaying() {
        logger.log("QUICK ACTION", "Music shortcut tapped — CarPlay Now Playing refresh")
        nowPlaying.refreshNow()
    }

    func applyBrightness() {
        // v90.16: when ambient headlight automation owns HUD Auto Brightness,
        // do not let the generic persisted HUD setting fight that consensus during
        // rehydration or a settings refresh. rehydrateHUDState()/headlight edges
        // are the single owner until the ambient trigger is disabled.
        if ambientLight.enabled && ambientLight.hudBrightnessTriggerEnabled {
            logger.log(
                "HUD BRIGHTNESS",
                "Generic brightness apply deferred — ambient headlight consensus owns HUD Auto Brightness"
            )
            return
        }

        bluetooth.enqueue(HudCommands.autoBrightness(settings.autoBrightness), label: "Auto brightness \(settings.autoBrightness)")
        if !settings.autoBrightness {
            bluetooth.enqueue(HudCommands.manualBrightness(settings.brightness), label: "Brightness \(settings.brightness)")
        }
    }

    func applyTimeWeather() {
        bluetooth.enqueue(HudCommands.timeWeather(settings.showTimeWeather), label: "Time/weather \(settings.showTimeWeather)")
    }

    /// Dashboard/profile reconstruction on the physical 1.1.27 firmware can
    /// restore the bottom time/weather panel to its boot default after an earlier
    /// OFF packet. Reassert the *current persisted setting* after the profile has
    /// settled. This is debounced because rehydration writes Freeride and
    /// Navigation profiles back-to-back.
    private func scheduleTimeWeatherPostDashboardReassert(reason: String) {
        timeWeatherPostDashboardTask?.cancel()
        timeWeatherPostDashboardTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, self.bluetooth.state == .connected else { return }
            let enabled = self.settings.showTimeWeather
            self.bluetooth.enqueue(
                HudCommands.timeWeather(enabled),
                label: "Post-dashboard time/weather \(enabled) — \(reason)"
            )
            self.logger.log(
                "TIME/WEATHER",
                "Reasserted persisted state=\(enabled ? "ON" : "OFF") after dashboard profile reason=\(reason)"
            )
            self.timeWeatherPostDashboardTask = nil
        }
    }

    /// v90.35 field correction: OFF is now authoritative at cold boot.
    ///
    /// The previous v90.34.16 workaround intentionally sent a transient ON -> OFF
    /// edge when the saved setting was OFF. The 2026-09-11 drive proved that the
    /// transient ON itself can leave the panel visibly enabled. Never transmit ON
    /// from an OFF setting; issue one delayed OFF-only reassert after the final
    /// dashboard/profile reconstruction instead.
    private func scheduleTimeWeatherColdOffSynchronization(reason: String) {
        timeWeatherColdOffSyncTask?.cancel()
        guard !settings.showTimeWeather else { return }

        timeWeatherColdOffSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.timeWeatherColdOffSyncTask = nil }

            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled,
                  self.bluetooth.state == .connected,
                  !self.settings.showTimeWeather else { return }

            self.bluetooth.enqueue(
                HudCommands.timeWeather(false),
                label: "Cold-session time/weather authoritative OFF"
            )
            self.logger.log(
                "TIME/WEATHER",
                "Cold-session delayed OFF-only reassert reason=\(reason); no transient ON packet sent"
            )
        }
    }

    /// Restore the normal dashboard/profile and speed-limit state after a
    /// temporary speed-marker probe, including any D3 stock-Freeride override.
    func restoreHUDAfterSpeedMarkerProbe() {
        guard bluetooth.state == .connected else {
            speedEngine.restoreLiveSpeedLimitStateAfterMarkerProbe()
            return
        }
        obd.applyWidgetSelection()
        restoreDashboardOperatingMode(reason: "speed-marker probe restore")
        applyTimeWeather()
        speedEngine.restoreLiveSpeedLimitStateAfterMarkerProbe()
        logger.log("SPEED MARKER PROBE", "Restored current HUD dashboard + live speed-limit state")
    }

    // MARK: - Original HUDWAY display calibration

    func setDisplayScaleAdjustment(_ value: Int) {
        settings.displayScaleAdjustment = min(100, max(0, value))
        displayScaleApplyTask?.cancel()
        guard bluetooth.state == .connected else {
            logger.log("HUD DISPLAY", "Saved Scale=\(settings.displayScaleAdjustment) while HUD disconnected")
            return
        }
        displayScaleApplyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self, !Task.isCancelled else { return }
            self.applyDisplayScale()
            self.displayScaleApplyTask = nil
        }
    }

    func setDisplayPerspectiveAdjustment(_ value: Int) {
        settings.displayPerspectiveAdjustment = min(100, max(0, value))
        displayPerspectiveApplyTask?.cancel()
        guard bluetooth.state == .connected else {
            logger.log("HUD DISPLAY", "Saved Perspective=\(settings.displayPerspectiveAdjustment) while HUD disconnected")
            return
        }
        displayPerspectiveApplyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self, !Task.isCancelled else { return }
            self.applyDisplayPerspective()
            self.displayPerspectiveApplyTask = nil
        }
    }

    func applyDisplayScale() {
        let wire = settings.displayScaleWireValue
        bluetooth.enqueue(
            HudCommands.layoutSize(wire),
            label: String(format: "HUD Scale %d → layoutSize %.4f", settings.displayScaleAdjustment, Double(wire))
        )
        logger.log("HUD DISPLAY", String(format: "Scale seeker=%d wire=%.4f", settings.displayScaleAdjustment, Double(wire)))
    }

    func applyDisplayPerspective() {
        let wire = settings.displayPerspectiveWireValue
        bluetooth.enqueue(
            HudCommands.keyStone(wire),
            label: String(format: "HUD Perspective %d → keyStone %.4f", settings.displayPerspectiveAdjustment, Double(wire))
        )
        logger.log("HUD DISPLAY", String(format: "Perspective seeker=%d wire=%.4f", settings.displayPerspectiveAdjustment, Double(wire)))
    }

    func applyDisplayCalibration() {
        applyDisplayScale()
        applyDisplayPerspective()
    }

    func resetDisplayCalibrationToStock() {
        displayScaleApplyTask?.cancel()
        displayPerspectiveApplyTask?.cancel()
        settings.displayScaleAdjustment = 0
        settings.displayPerspectiveAdjustment = 0
        if bluetooth.state == .connected {
            applyDisplayCalibration()
        } else {
            logger.log("HUD DISPLAY", "Reset Scale/Perspective to stock 0/0; will reapply on next HUD connection")
        }
    }


    func applyColorTheme() {
        bluetooth.enqueue(
            HudCommands.baseColor(settings.colorTheme),
            label: "HUD color theme \(settings.colorTheme.rawValue) \(settings.colorTheme.originalWireValue)"
        )
        logger.log(
            "HUD COLOR",
            "Applied \(settings.colorTheme.rawValue) raw=\(settings.colorTheme.originalWireValue)"
        )
    }


    func applyNotificationSettings() {
        logger.log("NOTIFICATION", "Applying HUD ANCS notification filter settings")

        bluetooth.enqueue(
            HudCommands.notificationSettingsInit(),
            label: "Notification filter init"
        )
        bluetooth.enqueue(
            HudCommands.notificationsMasterEnabled(true),
            label: "Notifications master ON"
        )
        bluetooth.enqueue(
            HudCommands.notificationTimeout(seconds: settings.notificationExposureSeconds),
            label: "Notification timeout \(settings.notificationExposureSeconds)s"
        )
        bluetooth.enqueue(
            HudCommands.notificationLineCount(settings.notificationLines),
            label: "Notification lines \(settings.notificationLines)"
        )

        bluetooth.enqueue(
            HudCommands.musicNotificationFilter(enabled: settings.notifyMusic),
            label: "Music notification popups \(settings.notifyMusic ? "ON" : "OFF")"
        )
        musicFilterInitialized = settings.notifyMusic

        if settings.notifyAll {
            logger.log("NOTIFICATION", "All notifications mode enabled")
            return
        }

        let selections: [(HudNotificationKind, Bool)] = [
            (.calls, settings.notifyCalls),
            (.messages, settings.notifyMessages),
            (.calendar, settings.notifyCalendar),
            (.gmail, settings.notifyGmail),
            (.weChat, settings.notifyWeChat),
            (.kakaoTalk, settings.notifyKakaoTalk)
        ]

        for (kind, enabled) in selections where enabled {
            logger.log(
                "NOTIFICATION FILTER",
                "\(kind.displayName): \(kind.identifiers.joined(separator: ", "))"
            )
            bluetooth.enqueue(
                HudCommands.notificationFilter(
                    enabled: true,
                    textColor: kind.textColor,
                    icon: kind.hudIcon,
                    identifiers: kind.identifiers
                ),
                label: "Notification filter \(kind.displayName)"
            )
        }
    }

    func applyDashboardPreset() {
        let p = settings.selectedPreset
        if p.name == "Freeride" {
            // The original HUDWAY Freeride mode is the type=0 dashboard packet
            // with center=Simple and user-selectable side widgets. Route the
            // generic Dashboard preset through that exact implementation so the
            // Dashboard screen cannot replace the original center RPM/bar UI with
            // the older approximation (`center=Speedo`).
            obd.applyFreerideWidgets()
            logger.log("DASHBOARD", "Freeride preset routed to original type=0 center=Simple implementation")
            return
        }
        bluetooth.enqueue(
            HudCommands.dashboard(left: p.left, center: p.center, right: p.right, navigationLayout: p.navigationLayout),
            label: "Dashboard \(p.name)"
        )
        scheduleTimeWeatherPostDashboardReassert(reason: "Dashboard preset \(p.name)")
    }



    // MARK: - v90.35.3.11 road-test relay + v8.15.1 no-fallback primer
    // U2W v8.15 keeps the proven mode-6 join sequence while making relay status session-scoped.

    /// App-only live CarPlay map preview. This starts only the tiny v8.31 raw
    /// relay + iPhone parser/decoder. It does NOT start the U2W HUD JPEG relay,
    /// change HUD Wi-Fi state, or send KivicCast mode 6. Navigation Mode therefore
    /// remains authoritative on the physical HUD while the preview is running.
    /// v90.35.3.24.21: one parked tap collects the synchronized iPhone-side
    /// MainVideo evidence plus best-effort adapter snapshots. Large adapter
    /// downloads are deferred until collection; only the existing low-frequency
    /// passive source/topology observer may run during the diagnostic drive.
    /// Tap while safely parked, without toggling CarPlay. Captures lossless
    /// decoded source, a freshly rendered HUD image and the actual last-sent
    /// JPEG. The fault marker also reserves an independent 8+8 MiB raw window.
    func recordLiveMapColorCheckpoint(isFault: Bool) {
        guard let decoded = mainVideo.latestFrame else {
            liveMapColorMarkerStatus = "No decoded live-map frame available"
            return
        }
        liveMapColorMarkerCount += 1
        let type = isFault ? "issue" : "normal"
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let label = "\(type)_\(timestamp)_\(liveMapColorMarkerCount)"
        let appearance = mapModeSettings.mapAppearance.rawValue
        let filterSummary = "appearance=\(appearance) brightness=\(mapModeSettings.customMapBrightness) " +
            "saturation=\(mapModeSettings.customMapSaturation) " +
            "contrast=\(mapModeSettings.customMapContrast) dim=\(mapModeSettings.customMapDimming)"
        liveMapDiagnostics.record("color_marker", isFault ? "COLOR_ISSUE_REPORTED" : "COLOR_NORMAL_REFERENCE", fields: [
            "label": label, "time": timestamp, "filter": filterSummary,
            "video_phase": mainVideo.transportPhase, "frames": mainVideo.frameCount,
            "raw_bytes": mainVideo.receivedBytes, "decoder": mainVideo.decoderSummary,
            "sanitizer": mainVideo.sanitizerSummary,
            "map_mode_active": mapModeActive, "hud_relay_active": hudU2WLiveRelayActive,
            "source_width": decoded.size.width, "source_height": decoded.size.height
        ])
        logger.log("MAP COLOR MARKER", "\(label) \(filterSummary) raw=\(mainVideo.receivedBytes) frame=\(mainVideo.frameCount)")
        liveMapDiagnostics.capturePNG(decoded, label: "color_\(label)_decoded")
        if let actual = hudU2WFrameRelay.lastSuccessfulJPEG {
            liveMapDiagnostics.captureJPEG(actual, label: "color_\(label)_hud_last_sent")
        }
        let snapshot = makeMapModeSnapshot(
            useFrozenRouteWhenUnavailable: false,
            allowDesignFallback: false
        )
        if let rendered = HudMapModeFrameRenderer.jpeg(
            snapshot: snapshot,
            settings: mapModeSettings,
            sourceMapImage: decoded,
            suppressCustomSpeedForNativeOBDProbe: false,
            warningHiddenTarget: nil
        ) {
            liveMapDiagnostics.captureJPEG(rendered, label: "color_\(label)_rendered")
        }
        mainVideo.requestColorReferenceCapture(label: label)
        if isFault {
            liveMapDiagnostics.triggerColorEvidenceWindow(label, detail: filterSummary)
        }
        liveMapColorMarkerStatus = isFault
            ? "Color issue marked • keep Map Mode active briefly, then export while parked"
            : "Normal reference saved • ready for your drive"
    }

    /// Explicit only, never a periodic automatic color classifier or reset.
    /// Preserve a before-image first. The worker will refuse a destructive
    /// decoder reset if no independently validated recent IDR is available.
    func recoverLiveMapColorsManually() {
        guard !liveMapDiagnosticCollecting else {
            liveMapDiagnosticStatus = "Finish diagnostic export before trying color recovery"
            return
        }
        guard mainVideo.canRequestManualColorRecovery else {
            _ = mainVideo.requestManualColorRecovery() // reports the precise refusal
            return
        }
        recordLiveMapColorCheckpoint(isFault: true)
        logger.log("MANUAL COLOR RECOVERY", "Parked user requested proof-gated same-TCP decoder recovery; adapter and HUD relay unchanged")
        _ = mainVideo.requestManualColorRecovery()
    }

    func collectLiveMapDiagnosticBundle() {
        guard !liveMapDiagnosticCollecting else { return }
        liveMapDiagnosticCollecting = true
        liveMapDiagnosticStatus = "Collecting parked live-map evidence…"
        liveMapDiagnosticBundleURL = nil

        if let image = mainVideo.latestFrame {
            liveMapDiagnostics.captureImage(image, label: "decoded_final_preview")
        }
        if let jpeg = hudU2WFrameRelay.lastSuccessfulJPEG {
            liveMapDiagnostics.captureJPEG(jpeg, label: "hud_last_confirmed_jpeg")
        }
        liveMapDiagnostics.record("export", "user_requested", fields: [
            "map_mode_active": mapModeActive,
            "preview_active": mainVideoPreviewActive,
            "video_phase": mainVideo.transportPhase,
            "video_frames": mainVideo.frameCount,
            "raw_bytes": mainVideo.receivedBytes
        ])
        liveMapDiagnostics.triggerEvidenceWindow("collection_time", detail: "parked one-tap collection checkpoint")

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.liveMapDiagnosticCollecting = false }
            var evidence: [(name: String, data: Data)] = []
            let snapshots: [(String, String, TimeInterval)] = [
                ("u2wvideo-relay-status.cgi", "http://192.168.50.2/cgi-bin/u2wvideo-relay-status.cgi", 5),
                ("u2wresource-status.cgi", "http://192.168.50.2/cgi-bin/u2wresource-status.cgi", 5),
                ("u2wvideo-forensic-status.cgi", "http://192.168.50.2/cgi-bin/u2wvideo-forensic-status.cgi", 6),
                ("u2wvideo-seam-log.cgi", "http://192.168.50.2/cgi-bin/u2wvideo-seam-log.cgi", 6),
                ("u2wvideo-status.cgi", "http://192.168.50.2/cgi-bin/u2wvideo-status.cgi", 5),
                ("u2whud-status.cgi", "http://192.168.50.2/cgi-bin/u2whud-status.cgi", 5),
                ("u2wrgd-live.cgi", "http://192.168.50.2/cgi-bin/u2wrgd-live.cgi", 5),
                ("u2wvideo-diag-status.cgi", "http://192.168.50.2/cgi-bin/u2wvideo-diag-status.cgi", 6)
            ]
            for (name, rawURL, timeout) in snapshots {
                if let data = await self.fetchLiveMapDiagnosticEvidence(rawURL, timeout: timeout) {
                    evidence.append((name, data))
                }
            }

            // v8.38 retains the v8.37 binary old-tail/new-head evidence across MainVideo
            // generation seams without touching the relay or CarPlay processes.
            // Fetch this parked-only bundle before the generic historical dump so
            // the exact boundary samples are captured in the same iPhone ZIP.
            if let forensic = await self.fetchLiveMapDiagnosticEvidence(
                "http://192.168.50.2/cgi-bin/u2wvideo-forensic-bundle.cgi",
                timeout: 45
            ), forensic.count > 32 {
                evidence.append(("U2W_v8.38_ForensicAndBootstrap.tar.gz", forensic))
            }

            // v8.31 is based on the v8.27.2 diagnostic image. If its passive
            // bundle endpoint is present, include it automatically after parking.
            // Failure is non-fatal because the iPhone recorder already contains
            // exact raw TCP startup/fault/tail evidence.
            if let bundle = await self.fetchLiveMapDiagnosticEvidence(
                "http://192.168.50.2/cgi-bin/u2wvideo-diag-bundle.cgi",
                timeout: 90
            ), bundle.count > 32 {
                evidence.append(("U2W_MainVideo_Passive_Diagnostic.tar.gz", bundle))
            }

            let stateText = """
            HUD Controller v90.35.3.24.42 — verified Current + Nav road identity / bounded OBD shutdown
            timestamp=\(ISO8601DateFormatter().string(from: Date()))
            paired_u2w=v8.40 Resource-Safe Bootstrap + v8.39 Session Boundary Recovery + v8.38 Read-Only Startup Bootstrap + v8.37 Forensic Seam Capture + unchanged v8.35 helper (injection deferred) + unchanged v8.34 Hard-Bounded Mirror + exact v8.31 Raw Relay
            map_mode_active=\(self.mapModeActive)
            app_preview_active=\(self.mainVideoPreviewActive)
            mainvideo_phase=\(self.mainVideo.transportPhase)
            color_marker_status=\(self.liveMapColorMarkerStatus)
            map_appearance=\(self.mapModeSettings.mapAppearance.rawValue)
            color_custom_brightness=\(self.mapModeSettings.customMapBrightness)
            color_custom_saturation=\(self.mapModeSettings.customMapSaturation)
            color_custom_contrast=\(self.mapModeSettings.customMapContrast)
            color_custom_dimming=\(self.mapModeSettings.customMapDimming)
            mainvideo_status=\(self.mainVideo.status)
            mainvideo_connected=\(self.mainVideo.connected)
            mainvideo_frames=\(self.mainVideo.frameCount)
            mainvideo_source=\(self.mainVideo.sourceSize)
            mainvideo_received_bytes=\(self.mainVideo.receivedBytes)
            mainvideo_last_frame_age=\(self.mainVideo.lastFrameAgeSeconds.map { String(format: "%.3f", $0) } ?? "none")
            mainvideo_filter=\(self.mainVideo.sanitizerSummary)
            mainvideo_decoder=\(self.mainVideo.decoderSummary)
            mainvideo_relay=\(self.mainVideo.adapterCacheSummary)
            background_probe_active=\(self.mapModeSettings.backgroundProbeMode.rawValue)
            background_probe_status=\(self.mainVideo.backgroundProbeStatus)
            iphone_network=\(self.mainVideo.networkPathSummary)
            hud_sta_status=\(self.hudU2WSTAStatus)
            hud_sta_ip=\(self.hudU2WSTAAddress.isEmpty ? "none" : self.hudU2WSTAAddress)
            hud_sta_reason=\(self.hudU2WSTAReason.isEmpty ? "none" : self.hudU2WSTAReason)
            frame_ingress_status=\(self.hudU2WFrameRelay.status)
            hud_frames_sent=\(self.hudU2WFrameRelay.sentFrameCount)
            hud_frames_dropped=\(self.hudU2WFrameRelay.droppedFrameCount)
            hud_ingress_reconnects=\(self.hudU2WFrameRelay.reconnectCount)
            hud_actual_fps=\(String(format: "%.3f", self.hudU2WFrameRelay.actualFPS))
            hud_recent_kbps=\(String(format: "%.3f", self.hudU2WFrameRelay.recentKilobytesPerSecond))
            map_speed_source=\(self.mapModeSpeedSourceSummary)
            direct_elm_status=\(self.directELM.ownershipStatus)
            direct_elm_speed=\(self.directELM.currentSpeedMph.map(String.init) ?? "none")
            adapter_snapshot_files=\(evidence.count)
            """

            do {
                let url = try self.liveMapDiagnostics.exportBundle(
                    hudLogURL: self.logger.currentFileURL,
                    summary: stateText,
                    externalEvidence: evidence
                )
                self.liveMapDiagnosticBundleURL = url
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                let bundleBytes = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                self.liveMapDiagnosticStatus = "Ready • \(ByteCountFormatter.string(fromByteCount: bundleBytes, countStyle: .file))"
                self.logger.log("LIVE MAP DIAG", "One-drive diagnostic ZIP ready: \(url.lastPathComponent) adapterFiles=\(evidence.count)")
            } catch {
                self.liveMapDiagnosticStatus = "Collection failed: \(error.localizedDescription)"
                self.logger.log("LIVE MAP DIAG", "Diagnostic ZIP export failed: \(error.localizedDescription)")
            }
        }
    }

    private func fetchLiveMapDiagnosticEvidence(_ rawURL: String, timeout: TimeInterval) async -> Data? {
        guard let url = URL(string: rawURL) else { return nil }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeout
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200...299).contains(code), !data.isEmpty else {
                liveMapDiagnostics.record("adapter_snapshot", "http_non_success", fields: ["url": rawURL, "http": code, "bytes": data.count])
                return nil
            }
            liveMapDiagnostics.record("adapter_snapshot", "captured", fields: ["url": rawURL, "http": code, "bytes": data.count])
            return data
        } catch {
            liveMapDiagnostics.record("adapter_snapshot", "failed", fields: ["url": rawURL, "error": error.localizedDescription])
            return nil
        }
    }

    // MARK: - v90.35.3.24.28 Map Mode direct OBD ownership

    private func beginMapModeDirectOBDOwnership(reason: String) {
        mapModeDirectOBDOwnershipTask?.cancel()
        mapModeDirectOBDOwnershipStatus = "Releasing HUD OBD…"
        logger.log("OBD OWNERSHIP", "Map Mode handoff BEGIN reason=\(reason)")
        obd.suspendForDirectELMOwnership(reason: reason)
        mapModeDirectOBDOwnershipTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // The tested ELM stops advertising while the HUD owns it. Give the HUD
            // stock disconnect command a short bounded window before scanning.
            for _ in 0..<12 {
                guard !Task.isCancelled else { return }
                if !self.obd.connected { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled else { return }
            self.mapModeDirectOBDOwnershipStatus = "Connecting iPhone to OBDII…"
            self.directELM.claimForMapMode()
            self.logger.log("OBD OWNERSHIP", "Map Mode handoff HUD RELEASED; direct ELM claim started")
        }
    }

    private func endMapModeDirectOBDOwnership(reason: String) {
        mapModeDirectOBDOwnershipTask?.cancel()
        mapModeDirectOBDOwnershipStatus = "Returning OBD to HUD…"
        logger.log("OBD OWNERSHIP", "Map Mode handoff END reason=\(reason); cancelling/confirming direct ELM release before HUD reconnect")
        mapModeDirectOBDOwnershipTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let confirmed = await self.directELM.releaseMapModeOwnershipAndWait(timeout: 2.5)
            guard !Task.isCancelled else { return }
            self.logger.log("OBD OWNERSHIP", "Map Mode handoff release barrier complete confirmed=\(confirmed ? 1 : 0); resuming HUD ownership reason=\(reason)")
            self.obd.resumeAfterDirectELMOwnership(reason: reason)
            self.mapModeDirectOBDOwnershipStatus = confirmed ? "HUD reclaiming OBD" : "HUD reclaiming OBD • late iPhone callbacks blocked"
            self.mapModeDirectOBDOwnershipTask = nil
        }
    }

    var mapModeSpeedSourceSummary: String {
        if let mph = directELM.freshSpeedMph() { return "OBD • \(mph) mph" }
        if hudU2WLiveRelayActive || mapModeActive {
            return "\(directELM.speedSourceSummary) • GPS \(speedEngine.currentSpeedMph) mph"
        }
        return "HUD/stock speed"
    }



    func setMapModePreventAutoLock(_ enabled: Bool) {
        mapModeSettings.preventAutoLockWhileMapMode = enabled
        updateMapModeIdleTimerPolicy(reason: "setting changed")
    }

    private func updateMapModeIdleTimerPolicy(reason: String) {
        let shouldDisable = mapModeSettings.preventAutoLockWhileMapMode && hudU2WLiveRelayActive
        if UIApplication.shared.isIdleTimerDisabled != shouldDisable {
            UIApplication.shared.isIdleTimerDisabled = shouldDisable
            logger.log("MAP BACKGROUND PROBE", "idleTimerDisabled=\(shouldDisable ? 1 : 0) reason=\(reason)")
        }
    }

    /// Single desired-state entry point for the UI and App Intents. Intentionally
    /// keeps the preference ON when BLE/Wi-Fi/MainVideo fail temporarily.
    func setAutomaticMapModeEnabled(_ enabled: Bool, reason: String) {
        automaticMapModeEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "HUD.MapMode.autoEnabled")
        logger.log("MAP AUTO", "desired=\(enabled ? 1 : 0) reason=\(reason)")
        automaticMapModeScheduleGeneration &+= 1
        automaticMapModeStartTask?.cancel()
        automaticMapModeStartTask = nil
        if enabled {
            // An explicit OFF→ON is also a deliberate manual retry in this BLE session.
            automaticMapModeAttemptedOnThisConnection = false
            automaticMapModeRetryDeadline = .distantPast
            nativeMapModeMessageStage = ""
            scheduleAutomaticMapModeStart(reason: reason)
        } else {
            automaticMapModeAttemptedOnThisConnection = false
            automaticMapModeRetryDeadline = .distantPast
            nativeMapModeMessageStage = ""
            if hudU2WLiveRelayActive || hudU2WSTAStatusTask != nil {
                stopHUDU2WSTAHomeProbe()
            }
        }
    }

    /// Picks up a preference saved by a background Shortcut when the main app
    /// becomes active. Never starts MainVideo without the actual BLE transport.
    func synchronizeAutomaticMapModePreference(reason: String) {
        let saved = UserDefaults.standard.bool(forKey: "HUD.MapMode.autoEnabled")
        if saved != automaticMapModeEnabled {
            setAutomaticMapModeEnabled(saved, reason: reason)
        } else if saved && !hudU2WLiveRelayActive {
            scheduleAutomaticMapModeStart(reason: reason)
        }
    }

    /// Called when adapter Wi-Fi fields are saved, including a default SSID that
    /// was visible in the settings UI but had never been written to UserDefaults.
    /// A saved ON preference triggers one newly eligible, serialized Map Mode
    /// attempt. Never disturb an already active video/HUD session.
    func saveMapModeAdapterWiFiCredentials(ssid: String, password: String) {
        HUDU2WAdapterWiFiCredentials.save(ssid: ssid, password: password)
        if let missing = HUDU2WAdapterWiFiCredentials.missingField() {
            adapterWiFiCredentialsStatus = "Wi-Fi \(missing) required — enter it below and save"
            logger.log("MAP AUTO", "adapter Wi-Fi settings incomplete: missing \(missing)")
            return
        }
        adapterWiFiCredentialsStatus = "Adapter Wi-Fi credentials saved"
        logger.log("MAP AUTO", "adapter Wi-Fi settings saved; password_present=1, automatic=\(automaticMapModeEnabled ? 1 : 0)")
        guard automaticMapModeEnabled, !hudU2WLiveRelayActive, !mapModeActive else { return }
        automaticMapModeScheduleGeneration &+= 1
        automaticMapModeStartTask?.cancel()
        automaticMapModeStartTask = nil
        automaticMapModeAttemptedOnThisConnection = false
        automaticMapModeRetryDeadline = .distantPast
        nativeMapModeMessageStage = ""
        scheduleAutomaticMapModeStart(reason: "adapter Wi-Fi credentials saved")
    }

    /// Show an informational message on the *stock* Free Ride/Navigation renderer.
    /// The HUD's PushMessage packet is reverse engineered but not yet field-verified;
    /// it is opt-out and deliberately does not touch music filters, icon state,
    /// display mode, notification timeout, or the live Map Mode canvas.
    private func showNativeMapModeStartupMessage(stage: String, detail: String) {
        guard automaticMapModeEnabled, bluetooth.state == .connected,
              !hudU2WLiveRelayActive, !mapModeActive, !firmwareMaintenanceActive,
              (UserDefaults.standard.object(forKey: "HUD.MapMode.nativeStartupMessageEnabled") as? Bool ?? true),
              nativeMapModeMessageStage != stage else { return }
        nativeMapModeMessageStage = stage
        bluetooth.enqueue(
            HudCommands.pushMessage(position: 0, type: 0, title: "MAP MODE", message: detail),
            label: "Map Mode stock HUD info: \(stage)"
        )
        logger.log("MAP AUTO", "stock native message stage=\(stage) (experimental INFO / TOP)")
    }

    /// Parked-only physical display check for the reverse-engineered stock
    /// PushMessage renderer. Never alters display mode or sends music packets.
    func testNativeMapModeStartupMessage() {
        guard bluetooth.state == .connected, !hudU2WLiveRelayActive,
              !mapModeActive, !firmwareMaintenanceActive else {
            logger.log("MAP AUTO", "stock INFO test unavailable: HUD must be in stock mode")
            return
        }
        bluetooth.enqueue(
            HudCommands.pushMessage(position: 0, type: 0,
                                    title: "MAP MODE", message: "Initializing... (test)"),
            label: "Parked stock HUD INFO display test"
        )
        logger.log("MAP AUTO", "parked stock HUD PushMessage INFO test transmitted; on-screen rendering unverified")
    }

    private func scheduleAutomaticMapModeStart(reason: String) {
        guard automaticMapModeEnabled,
              bluetooth.state == .connected,
              !hudU2WLiveRelayActive,
              !mapModeActive,
              !firmwareMaintenanceActive,
              !automaticMapModeAttemptedOnThisConnection else { return }
        guard automaticMapModeStartTask == nil, hudU2WSTAStatusTask == nil else { return }
        if let missing = HUDU2WAdapterWiFiCredentials.missingField() {
            adapterWiFiCredentialsStatus = "Wi-Fi \(missing) required — enter it below and save"
            hudU2WSTAStatus = "Auto Map Mode waiting for adapter Wi-Fi \(missing)"
            logger.log("MAP AUTO", "start deferred: missing adapter Wi-Fi \(missing) reason=\(reason)")
            return
        }
        adapterWiFiCredentialsStatus = "Adapter Wi-Fi credentials saved"
        if automaticMapModeRetryDeadline == .distantPast {
            automaticMapModeRetryDeadline = Date().addingTimeInterval(90)
        }
        guard Date() < automaticMapModeRetryDeadline else {
            hudU2WSTAStatus = "Adapter unavailable after 90 s — Navigation retained"
            logger.log("MAP AUTO", "readiness window exhausted; stock Navigation/Free Ride retained")
            showNativeMapModeStartupMessage(stage: "unavailable", detail: "Map Mode unavailable")
            return
        }
        showNativeMapModeStartupMessage(stage: "initializing", detail: "Map Mode initializing...")
        automaticMapModeScheduleGeneration &+= 1
        let generation = automaticMapModeScheduleGeneration
        automaticMapModeStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.automaticMapModeScheduleGeneration == generation {
                    self.automaticMapModeStartTask = nil
                }
            }
            // Stock firmware/dashboard rehydration must complete before switching
            // to KivicCast. Do not mutate OBD or MainVideo until local U2W replies.
            try? await Task.sleep(for: .seconds(5))
            var readinessAttempt = 0
            while !Task.isCancelled,
                  self.automaticMapModeScheduleGeneration == generation,
                  self.automaticMapModeEnabled,
                  self.bluetooth.state == .connected,
                  !self.hudU2WLiveRelayActive,
                  !self.mapModeActive,
                  !self.firmwareMaintenanceActive,
                  !self.automaticMapModeAttemptedOnThisConnection {
                guard Date() < self.automaticMapModeRetryDeadline else {
                    self.hudU2WSTAStatus = "Adapter unavailable after 90 s — Navigation retained"
                    self.logger.log("MAP AUTO", "readiness timeout after \(readinessAttempt) checks; Navigation/OBD preserved")
                    self.showNativeMapModeStartupMessage(stage: "unavailable", detail: "Map Mode unavailable")
                    // Keep Auto armed for a late adapter with one read-only check every 30 s.
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, self.automaticMapModeScheduleGeneration == generation,
                          self.automaticMapModeEnabled, self.bluetooth.state == .connected,
                          !self.hudU2WLiveRelayActive, !self.firmwareMaintenanceActive else { return }
                    let probe = await self.u2wHUDRelayStatus()
                    guard !Task.isCancelled, self.automaticMapModeScheduleGeneration == generation else { return }
                    if probe.sessionID != "—" { self.automaticMapModeRetryDeadline = Date().addingTimeInterval(90) }
                    continue
                }
                readinessAttempt += 1
                // Read-only CGI is intentionally independent of the iOS Internet
                // status, which may remain 'unsatisfied' even while U2W is reachable.
                var ready = false
                do {
                    var request = URLRequest(url: URL(string: "http://192.168.50.2/cgi-bin/u2whud-status.cgi")!)
                    request.timeoutInterval = 3
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    let (body, response) = try await URLSession.shared.data(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    ready = (200...299).contains(status) && Self.recognizesHUDRelay(String(decoding: body, as: UTF8.self))
                    if !ready {
                        self.logger.log("MAP AUTO", "adapter preflight HTTP=\(status) check=\(readinessAttempt)")
                    }
                } catch {
                    self.logger.log("MAP AUTO", "adapter preflight unavailable check=\(readinessAttempt) reason=\(error.localizedDescription)")
                }
                guard !Task.isCancelled,
                      self.automaticMapModeScheduleGeneration == generation,
                      self.automaticMapModeEnabled,
                      self.bluetooth.state == .connected,
                      !self.hudU2WLiveRelayActive,
                      !self.firmwareMaintenanceActive else { return }
                if ready {
                    let credentials = HUDU2WAdapterWiFiCredentials.current()
                    guard !credentials.ssid.isEmpty, !credentials.password.isEmpty else { return }
                    self.automaticMapModeAttemptedOnThisConnection = true
                    self.hudU2WSTAStatus = "Adapter ready — entering Map Mode..."
                    self.showNativeMapModeStartupMessage(stage: "connecting", detail: "Connecting Map Mode...")
                    self.logger.log("MAP AUTO", "adapter HTTP preflight ready on check=\(readinessAttempt); initiating Map Mode reason=\(reason)")
                    self.startHUDU2WSTAHomeProbe(ssid: credentials.ssid, password: credentials.password, automaticAttempt: true)
                    return
                }
                self.hudU2WSTAStatus = "Waiting for CarPlay adapter (check \(readinessAttempt))"
                self.showNativeMapModeStartupMessage(stage: "waiting", detail: "Waiting for CarPlay...")
                try? await Task.sleep(for: .seconds(Int64(min(8, 2 + readinessAttempt))))
            }
        }
    }

    func startHUDU2WSTAHomeProbe(ssid: String, password: String, automaticAttempt: Bool = false) {
        let cleanSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard bluetooth.state == .connected else {
            hudU2WSTAStatus = "Connect HUD over BLE first"
            return
        }
        guard !mapModeActive else {
            hudU2WSTAStatus = "Disable legacy Map Mode first"
            return
        }
        guard !cleanSSID.isEmpty, !password.isEmpty else {
            hudU2WSTAStatus = "Enter U2W SSID and password"
            return
        }
        if hudU2WLiveRelayActive {
            let linkUp = hudU2WSTAConnected || isUsableHUDSTAAddress(hudU2WSTAAddress)
            hudU2WSTAStatus = linkUp
                ? "Relay already active — leave it running or use Retry HUD display once"
                : "Relay already active — waiting for Wi-Fi join"
            requestHUDU2WSTAStatus()
            return
        }

        // Entering stock mode 6 can emit the same firmware/session hello used during
        // ordinary HUD boot. Normal rehydration writes dashboard/navigation state and
        // can tear down KivicCast STA immediately after it connects. Cancel any pending
        // rehydration before the mode-6 transition; while the relay is active, firmware
        // hello events are intentionally not allowed to start another rehydration cycle.
        hudRehydrateTask?.cancel()
        hudRehydrateTask = nil
        hudReassertTask?.cancel()
        hudReassertTask = nil
        timeWeatherColdOffSyncTask?.cancel()
        timeWeatherColdOffSyncTask = nil

        hudU2WSTAStatusTask?.cancel()
        hudU2WMapModeAttemptGeneration &+= 1
        let mapModeAttemptGeneration = hudU2WMapModeAttemptGeneration
        hudU2WRelayFrameTask?.cancel()
        hudU2WKivicKickTask?.cancel()
        hudU2WJoinRecoveryTask?.cancel()
        hudU2WJoinRecoveryTask = nil
        hudU2WFrameRelay.stop(reason: "new relay session")
        hudU2WKivicKickCount = 0
        hudU2WAutomaticViewerRecoveryCount = 0
        hudU2WAutomaticJoinRecoveryCount = 0
        hudU2WDisplayHealthTask?.cancel()
        hudU2WDisplayHealthTask = nil
        hudU2WPendingSessionMonitorTask?.cancel()
        hudU2WPendingSessionMonitorTask = nil
        hudU2WDisplayRecoveryTask?.cancel()
        hudU2WDisplayRecoveryTask = nil
        hudU2WCurrentSessionWasReady = false
        hudU2WReadySessionID = "—"
        hudU2WConsecutiveUnhealthySTAStatus = 0
        hudU2WLastSTAStatusAt = .distantPast
        hudU2WDisplayRecoveryCount = 0
        hudU2WSTAConnected = false
        hudU2WSTAAddress = ""
        hudU2WSTAReason = ""
        hudU2WLiveRelayActive = false
        hudU2WSTAStatus = "Starting U2W v8.15.1 live relay…"
        logger.log("HUD/U2W STA", "live relay start ssid=\(cleanSSID); iPhone remains on U2W AP")
        // Preserve HUD OBD ownership until the adapter ACKs the start request.
        // An unreachable local adapter must not disable stock OBD or Navigation.

        hudU2WSTAStatusTask = Task { @MainActor [weak self] in
            guard let self, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration else { return }
            var automaticStartFailure: String?
            defer {
                if self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration {
                    self.hudU2WSTAStatusTask = nil
                    // A healthy BLE session may outlive temporary U2W Wi-Fi loss.
                    // Re-arm readiness checks only for failed automatic starts.
                    if automaticAttempt, let failure = automaticStartFailure,
                       self.automaticMapModeEnabled,
                       self.bluetooth.state == .connected, !Task.isCancelled {
                        self.automaticMapModeAttemptedOnThisConnection = false
                        self.nativeMapModeMessageStage = ""
                        self.logger.log("MAP AUTO", "rearming readiness after start rejection: \(failure)")
                        if Date() < self.automaticMapModeRetryDeadline {
                            self.scheduleAutomaticMapModeStart(reason: "relay start retry")
                        } else {
                            self.automaticMapModeRetryDeadline = Date().addingTimeInterval(6)
                            self.scheduleAutomaticMapModeStart(reason: "late adapter after prewarm")
                        }
                    }
                }
            }
            do {
                let url = URL(string: "http://192.168.50.2/cgi-bin/u2whud-start.cgi")!
                var request = URLRequest(url: url)
                request.timeoutInterval = 4
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                let text = String(data: data.prefix(320), encoding: .utf8) ?? ""
                self.logger.log("HUD/U2W STA", "U2W v8.15.1 start HTTP=\(code) response=\(text.replacingOccurrences(of: "\n", with: " | "))")
                guard (200...299).contains(code) else {
                    self.hudU2WSTAStatus = "U2W v8.15.1 start failed (HTTP \(code))"
                    automaticStartFailure = "HTTP \(code)"
                    return
                }
            } catch {
                self.hudU2WSTAStatus = "U2W v8.15.1 unreachable"
                self.hudU2WSTAReason = error.localizedDescription
                self.logger.log("HUD/U2W STA", "U2W relay start request failed: \(error.localizedDescription)")
                automaticStartFailure = "adapter unreachable"
                return
            }

            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration else { return }
            self.beginMapModeDirectOBDOwnership(reason: "physical Map Mode adapter start confirmed")

            // v90.35.3.24.21 preserves the field-proven Map Mode contract: the
            // physical HUD JPEG compositor is independent of MainVideo. Start the
            // raw MainVideo decoder opportunistically, but never require a live
            // CarPlay frame before entering Map Mode. If MainVideo is absent or is
            // recovering, HudMapModeCanvas renders its schematic/fallback map.
            self.mainVideo.start(reason: "physical Map Mode live source (optional)")

            let prewarmStartCount = self.hudU2WFrameRelay.sentFrameCount
            self.hudU2WFrameRelay.start()
            self.hudU2WLiveRelayActive = true
            self.startHUDU2WPendingSessionMonitor()
            self.updateMapModeIdleTimerPolicy(reason: "Map Mode relay active")
            self.startHUDU2WRelayFrameLoop()
            self.hudU2WSTAStatus = "Preparing first HUD Map Mode frame…"

            // Historical successful runs connected TCP/15331 and delivered the
            // first JPEG before mode 6. Preserve that sequence. The relay client
            // now has its own 2.5 s Network.framework deadline/reconnect watchdog;
            // this outer window verifies that U2W actually accepted one JPEG.
            var firstFrameDelivered = false
            for _ in 0..<70 { // up to 7 s including one bounded reconnect
                guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration else { return }
                if self.hudU2WFrameRelay.sentFrameCount > prewarmStartCount {
                    firstFrameDelivered = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }

            if !firstFrameDelivered {
                self.hudU2WFrameRelay.ensureConnection(reason: "Map Mode prewarm did not deliver first JPEG")
                for _ in 0..<30 { // final bounded 3 s verification
                    guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration else { return }
                    if self.hudU2WFrameRelay.sentFrameCount > prewarmStartCount {
                        firstFrameDelivered = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }

            guard firstFrameDelivered else {
                automaticStartFailure = "JPEG prewarm"
                self.logger.log(
                    "HUD/U2W STA",
                    "Map Mode prewarm failed: TCP/15331 delivered no JPEG after bounded recovery; stock Navigation retained; MainVideo state is independent"
                )
                self.hudU2WSTAStatus = "HUD frame relay unavailable — Navigation retained"
                self.hudU2WLiveRelayActive = false
                self.updateMapModeIdleTimerPolicy(reason: "Map Mode prewarm failed")
                self.hudU2WRelayFrameTask?.cancel()
                self.hudU2WRelayFrameTask = nil
                self.hudU2WFrameRelay.stop(reason: "Map Mode prewarm failed")
                self.endMapModeDirectOBDOwnership(reason: "Map Mode prewarm failed")
                self.mainVideo.stop(reason: "Map Mode physical relay unavailable")
                if let stopURL = URL(string: "http://192.168.50.2/cgi-bin/u2whud-stop.cgi") {
                    _ = try? await URLSession.shared.data(from: stopURL)
                }
                return
            }

            let liveVideoReady = self.mainVideo.frameCount > 0 && (self.mainVideo.lastFrameAgeSeconds ?? .infinity) < 1.5
            self.logger.log(
                "HUD/U2W STA",
                "fallback-first prewarm complete liveVideo=\(liveVideoReady ? 1 : 0) newFrame=1 sentCount=\(self.hudU2WFrameRelay.sentFrameCount); physical Map Mode no longer depends on MainVideo readiness"
            )

            // v90.35.3.7 intentionally restores the exact control ordering from the
            // first successful physical v8.13 home test: enter mode 6 once, send the
            // credentials once, then leave the stock viewer alone. Do not bounce through
            // mode 4 first and do not send another mode-6 packet when status=1 arrives.
            self.hudU2WSTAConnected = false
            self.hudU2WSTAReason = ""
            self.hudU2WSTAStatus = "Joining \(cleanSSID)…"
            self.logger.log("HUD/U2W STA", "known-good join sequence: mode 6 once → credentials once → wait")
            self.bluetooth.enqueue(HudCommands.kivicMode(6), label: "HUD/U2W live relay → IOS_KIVICCAST_STA_MODE(6) [single start]")
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration else { return }
            self.bluetooth.enqueue(
                HudCommands.wifiSTAMode(ssid: cleanSSID, password: password, security: 2),
                label: "HUD/U2W live relay → Wi-Fi STA credentials for \(cleanSSID) [single start]"
            )

            // Allow association/DHCP to settle, then ask for status. If this firmware
            // returns status=6 together with a valid 192.168.50.x address, the status
            // callback treats that as link-up and immediately kicks the KivicCast viewer.
            try? await Task.sleep(for: .seconds(7.0))
            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration else { return }
            self.requestHUDU2WSTAStatus()

            // Field test: second-trip DHCP joined after the old retry window.
            // Let the current association settle before refreshing credentials.
            try? await Task.sleep(for: .seconds(7.0))
            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration, !self.hudU2WSTAConnected else { return }

            // One non-destructive credentials refresh only. Never send empty SSID here.
            self.hudU2WSTAStatus = "Still joining — refreshing credentials once…"
            self.bluetooth.enqueue(
                HudCommands.wifiSTAMode(ssid: cleanSSID, password: password, security: 2),
                label: "HUD/U2W live relay → one-shot Wi-Fi credential refresh for \(cleanSSID)"
            )
            try? await Task.sleep(for: .seconds(8.0))
            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration, !self.hudU2WSTAConnected else { return }
            self.requestHUDU2WSTAStatus()

            // v90.35.3.23: a real road test showed the stock HUD can remain in
            // status=4 / DHCP-search limbo for the entire Map Mode attempt even while
            // iPhone→U2W JPEG ingress is healthy. Give the final status response a
            // short chance to arrive, then perform exactly one full STA/viewer join
            // recreation. This mirrors the proven manual recovery sequence but is
            // bounded to one automatic attempt per Map Mode session.
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == mapModeAttemptGeneration, !self.hudU2WSTAConnected else { return }
            self.scheduleHUDU2WAutomaticJoinRecovery(
                reason: "STA still not linked after initial join + credential refresh",
                ssid: cleanSSID,
                password: password
            )
        }
    }

    private func scheduleHUDU2WAutomaticJoinRecovery(reason: String, ssid: String? = nil, password: String? = nil) {
        guard hudU2WLiveRelayActive, bluetooth.state == .connected else { return }
        guard hudU2WAutomaticJoinRecoveryCount == 0, hudU2WJoinRecoveryTask == nil else { return }

        let savedCredentials = HUDU2WAdapterWiFiCredentials.current()
        let cleanSSID = (ssid ?? savedCredentials.ssid).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = password ?? savedCredentials.password
        guard !cleanSSID.isEmpty, !cleanPassword.isEmpty else {
            logger.log("HUD/U2W STA", "AUTO JOIN RECOVERY skipped: saved STA credentials unavailable reason=\(reason)")
            return
        }

        hudU2WAutomaticJoinRecoveryCount = 1
        hudU2WJoinRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.hudU2WJoinRecoveryTask = nil }
            guard self.hudU2WLiveRelayActive, self.bluetooth.state == .connected else { return }

            self.hudU2WKivicKickTask?.cancel()
            self.hudU2WKivicKickTask = nil
            self.hudU2WKivicKickCount = 0
            self.hudU2WSTAConnected = false
            self.hudU2WSTAStatus = "HUD Wi-Fi join stalled — rebuilding join once…"
            self.logger.log(
                "HUD/U2W STA",
                "AUTO JOIN RECOVERY begin mode4→mode6→credentials reason=\(reason) ssid=\(cleanSSID)"
            )

            self.bluetooth.enqueue(
                HudCommands.kivicMode(4),
                label: "HUD/U2W auto join recovery → IOS_HUD_MODE(4)"
            )
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }

            self.bluetooth.enqueue(
                HudCommands.kivicMode(6),
                label: "HUD/U2W auto join recovery → IOS_KIVICCAST_STA_MODE(6)"
            )
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }

            self.bluetooth.enqueue(
                HudCommands.wifiSTAMode(ssid: cleanSSID, password: cleanPassword, security: 2),
                label: "HUD/U2W auto join recovery → Wi-Fi STA credentials for \(cleanSSID)"
            )
            self.hudU2WSTAStatus = "Rejoining \(cleanSSID)…"

            // Two bounded status probes cover association + DHCP without creating a
            // repeating mode-6/credential loop. Any positive/soft-positive status event
            // will call primeHUDU2WKivicViewer() and take over current-session validation.
            for checkpoint in 1...2 {
                try? await Task.sleep(for: .seconds(4.0))
                guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
                if self.hudU2WSTAConnected {
                    self.logger.log("HUD/U2W STA", "AUTO JOIN RECOVERY link-up observed checkpoint=\(checkpoint)")
                    return
                }
                self.logger.log("HUD/U2W STA", "AUTO JOIN RECOVERY status probe checkpoint=\(checkpoint)")
                self.requestHUDU2WSTAStatus()
            }
        }
    }

    /// Reconcile an automatic Map Mode session which has NEVER displayed a
    /// current-session MJPEG frame.  The steady-state monitor cannot handle
    /// this state because it intentionally starts only after a healthy viewer.
    /// We do not send mode packets while the adapter is unreachable or while
    /// startup/join/recovery tasks are active. A healthy stream incurs no extra
    /// work beyond a sleeping, one-shot control task.
    private func startHUDU2WPendingSessionMonitor() {
        hudU2WPendingSessionMonitorTask?.cancel()
        guard automaticMapModeEnabled else { return }
        let generation = hudU2WMapModeAttemptGeneration
        hudU2WPendingSessionMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation {
                    self.hudU2WPendingSessionMonitorTask = nil
                }
            }
            let startedAt = Date()
            var consecutiveReachableChecks = 0
            while !Task.isCancelled,
                  self.hudU2WMapModeAttemptGeneration == generation,
                  self.automaticMapModeEnabled,
                  self.hudU2WLiveRelayActive,
                  self.bluetooth.state == .connected {
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled,
                      self.hudU2WMapModeAttemptGeneration == generation,
                      self.hudU2WLiveRelayActive else { return }
                if self.hudU2WCurrentSessionWasReady { return }
                // Normal DHCP, viewer discovery and the existing one-shot
                // mode4->mode6 join are allowed to settle first.
                // primeHUDU2WKivicViewer retains its completed Task handle
                // until an explicit reset. Checking `hudU2WKivicKickTask == nil`
                // here would permanently suppress recovery for a never-ready
                // session after the first viewer probe finished. The 48-second
                // grace period already exceeds that bounded viewer probe.
                guard Date().timeIntervalSince(startedAt) >= 48,
                      self.hudU2WSTAStatusTask == nil,
                      self.hudU2WJoinRecoveryTask == nil,
                      self.hudU2WDisplayRecoveryTask == nil else { continue }
                let relay = await self.u2wHUDRelayStatus()
                guard !Task.isCancelled,
                      self.hudU2WMapModeAttemptGeneration == generation,
                      self.hudU2WLiveRelayActive else { return }
                if self.hudU2WCurrentSessionWasReady { return }
                guard self.automaticMapModeEnabled, self.bluetooth.state == .connected,
                      self.hudU2WDisplayRecoveryTask == nil else { continue }
                if relay.currentSessionReady && self.hudU2WFrameRelay.connected {
                    self.hudU2WCurrentSessionWasReady = true
                    self.hudU2WReadySessionID = relay.sessionID
                    self.hudU2WSTAStatus = "Connected — current HUD stream active"
                    self.logger.log("MAP AUTO", "NEVER_READY_MONITOR found ready current session=\(relay.sessionID); no mode restart")
                    self.startHUDU2WDisplayHealthMonitor()
                    return
                }
                // A reboot can leave 15331 closed until u2whud-start.cgi runs.
                // Only recognized, uncached control responses count as evidence.
                consecutiveReachableChecks = relay.sessionID == "—"
                    ? 0 : consecutiveReachableChecks + 1
                guard consecutiveReachableChecks >= 2 else { continue }
                consecutiveReachableChecks = 0
                if self.hudU2WDisplayRecoveryCount >= 2 {
                    self.logger.log("MAP AUTO", "NEVER_READY_MONITOR recovery budget exhausted; leaving stock navigation safely available")
                    return
                }
                self.logger.log(
                    "MAP AUTO",
                    "NEVER_READY_MONITOR adapter reachable, HUD current session not ready after \(Int(Date().timeIntervalSince(startedAt)))s; bounded viewer rejoin"
                )
                self.scheduleHUDU2WDisplayHealthRecovery(reason: "adapter returned but automatic Map Mode current session never became ready")
            }
        }
    }

    private func startHUDU2WDisplayHealthMonitor() {
        guard hudU2WLiveRelayActive, hudU2WCurrentSessionWasReady else { return }
        guard hudU2WDisplayHealthTask == nil || hudU2WDisplayHealthTask?.isCancelled == true else { return }
        hudU2WDisplayHealthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.hudU2WDisplayHealthTask = nil }
            var fallbackAnnounced = false
            var consecutiveViewerFailures = 0
            var inconclusiveStatusFailures = 0
            while !Task.isCancelled, self.hudU2WLiveRelayActive {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }

                // v24.28: readiness is no longer a permanent latch. The Oct-7
                // drive showed session_client_seen/session_live_frame_sent could
                // remain true after KivicCast had already closed the MJPEG socket.
                // Poll the current relay session and require a presently established
                // HUD socket. Two consecutive misses bound transient CGI/netstat
                // races without allowing a dead viewer to remain falsely READY.
                let relay = await self.u2wHUDRelayStatus()
                // A timed-out CGI request is *indeterminate*, not evidence
                // that the HUD actually disconnected. The Oct-30 startup
                // reverted to Freeride after two relay status timeouts.
                guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
                let statusUnavailable = relay.sessionID == "—"
                if statusUnavailable {
                    inconclusiveStatusFailures += 1
                    self.logger.log("MAP MODE HEALTH", "RELAY_STATUS_UNAVAILABLE count=\(inconclusiveStatusFailures); keep current Map Mode while probing")
                    consecutiveViewerFailures = 0
                    if inconclusiveStatusFailures < 5 { continue }
                    // Recheck the JPEG socket without toggling a healthy HUD.
                    self.hudU2WFrameRelay.ensureConnection(reason: "inconclusive HTTP status")
                    inconclusiveStatusFailures = 0
                    continue
                } else {
                    inconclusiveStatusFailures = 0
                }
                let sameSession = self.hudU2WReadySessionID == "—" || relay.sessionID == self.hudU2WReadySessionID
                let viewerHealthy = !statusUnavailable && sameSession && relay.currentSessionReady && self.hudU2WFrameRelay.connected
                if viewerHealthy {
                    consecutiveViewerFailures = 0
                } else {
                    consecutiveViewerFailures += 1
                    self.logger.log(
                        "MAP MODE HEALTH",
                        "HUD viewer unhealthy check=\(consecutiveViewerFailures)/3 expectedSession=\(self.hudU2WReadySessionID) observedSession=\(relay.sessionID) established=\(relay.established ? 1 : 0) client=\(relay.clientSeen ? 1 : 0) liveFrame=\(relay.liveFrameSent ? 1 : 0)"
                    )
                    if consecutiveViewerFailures >= 3 {
                        self.hudU2WCurrentSessionWasReady = false
                        self.hudU2WReadySessionID = "—"
                        self.hudU2WSTAStatus = "HUD map viewer disconnected — rebuilding once…"
                        self.scheduleHUDU2WDisplayHealthRecovery(
                            reason: "current HUD MJPEG viewer no longer established/session-ready"
                        )
                        return
                    }
                }

                let age = self.mainVideo.lastFrameAgeSeconds ?? .infinity
                let liveVideoStale = self.mainVideo.transportPhase == "FAILED_SAFE" || age > 5.0
                if liveVideoStale, !fallbackAnnounced {
                    fallbackAnnounced = true
                    self.hudU2WSTAStatus = "Map Mode active • live map recovering (fallback canvas)"
                    self.logger.log(
                        "MAP MODE HEALTH",
                        "MainVideo unavailable frameAge=\(age.isFinite ? String(format: "%.1f", age) : "none")s phase=\(self.mainVideo.transportPhase); KEEPING physical mode 6 + JPEG relay active and rendering fallback until live video recovers"
                    )
                } else if !liveVideoStale, fallbackAnnounced {
                    fallbackAnnounced = false
                    self.hudU2WSTAStatus = "Map Mode active • live map restored"
                    self.logger.log("MAP MODE HEALTH", "MainVideo recovered; physical mode 6 remained active and compositor returned to live map without a HUD mode restart")
                }
            }
        }
    }

    private func failSafeHUDU2WDisplayToStock(reason: String) {
        guard bluetooth.state == .connected else { return }
        bluetooth.enqueue(
            HudCommands.kivicMode(4),
            label: "HUD/U2W display health → fail-safe IOS_HUD_MODE(4)"
        )
        bluetooth.enqueue(
            HudCommands.fullScreen(true),
            label: "HUD/U2W display health → fail-safe full screen ON"
        )
        restoreDashboardOperatingMode(reason: "HUD/U2W display health fallback / \(reason)")
        logger.log(
            "HUD/U2W HEALTH",
            "Physical Map Mode fail-safe → stock dashboard reason=\(reason); MainVideo + iPhone JPEG relay intentionally kept alive"
        )
    }

    /// Retry a failed automatic HUD viewer rejoin once the adapter has had
    /// time to recover. The existing per-session two-attempt budget bounds
    /// this task; ordinary healthy sessions are never restarted here.
    private func retryAutomaticHUDViewerAfterFailure(reason: String) {
        guard automaticMapModeEnabled, hudU2WLiveRelayActive,
              hudU2WDisplayRecoveryCount < 2 else { return }
        let generation = hudU2WMapModeAttemptGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation,
                  self.automaticMapModeEnabled,
                  self.hudU2WLiveRelayActive,
                  self.bluetooth.state == .connected,
                  self.hudU2WDisplayRecoveryTask == nil,
                  !self.hudU2WCurrentSessionWasReady,
                  self.hudU2WDisplayRecoveryCount < 2 else { return }
            let probe = await self.u2wHUDRelayStatus()
            guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation,
                  self.automaticMapModeEnabled, self.hudU2WLiveRelayActive,
                  !self.hudU2WCurrentSessionWasReady else { return }
            guard probe.sessionID != "—" else {
                self.startHUDU2WPendingSessionMonitor()
                return
            }
            self.logger.log("HUD/U2W HEALTH", "AUTOMATIC_REJOIN_RETRY after transient failure reason=\(reason)")
            self.scheduleHUDU2WDisplayHealthRecovery(reason: "automatic retry: \(reason)")
        }
    }

    private func scheduleHUDU2WDisplayHealthRecovery(reason: String) {
        guard hudU2WLiveRelayActive, bluetooth.state == .connected else { return }
        guard hudU2WDisplayRecoveryTask == nil else { return }

        // Never leave a known-stale full-screen map on the windshield while the
        // app tries to recover. After two bounded automatic recoveries in one
        // Map Mode session, stay on stock Navigation/Freeride until the user
        // explicitly retries; do not create an endless mode/HTTP loop.
        if hudU2WDisplayRecoveryCount >= 2 {
            hudU2WSTAStatus = "HUD map viewer unavailable — staying on stock dashboard"
            failSafeHUDU2WDisplayToStock(reason: "automatic recovery budget exhausted / \(reason)")
            return
        }

        hudU2WDisplayRecoveryCount += 1
        let recoveryNumber = hudU2WDisplayRecoveryCount
        let generation = hudU2WMapModeAttemptGeneration
        hudU2WDisplayRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.hudU2WMapModeAttemptGeneration == generation { self.hudU2WDisplayRecoveryTask = nil } }
            guard self.hudU2WLiveRelayActive, self.bluetooth.state == .connected else { return }

            self.hudU2WCurrentSessionWasReady = false
            self.hudU2WReadySessionID = "—"
            self.hudU2WConsecutiveUnhealthySTAStatus = 0
            self.hudU2WSTAConnected = false
            self.hudU2WKivicKickTask?.cancel()
            self.hudU2WKivicKickTask = nil
            self.hudU2WKivicKickCount = 0
            // Disable the inner one-shot mode4→mode6 viewer bounce for this
            // recovery attempt. This outer routine already owns exactly one
            // controlled recreation and must remain bounded.
            self.hudU2WAutomaticViewerRecoveryCount = 1
            self.hudU2WSTAStatus = "HUD map link lost — stock dashboard active; rebuilding viewer…"
            self.failSafeHUDU2WDisplayToStock(reason: reason)

            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }

            // Start a fresh v8.15.1 session marker while reusing the existing
            // relay daemons. This makes client/live-frame readiness meaningful
            // again without restarting MainVideo or AppleCarPlay.
            do {
                let url = URL(string: "http://192.168.50.2/cgi-bin/u2whud-start.cgi")!
                var request = URLRequest(url: url)
                request.timeoutInterval = 3
                request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let (_, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation, self.hudU2WLiveRelayActive else { return }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                self.logger.log("HUD/U2W HEALTH", "viewer recovery #\(recoveryNumber) fresh relay session HTTP=\(code)")
                guard (200...299).contains(code) else {
                    self.hudU2WSTAStatus = "HUD viewer restart failed — retrying if adapter recovers"
                    self.retryAutomaticHUDViewerAfterFailure(reason: "relay HTTP \(code)")
                    return
                }
            } catch {
                guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation else { return }
                self.logger.log("HUD/U2W HEALTH", "viewer recovery #\(recoveryNumber) relay start failed: \(error.localizedDescription)")
                self.hudU2WSTAStatus = "HUD viewer restart unreachable — retrying if adapter recovers"
                self.retryAutomaticHUDViewerAfterFailure(reason: "relay start network failure")
                return
            }

            let sentBefore = self.hudU2WFrameRelay.sentFrameCount
            self.hudU2WFrameRelay.ensureConnection(reason: "viewer recovery after adapter return")
            self.mainVideo.repairTerminalTransportIfNeeded()
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation,
                      self.hudU2WLiveRelayActive, self.bluetooth.state == .connected else { return }
                if self.hudU2WFrameRelay.sentFrameCount > sentBefore { break }
            }
            guard self.hudU2WFrameRelay.sentFrameCount > sentBefore else {
                self.retryAutomaticHUDViewerAfterFailure(reason: "no fresh JPEG after adapter return")
                return
            }
            let savedCredentials = HUDU2WAdapterWiFiCredentials.current()
            let cleanSSID = savedCredentials.ssid
            let cleanPassword = savedCredentials.password
            guard !cleanSSID.isEmpty, !cleanPassword.isEmpty else {
                self.hudU2WSTAStatus = "Saved U2W Wi-Fi credentials unavailable — staying on stock dashboard"
                return
            }

            self.bluetooth.enqueue(
                HudCommands.kivicMode(6),
                label: "HUD/U2W health recovery #\(recoveryNumber) → IOS_KIVICCAST_STA_MODE(6)"
            )
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
            self.bluetooth.enqueue(
                HudCommands.wifiSTAMode(ssid: cleanSSID, password: cleanPassword, security: 2),
                label: "HUD/U2W health recovery #\(recoveryNumber) → STA credentials"
            )
            self.hudU2WSTAStatus = "Rejoining HUD map viewer…"

            // The normal STA callback will call primeHUDU2WKivicViewer(), which
            // sets hudU2WCurrentSessionWasReady only after the fresh session has
            // accepted a HUD client and sent a live frame.
            for checkpoint in 1...8 {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
                if !self.hudU2WCurrentSessionWasReady {
                    let probe = await self.u2wHUDRelayStatus()
                    guard !Task.isCancelled, self.hudU2WMapModeAttemptGeneration == generation,
                          self.hudU2WLiveRelayActive else { return }
                    if probe.currentSessionReady && self.hudU2WFrameRelay.connected {
                        self.hudU2WCurrentSessionWasReady = true
                        self.hudU2WReadySessionID = probe.sessionID
                        self.hudU2WSTAStatus = "Connected — current HUD stream active"
                        self.startHUDU2WDisplayHealthMonitor()
                    }
                }
                if self.hudU2WCurrentSessionWasReady {
                    self.logger.log("HUD/U2W HEALTH", "viewer recovery #\(recoveryNumber) succeeded checkpoint=\(checkpoint)")
                    self.hudU2WAutomaticViewerRecoveryCount = 0
                    return
                }
                self.requestHUDU2WSTAStatus()
            }

            self.failSafeHUDU2WDisplayToStock(reason: "viewer recovery #\(recoveryNumber) did not establish a fresh current session")
            self.hudU2WSTAStatus = "HUD map viewer did not recover — staying on stock dashboard"
            self.logger.log("HUD/U2W HEALTH", "viewer recovery #\(recoveryNumber) exhausted; stock dashboard retained")
            self.retryAutomaticHUDViewerAfterFailure(reason: "viewer not ready after rejoin")
        }
    }

    private func isUsableHUDSTAAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ".")
        guard parts.count == 4,
              parts.allSatisfy({ part in
                  guard let value = Int(part) else { return false }
                  return (0...255).contains(value)
              }) else {
            return false
        }
        return address != "0.0.0.0"
    }

    func retryHUDU2WKivicDisplay() {
        guard hudU2WLiveRelayActive else {
            hudU2WSTAStatus = "Start the live relay first"
            return
        }
        let now = Date()
        guard now.timeIntervalSince(hudU2WLastManualDisplayRetryAt) >= 10 else {
            hudU2WSTAStatus = "HUD display restart already in progress…"
            return
        }
        hudU2WLastManualDisplayRetryAt = now

        // A manual retry is a single controlled recreation of the same sequence that
        // produced the first successful physical image: mode 4 -> settle -> mode 6 ->
        // credentials -> wait. There are no repeated mode-6 "kicks" after link-up.
        hudU2WKivicKickTask?.cancel()
        hudU2WKivicKickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.hudU2WKivicKickCount = 0
            self.hudU2WSTAConnected = false
            self.hudU2WSTAStatus = "Restarting HUD viewer once…"
            self.bluetooth.enqueue(HudCommands.kivicMode(4), label: "HUD/U2W manual restart → IOS_HUD_MODE(4)")
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }

            self.hudU2WSTAStatus = "Rejoining HUD viewer…"
            self.bluetooth.enqueue(HudCommands.kivicMode(6), label: "HUD/U2W manual restart → IOS_KIVICCAST_STA_MODE(6)")
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
            self.bluetooth.enqueue(
                HudCommands.wifiSTAMode(
                    ssid: HUDU2WAdapterWiFiCredentials.current().ssid,
                    password: HUDU2WAdapterWiFiCredentials.current().password,
                    security: 2
                ),
                label: "HUD/U2W manual restart → Wi-Fi STA credentials"
            )
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
            self.requestHUDU2WSTAStatus()
        }
    }

    private static func recognizesHUDRelay(_ text: String) -> Bool {
        text.contains("U2W HUD Live Frame Relay") || text.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("u2whud_version=") }
    }

    private struct HUDU2WRelayStatus {
        let established: Bool
        let discoverySeen: Bool
        let clientSeen: Bool
        let liveFrameSent: Bool
        let sessionID: String
        let sessionScoped: Bool

        /// `hud_mjpeg_established` is a process-wide netstat observation and can
        /// remain true for a stale socket from the prior relay session. With
        /// v8.15.1 session fields present, success requires the *current* relay
        /// session to have accepted a HUD client and sent at least one live frame.
        var currentSessionReady: Bool {
            // v24.28: clientSeen/liveFrameSent are session-history latches. They
            // can remain YES after the physical HUD MJPEG socket has already
            // closed. Require the socket to be established *now* as well as the
            // current-session proof before declaring/retaining readiness.
            sessionScoped ? (established && clientSeen && liveFrameSent) : established
        }
    }

    private func primeHUDU2WKivicViewer(reason: String, force: Bool = false) {
        guard hudU2WLiveRelayActive, bluetooth.state == .connected else { return }
        if !force, hudU2WKivicKickCount > 0 { return }

        // v90.35.3.13.2: monitor the session-scoped v8.15.1 flags. A generic
        // ESTABLISHED socket can belong to the prior session and must not be used
        // as proof that the current HUD viewer actually attached.
        hudU2WKivicKickTask?.cancel()
        hudU2WKivicKickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.hudU2WKivicKickCount += 1
            self.hudU2WSTAStatus = "Wi-Fi connected — waiting for current HUD viewer…"
            self.logger.log("HUD/U2W STA", "link-up confirmed; monitoring current relay session reason=\(reason)")

            var lastRelay = HUDU2WRelayStatus(
                established: false,
                discoverySeen: false,
                clientSeen: false,
                liveFrameSent: false,
                sessionID: "—",
                sessionScoped: true
            )

            @MainActor
            func monitorCurrentSession(seconds: Int, phase: String) async -> Bool {
                for attempt in 1...seconds {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return false }
                    let relay = await self.u2wHUDRelayStatus()
                    lastRelay = relay
                    if relay.currentSessionReady {
                        self.hudU2WSTAStatus = "Connected — current HUD stream active"
                        self.hudU2WCurrentSessionWasReady = true
                        self.hudU2WReadySessionID = relay.sessionID
                        self.hudU2WConsecutiveUnhealthySTAStatus = 0
                        self.hudU2WLastSTAStatusAt = Date()
                        self.startHUDU2WDisplayHealthMonitor()
                        self.logger.log(
                            "HUD/U2W STA",
                            "CURRENT SESSION READY phase=\(phase) session=\(relay.sessionID) client=\(relay.clientSeen) liveFrame=\(relay.liveFrameSent) genericEstablished=\(relay.established)"
                        )
                        return true
                    }
                    if relay.clientSeen {
                        self.hudU2WSTAStatus = "HUD contacted current video server — waiting for first live frame…"
                    } else if relay.discoverySeen {
                        self.hudU2WSTAStatus = "Current HUD discovery received — waiting for video connection…"
                    } else {
                        self.hudU2WSTAStatus = "Wi-Fi connected — waiting for current HUD viewer… (\(attempt)/\(seconds))"
                    }
                }
                return false
            }

            if await monitorCurrentSession(seconds: 8, phase: "initial") { return }

            // The field test already proved that the STA association survives mode
            // 6 -> mode 4 and that mode-6-only restore works without re-sending Wi-Fi
            // credentials. Use exactly one automatic viewer recreation if the STA is
            // up but the current relay session never receives a HUD client/frame.
            if self.hudU2WAutomaticViewerRecoveryCount == 0,
               self.hudU2WSTAConnected || self.isUsableHUDSTAAddress(self.hudU2WSTAAddress) {
                self.hudU2WAutomaticViewerRecoveryCount = 1
                self.hudU2WSTAStatus = "HUD viewer did not attach — rebuilding viewer once…"
                self.logger.log(
                    "HUD/U2W STA",
                    "AUTO VIEWER RECOVERY mode4→mode6 only session=\(lastRelay.sessionID) discovery=\(lastRelay.discoverySeen) client=\(lastRelay.clientSeen) liveFrame=\(lastRelay.liveFrameSent) genericEstablished=\(lastRelay.established); preserving STA credentials"
                )
                self.bluetooth.enqueue(
                    HudCommands.kivicMode(4),
                    label: "HUD/U2W auto viewer recovery → IOS_HUD_MODE(4) preserve STA"
                )
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
                self.bluetooth.enqueue(
                    HudCommands.kivicMode(6),
                    label: "HUD/U2W auto viewer recovery → IOS_KIVICCAST_STA_MODE(6) no credentials"
                )
                if await monitorCurrentSession(seconds: 8, phase: "auto mode4→mode6") { return }
            }

            if lastRelay.clientSeen {
                self.hudU2WSTAStatus = "Current HUD client connected, but no live frame was confirmed — use Retry HUD display once"
            } else if lastRelay.discoverySeen {
                self.hudU2WSTAStatus = "Current HUD discovery reached U2W, but video client did not connect — use Retry HUD display once"
            } else {
                self.hudU2WSTAStatus = "Wi-Fi connected, but current session saw no HUD discovery/client — use Retry HUD display once"
            }
            self.logger.log(
                "HUD/U2W STA",
                "viewer monitor ended session=\(lastRelay.sessionID) discovery=\(lastRelay.discoverySeen) client=\(lastRelay.clientSeen) liveFrame=\(lastRelay.liveFrameSent) genericEstablished=\(lastRelay.established) autoRecovery=\(self.hudU2WAutomaticViewerRecoveryCount)"
            )
        }
    }

    private func u2wHUDRelayStatus() async -> HUDU2WRelayStatus {
        guard let url = URL(string: "http://192.168.50.2/cgi-bin/u2whud-status.cgi") else {
            return HUDU2WRelayStatus(established: false, discoverySeen: false, clientSeen: false, liveFrameSent: false, sessionID: "—", sessionScoped: true)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = String(data: data, encoding: .utf8), Self.recognizesHUDRelay(text) else {
                return HUDU2WRelayStatus(established: false, discoverySeen: false, clientSeen: false, liveFrameSent: false, sessionID: "—", sessionScoped: true)
            }
            func field(_ key: String) -> String? {
                text.split(whereSeparator: \.isNewline)
                    .first(where: { $0.hasPrefix("\(key)=") })
                    .map { String($0.dropFirst(key.count + 1)) }
            }
            let hasSessionFields = field("session_id") != nil
            let status = HUDU2WRelayStatus(
                established: field("hud_mjpeg_established") == "YES",
                discoverySeen: hasSessionFields
                    ? field("session_discovery_seen") == "YES"
                    : text.contains("discovery-packet-received"),
                clientSeen: hasSessionFields
                    ? field("session_client_seen") == "YES"
                    : (text.contains("hud-mjpeg-client-connected") || text.contains("hud_client_seen=YES")),
                liveFrameSent: hasSessionFields
                    ? field("session_live_frame_sent") == "YES"
                    : (text.contains("live-frame-sent") || text.contains("live_frame_sent=YES")),
                sessionID: field("session_id") ?? "legacy",
                sessionScoped: hasSessionFields
            )
            self.logger.log(
                "HUD/U2W STA",
                "relay status session=\(status.sessionID) mjpegEstablished=\(status.established) discoverySeen=\(status.discoverySeen) clientSeen=\(status.clientSeen) liveFrameSent=\(status.liveFrameSent) currentSessionReady=\(status.currentSessionReady)"
            )
            return status
        } catch {
            self.logger.log("HUD/U2W STA", "relay status query failed: \(error.localizedDescription)")
            return HUDU2WRelayStatus(established: false, discoverySeen: false, clientSeen: false, liveFrameSent: false, sessionID: "—", sessionScoped: true)
        }
    }

    private func startHUDU2WRelayFrameLoop() {
        hudU2WRelayFrameTask?.cancel()
        hudU2WRelayFrameTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var renderCount = 0
            while !Task.isCancelled, self.hudU2WLiveRelayActive {
                let snapshot = self.makeMapModeSnapshot(
                    useFrozenRouteWhenUnavailable: false,
                    allowDesignFallback: false
                )
                let freshLiveMapImage: UIImage? = {
                    let stopped = self.directELM.freshSpeedMph() == 0 && snapshot.speedMph == 0
                    let ttl = LiveMapRecoveryPolicy.displayLifetime(stopped: stopped, live: self.mainVideo.transportPhase == "LIVE" && self.mainVideo.connected)
                    guard let age = self.mainVideo.lastFrameAgeSeconds, age < ttl else { return nil }
                    return self.mainVideo.latestFrame
                }()
                if let frame = HudMapModeFrameRenderer.jpeg(
                    snapshot: snapshot,
                    settings: self.mapModeSettings,
                    sourceMapImage: freshLiveMapImage,
                    suppressCustomSpeedForNativeOBDProbe: false,
                    warningHiddenTarget: nil
                ) {
                    renderCount += 1
                    self.hudU2WFrameRelay.sendFrame(frame)
                    let targetFPS = HudMapModeSettings.supportedHUDFrameRates.max() ?? 15
                    let heartbeatEvery = max(1, targetFPS * 5)
                    if renderCount == 1 || renderCount % heartbeatEvery == 0 {
                        let etaShown = self.mapModeSettings.showETA && snapshot.hasLiveRoute &&
                            (!self.mapModeSettings.etaUsesLanePositionWhenNoLanes ||
                             !(self.mapModeSettings.showLaneGuidance && snapshot.laneGuidanceVisible && !snapshot.laneValues.isEmpty))
                        let etaPosition = self.mapModeSettings.designerCanvasPosition(
                            for: self.mapModeSettings.etaUsesLanePositionWhenNoLanes ? .lanes : .eta
                        )
                        self.logger.log("MAP ETA", "showETA=\(self.mapModeSettings.showETA ? 1 : 0) route=\(snapshot.hasLiveRoute ? 1 : 0) showAtLane=\(self.mapModeSettings.etaUsesLanePositionWhenNoLanes ? 1 : 0) laneCount=\(snapshot.laneValues.count) visible=\(etaShown ? 1 : 0) text={\(snapshot.etaText)} position=(\(Int(etaPosition.x)),\(Int(etaPosition.y))) explicitForeground=white")
                        self.logger.log(
                            "MAP RENDER HEARTBEAT",
                            "render=\(renderCount) targetFPS=\(targetFPS) speedSource=\(self.directELM.freshSpeedMph() != nil ? "OBD" : "GPS") actualFPS=\(String(format: "%.1f", self.hudU2WFrameRelay.actualFPS)) throughput=\(String(format: "%.1f", self.hudU2WFrameRelay.recentKilobytesPerSecond))KBps speed=\(snapshot.speedMph)mph limit=\(snapshot.speedLimitMph) route=\(snapshot.hasLiveRoute ? 1 : 0) lanesVisible=\(snapshot.laneGuidanceVisible ? 1 : 0) laneCount=\(snapshot.laneValues.count) etaShared=\(self.mapModeSettings.etaUsesLanePositionWhenNoLanes ? 1 : 0) musicVisible=\(self.mapModeSettings.showMusicOverlay && snapshot.musicPlaying ? 1 : 0) musicProgress=\(snapshot.musicElapsedMs)/\(snapshot.musicDurationMs) musicLayout=\(self.mapModeSettings.musicTwoLines ? 2 : 1) maneuver=\(snapshot.maneuver.rawValue) street={\(snapshot.turningStreet)} mapFrames=\(self.mainVideo.frameCount) jpeg=\(frame.count) ingressConnected=\(self.hudU2WFrameRelay.connected ? 1 : 0) sent=\(self.hudU2WFrameRelay.sentFrameCount) dropped=\(self.hudU2WFrameRelay.droppedFrameCount) reconnects=\(self.hudU2WFrameRelay.reconnectCount)"
                        )
                    }
                }
                let targetFPS = HudMapModeSettings.supportedHUDFrameRates.max() ?? 15
                let intervalMS = Int64(max(1, Int((1000.0 / Double(targetFPS)).rounded())))
                try? await Task.sleep(for: .milliseconds(intervalMS))
            }
        }
    }



    func setHUDU2WNativeOBDSpeedProbeEnabled(_ enabled: Bool) {
        hudU2WNativeOBDProbeEnabled = enabled
        if enabled {
            if hudU2WLiveRelayActive {
                startHUDU2WNativeOBDSpeedProbe()
            } else {
                hudU2WNativeOBDProbeStatus = "Armed — enable Map Mode to run 45 s probe"
                logger.log("OBD MAP PROBE", "Toggle ON while Map Mode inactive; v2 probe armed for next live relay")
            }
        } else {
            stopHUDU2WNativeOBDSpeedProbe(reason: "toggle off")
            hudU2WNativeOBDProbeStatus = "Off"
        }
    }

    func startHUDU2WNativeOBDSpeedProbe() {
        guard !hudOBDDeepProbeV3Active else {
            hudU2WNativeOBDProbeEnabled = false
            hudU2WNativeOBDProbeStatus = "Stop OBD deep probe v3 first"
            logger.log("OBD SPEED V2", "START blocked: v3 deep probe active")
            return
        }
        guard hudU2WLiveRelayActive else {
            hudU2WNativeOBDProbeStatus = hudU2WNativeOBDProbeEnabled ? "Armed — enable Map Mode to run probe" : "Enable Map Mode first"
            return
        }
        guard bluetooth.state == .connected else {
            hudU2WNativeOBDProbeStatus = "HUD BLE disconnected"
            return
        }
        guard !hudU2WNativeOBDProbeActive, !hudU2WNativeOBDProbePending else { return }

        hudU2WNativeOBDProbeTask?.cancel()
        hudU2WNativeOBDProbePending = !obd.connected
        if hudU2WNativeOBDProbePending {
            hudU2WNativeOBDProbeStatus = "Waiting for HUD-side OBD connection…"
            logger.log("OBD SPEED V2", "Probe requested while OBD not confirmed; requesting normal HUD-side OBD connect")
            obd.connect(force: true)
        }

        hudU2WNativeOBDProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.obd.connected {
                let deadline = Date().addingTimeInterval(20.0)
                while !Task.isCancelled,
                      self.hudU2WLiveRelayActive,
                      self.bluetooth.state == .connected,
                      !self.obd.connected,
                      Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                guard !Task.isCancelled else { return }
                guard self.hudU2WLiveRelayActive, self.bluetooth.state == .connected else {
                    self.hudU2WNativeOBDProbePending = false
                    self.hudU2WNativeOBDProbeStatus = "Probe cancelled — Map Mode/HUD disconnected"
                    self.hudU2WNativeOBDProbeTask = nil
                    return
                }
                guard self.obd.connected else {
                    self.hudU2WNativeOBDProbePending = false
                    self.hudU2WNativeOBDProbeEnabled = false
                    self.hudU2WNativeOBDProbeStatus = "OBD connection timed out"
                    self.logger.log("OBD SPEED V2", "ABORT: HUD-side OBD never confirmed connected")
                    self.hudU2WNativeOBDProbeTask = nil
                    return
                }
            }

            self.hudU2WNativeOBDProbePending = false
            self.hudU2WNativeOBDProbeActive = true
            let pid0D = self.obd.vehicleSpeedPIDSupportSummary
            self.hudU2WNativeOBDProbeStatus = "Running 45 s hidden item-10 trace — GPS display unchanged"
            self.bluetooth.beginOBDSpeedProbeForensics(
                duration: 46.0,
                label: "v2 hidden OBD_DRIVING_VELOCITY; \(pid0D)"
            )
            self.logger.log(
                "OBD SPEED V2",
                "BEGIN 45s non-disruptive probe supportedPIDs=\(self.obd.supportedPIDs.isEmpty ? "none" : self.obd.supportedPIDs) pid0D={\(pid0D)}; stock item 10 stays behind full-screen Map Mode; GPS JPEG speed remains visible"
            )

            for attempt in 1...15 {
                guard !Task.isCancelled,
                      self.hudU2WNativeOBDProbeActive,
                      self.hudU2WLiveRelayActive,
                      self.bluetooth.state == .connected else { break }
                self.bluetooth.enqueue(
                    HudCommands.obdCustomItem(position: 0, itemIndex: Int32(HudOBDItem.drivingVelocity.rawValue)),
                    label: "OBD speed v2 hidden item 10 refresh \(attempt)/15"
                )
                self.bluetooth.enqueue(HudCommands.keepAlive(), label: "OBD speed v2 KeepAlive \(attempt)/15")
                self.logger.log("OBD SPEED V2", "hidden item-10 refresh attempt=\(attempt)/15 gpsDisplay=preserved fullscreen=unchanged")
                try? await Task.sleep(for: .seconds(3))
            }

            guard !Task.isCancelled else { return }
            self.bluetooth.endOBDSpeedProbeForensics(reason: "45s v2 probe complete")
            self.hudU2WNativeOBDProbeActive = false
            self.hudU2WNativeOBDProbeEnabled = false
            self.hudU2WNativeOBDProbePending = false
            self.hudU2WNativeOBDProbeStatus = "Complete — inspect OBD PROBE SUMMARY / OBD SPEED V2 log"
            self.hudU2WNativeOBDProbeTask = nil
            self.logger.log("OBD SPEED V2", "COMPLETE; no display mode/fullScreen change was performed")
        }
    }

    func stopHUDU2WNativeOBDSpeedProbe(reason: String = "manual") {
        hudU2WNativeOBDProbeTask?.cancel()
        hudU2WNativeOBDProbeTask = nil
        hudU2WNativeOBDProbeActive = false
        hudU2WNativeOBDProbePending = false
        bluetooth.endOBDSpeedProbeForensics(reason: reason)
        hudU2WNativeOBDProbeStatus = hudU2WNativeOBDProbeEnabled ? "Armed — waiting for Map Mode" : "Off"
        logger.log("OBD SPEED V2", "END reason=\(reason); GPS JPEG speed/full-screen state unchanged")
    }

    func startHUDOBDDeepSpeedProbeV3() {
        guard !hudOBDDeepProbeV3Active else { return }
        guard hudU2WLiveRelayActive else {
            hudOBDDeepProbeV3Status = "Enable Map Mode first"
            return
        }
        guard bluetooth.state == .connected else {
            hudOBDDeepProbeV3Status = "HUD BLE disconnected"
            return
        }
        guard !hudU2WNativeOBDProbeActive, !hudU2WNativeOBDProbePending else {
            hudOBDDeepProbeV3Status = "Stop OBD probe v2 first"
            return
        }
        guard !hudOBDInternalProbeV4Active else {
            hudOBDDeepProbeV3Status = "Stop HUD-internal probe v4 first"
            return
        }

        hudOBDDeepProbeV3Task?.cancel()
        hudOBDDeepProbeV3Status = obd.connected
            ? "Starting 90 s deep probe…"
            : "Waiting for HUD-side OBD connection…"

        if !obd.connected {
            logger.log("OBD SPEED V3", "Probe requested while OBD not confirmed; requesting normal HUD-side OBD connect")
            obd.connect(force: true)
        }

        hudOBDDeepProbeV3Task = Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.obd.connected {
                let deadline = Date().addingTimeInterval(20.0)
                while !Task.isCancelled,
                      self.hudU2WLiveRelayActive,
                      self.bluetooth.state == .connected,
                      !self.obd.connected,
                      Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                guard !Task.isCancelled else { return }
                guard self.hudU2WLiveRelayActive, self.bluetooth.state == .connected else {
                    self.hudOBDDeepProbeV3Status = "Cancelled — Map Mode/HUD disconnected"
                    self.hudOBDDeepProbeV3Task = nil
                    return
                }
                guard self.obd.connected else {
                    self.hudOBDDeepProbeV3Status = "OBD connection timed out"
                    self.logger.log("OBD SPEED V3", "ABORT: HUD-side OBD never confirmed connected")
                    self.hudOBDDeepProbeV3Task = nil
                    return
                }
            }

            self.hudOBDDeepProbeV3Active = true
            let pid0D = self.obd.vehicleSpeedPIDSupportSummary
            self.hudOBDDeepProbeV3Status = "Running 90 s • deep HUD-RX/GPS correlation"
            self.bluetooth.beginOBDDeepSpeedProbe(
                duration: 95.0,
                label: "v3 regression + hidden item10 stimulation; \(pid0D)"
            )
            self.logger.log(
                "OBD SPEED V3",
                "ROAD BEGIN 90s supportedPIDs=\(self.obd.supportedPIDs.isEmpty ? "none" : self.obd.supportedPIDs) pid0D={\(pid0D)}; captures in memory, checks direct 41 0D/410D, u8/u16/u32/BCD, +/-2s lag, scale/offset regression; GPS Map Mode speed remains unchanged"
            )

            for attempt in 1...30 {
                guard !Task.isCancelled,
                      self.hudOBDDeepProbeV3Active,
                      self.hudU2WLiveRelayActive,
                      self.bluetooth.state == .connected else { break }

                // The stock item stays hidden behind full-screen Map Mode. Reasserting
                // it gives the HUD OBD subsystem repeated opportunities to publish any
                // associated phone-facing event without altering the custom JPEG speed.
                self.bluetooth.enqueue(
                    HudCommands.obdCustomItem(position: 0, itemIndex: Int32(HudOBDItem.drivingVelocity.rawValue)),
                    label: "OBD speed v3 hidden item 10 stimulus \(attempt)/30"
                )
                if attempt == 1 || attempt % 5 == 0 {
                    self.bluetooth.enqueue(HudCommands.keepAlive(), label: "OBD speed v3 KeepAlive \(attempt)/30")
                    self.logger.log(
                        "OBD SPEED V3",
                        "progress=\(attempt * 3)/90s hiddenItem10Stimulus=\(attempt)/30 mapMode=1 mainVideoFrames=\(self.mainVideo.frameCount)"
                    )
                }
                try? await Task.sleep(for: .seconds(3))
            }

            guard !Task.isCancelled else { return }
            self.bluetooth.endOBDDeepSpeedProbe(reason: "90s v3 road probe complete")
            self.hudOBDDeepProbeV3Active = false
            self.hudOBDDeepProbeV3Status = self.bluetooth.obdDeepSpeedProbeStatus
            self.hudOBDDeepProbeV3Task = nil
            self.logger.log(
                "OBD SPEED V3",
                "ROAD COMPLETE status={\(self.hudOBDDeepProbeV3Status)}; optional next step while parked: Request latest HUD OBD logs"
            )
        }
    }

    func stopHUDOBDDeepSpeedProbeV3(reason: String = "manual") {
        hudOBDDeepProbeV3Task?.cancel()
        hudOBDDeepProbeV3Task = nil
        if hudOBDDeepProbeV3Active || bluetooth.obdDeepSpeedProbeActive {
            bluetooth.endOBDDeepSpeedProbe(reason: reason)
        }
        hudOBDDeepProbeV3Active = false
        hudOBDDeepProbeV3Status = bluetooth.obdDeepSpeedProbeStatus
        logger.log("OBD SPEED V3", "END reason=\(reason) status={\(hudOBDDeepProbeV3Status)}")
    }

    func startHUDOBDInternalSpeedProbeV4() {
        guard !hudOBDInternalProbeV4Active else { return }
        guard hudU2WLiveRelayActive else {
            hudOBDInternalProbeV4Status = "Enable Map Mode first"
            return
        }
        guard bluetooth.state == .connected else {
            hudOBDInternalProbeV4Status = "HUD BLE disconnected"
            return
        }
        guard !hudU2WNativeOBDProbeActive, !hudU2WNativeOBDProbePending, !hudOBDDeepProbeV3Active else {
            hudOBDInternalProbeV4Status = "Stop OBD probe v2/v3 first"
            return
        }

        hudOBDInternalProbeV4Task?.cancel()
        hudOBDInternalProbeV4ReportURL = nil
        hudOBDInternalProbeV4Status = obd.connected
            ? "Starting 90 s HUD-internal road phase…"
            : "Waiting for HUD-side OBD connection…"

        if !obd.connected {
            logger.log("OBD INTERNAL V4", "Probe requested while OBD not confirmed; requesting normal HUD-side OBD connection")
            obd.connect(force: true)
        }

        hudOBDInternalProbeV4Task = Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.obd.connected {
                let deadline = Date().addingTimeInterval(20.0)
                while !Task.isCancelled,
                      self.hudU2WLiveRelayActive,
                      self.bluetooth.state == .connected,
                      !self.obd.connected,
                      Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                guard !Task.isCancelled else { return }
                guard self.hudU2WLiveRelayActive, self.bluetooth.state == .connected else {
                    self.hudOBDInternalProbeV4Status = "Cancelled — Map Mode/HUD disconnected"
                    self.hudOBDInternalProbeV4Task = nil
                    return
                }
                guard self.obd.connected else {
                    self.hudOBDInternalProbeV4Status = "OBD connection timed out"
                    self.logger.log("OBD INTERNAL V4", "ABORT: HUD-side OBD never confirmed connected")
                    self.hudOBDInternalProbeV4Task = nil
                    return
                }
            }

            self.hudOBDInternalProbeV4Active = true
            let started = Date()
            let pid0D = self.obd.vehicleSpeedPIDSupportSummary
            var minSpeed = self.speedEngine.currentSpeedMph
            var maxSpeed = self.speedEngine.currentSpeedMph
            var stimulusCount = 0
            self.hudOBDInternalProbeV4Status = "Running 90 s • HUD-native OBD path"
            self.logger.log(
                "OBD INTERNAL V4",
                "ROAD BEGIN supportedPIDs=\(self.obd.supportedPIDs.isEmpty ? "none" : self.obd.supportedPIDs) pid0D={\(pid0D)}; no second OBD connection; hidden stock OBD_DRIVING_VELOCITY will be stimulated every 5s; collect LOG_CATEGORY_OBD only after parking"
            )

            for attempt in 1...18 {
                guard !Task.isCancelled,
                      self.hudOBDInternalProbeV4Active,
                      self.hudU2WLiveRelayActive,
                      self.bluetooth.state == .connected else { break }

                let gps = self.speedEngine.currentSpeedMph
                minSpeed = min(minSpeed, gps)
                maxSpeed = max(maxSpeed, gps)
                stimulusCount += 1
                self.bluetooth.enqueue(
                    HudCommands.obdCustomItem(position: 0, itemIndex: Int32(HudOBDItem.drivingVelocity.rawValue)),
                    label: "OBD internal v4 hidden item 10 stimulus \(attempt)/18"
                )
                if attempt == 1 || attempt % 3 == 0 {
                    self.bluetooth.enqueue(HudCommands.keepAlive(), label: "OBD internal v4 KeepAlive \(attempt)/18")
                    self.logger.log(
                        "OBD INTERNAL V4",
                        "ROAD progress=\(attempt * 5)/90s gps=\(gps)mph range=\(minSpeed)-\(maxSpeed)mph item10Stimuli=\(stimulusCount) obdConnected=\(self.obd.connected ? 1 : 0) mainVideoFrames=\(self.mainVideo.frameCount) mainVideo={\(self.mainVideo.preflightSummary)}"
                    )
                }
                try? await Task.sleep(for: .seconds(5))
            }

            guard !Task.isCancelled else { return }
            self.hudOBDInternalProbeV4Active = false
            self.hudOBDInternalProbeV4Task = nil
            let ended = Date()
            let manifest = [
                "HUD OBD internal probe v4",
                "appVersion=v90.35.3.24.53",
                "started=\(started.ISO8601Format())",
                "ended=\(ended.ISO8601Format())",
                "durationSeconds=\(String(format: "%.1f", ended.timeIntervalSince(started)))",
                "pid0D=\(pid0D)",
                "supportedPIDs=\(self.obd.supportedPIDs.isEmpty ? "none" : self.obd.supportedPIDs)",
                "gpsRangeMph=\(minSpeed)-\(maxSpeed)",
                "hiddenItem10Stimuli=\(stimulusCount)",
                "mainVideoFramesAtEnd=\(self.mainVideo.frameCount)",
                "mainVideoPreflight=\(self.mainVideo.preflightSummary)",
                "nextStep=Park the vehicle, keep HUD powered, then tap Collect HUD OBD logs (parked). Share the resulting diagnostic ZIP, raw BLE capture if produced, this manifest, and the normal HUD log."
            ].joined(separator: "\n") + "\n"
            self.hudOBDInternalProbeV4ReportURL = self.saveHUDOBDInternalProbeV4Manifest(manifest, date: ended)
            self.hudOBDInternalProbeV4Status = "Road phase complete • park, then collect HUD OBD logs"
            self.logger.log(
                "OBD INTERNAL V4",
                "ROAD COMPLETE gpsRange=\(minSpeed)-\(maxSpeed)mph stimuli=\(stimulusCount) manifest=\(self.hudOBDInternalProbeV4ReportURL?.lastPathComponent ?? "save-failed"); PARKED COLLECTION REQUIRED"
            )
        }
    }

    func stopHUDOBDInternalSpeedProbeV4(reason: String = "manual") {
        hudOBDInternalProbeV4Task?.cancel()
        hudOBDInternalProbeV4Task = nil
        hudOBDInternalProbeV4Active = false
        hudOBDInternalProbeV4Status = "Stopped — \(reason)"
        logger.log("OBD INTERNAL V4", "ROAD END reason=\(reason)")
    }

    func collectHUDOBDInternalProbeV4Logs() {
        guard !hudOBDInternalProbeV4Active else {
            hudOBDInternalProbeV4Status = "Finish road phase before collecting logs"
            return
        }
        guard bluetooth.state == .connected else {
            hudOBDInternalProbeV4Status = "HUD BLE disconnected"
            return
        }
        guard !bluetooth.obdDiagnosticTransferActive else {
            hudOBDInternalProbeV4Status = "HUD OBD log transfer already active"
            return
        }
        // v90.35.3.24.9: collection is an explicit user action performed after
        // parking. GPS can remain falsely non-zero after the car stops, so it is
        // diagnostic context only and must never block the HUD's binary archive.
        hudOBDInternalProbeV4Status = "Collecting/reconstructing HUD diagnostic ZIP • keep parked/powered"
        logger.log(
            "OBD INTERNAL V4",
            "MANUAL COLLECT BEGIN LOG_CATEGORY_OBD maxLastFilesCount=5 gpsAdvisory=\(speedEngine.currentSpeedMph)mph; no GPS gate; v24.10 length/framing reconstruction retained; inspect returned archive for 010D/410D, ELM/AT traffic, internal speed values and OBD service traces"
        )
        bluetooth.requestOBDDiagnosticLogs(maxLastFilesCount: 5)
    }

    func collectOBDDriveDiagnosticBundle() {
        guard !hudOBDDriveBundleCollecting else { return }
        guard bluetooth.state == .connected else {
            logger.log("OBD FLIGHT", "COLLECT refused: HUD BLE disconnected")
            return
        }
        hudOBDDriveBundleTask?.cancel()
        _ = bluetooth.stopOBDDriveFlightRecorder(reason: "user parked collection")
        hudOBDDriveBundleCollecting = true
        logger.log("OBD FLIGHT", "PARKED COLLECT begin; requesting best-effort stock HUD diagnostic separately")
        bluetooth.requestOBDDiagnosticLogs(maxLastFilesCount: 5)
        hudOBDDriveBundleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(45.0)
            while !Task.isCancelled,
                  self.bluetooth.obdDiagnosticTransferActive,
                  Date() < deadline {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if self.bluetooth.obdDiagnosticTransferActive {
                self.logger.log("OBD FLIGHT", "stock HUD diagnostic timed out after 45s; saving raw transfer and bundling drive capture anyway")
                self.bluetooth.cancelOBDDiagnosticLogs()
            }
            _ = self.bluetooth.buildOBDDriveDiagnosticBundle(
                stockArchiveURL: self.bluetooth.obdDiagnosticLogURL,
                stockRawURL: self.bluetooth.obdDiagnosticRawCaptureURL
            )
            self.hudOBDDriveBundleCollecting = false
            self.hudOBDDriveBundleTask = nil
        }
    }

    private func saveHUDOBDInternalProbeV4Manifest(_ text: String, date: Date) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("HUD_OBD_InternalProbeV4_\(formatter.string(from: date)).txt")
        do {
            try text.data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            logger.log("OBD INTERNAL V4", "Manifest save failed error=\(error.localizedDescription)")
            return nil
        }
    }

    func runHUDMode4STAPersistenceTest() {
        guard hudU2WLiveRelayActive else {
            hudSTAPersistenceTestStatus = "Enable Map Mode first"
            return
        }
        guard bluetooth.state == .connected else {
            hudSTAPersistenceTestStatus = "HUD BLE disconnected"
            return
        }
        guard isUsableHUDSTAAddress(hudU2WSTAAddress) else {
            hudSTAPersistenceTestStatus = "Wait for a valid HUD STA IP before testing"
            return
        }

        hudSTAPersistenceTestTask?.cancel()
        hudSTAPersistenceTestExpectedAddress = hudU2WSTAAddress
        hudSTAPersistenceTestSawStatusEvent = false
        hudSTAPersistenceTestLastLinkUp = false
        hudSTAPersistenceTestLastAddress = ""
        hudSTAPersistenceTestActive = true
        hudSTAPersistenceTestStatus = "Switching HUD mode 6 → 4; relay infrastructure stays running…"
        logger.log(
            "HUD STA TEST",
            "BEGIN expectedIP=\(hudSTAPersistenceTestExpectedAddress) relayActive=1; sending mode4 only and preserving U2W/frame ingress"
        )

        // Keep U2W daemons and the iPhone frame-ingress loop running. Only switch
        // the HUD renderer to stock mode 4. This directly tests whether STA is a
        // renderer-independent association on this firmware.
        bluetooth.enqueue(HudCommands.kivicMode(4), label: "STA persistence test → IOS_HUD_MODE(4) only")
        restoreDashboardOperatingMode(reason: "mode 6→4 STA persistence test")

        hudSTAPersistenceTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var elapsed = 0.0
            for interval in [1.5, 1.5, 3.0] {
                let ns = UInt64(interval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                elapsed += interval
                guard !Task.isCancelled, self.hudSTAPersistenceTestActive else { return }
                self.bluetooth.enqueue(
                    HudCommands.wifiSTAStatusRequest(),
                    label: "STA persistence test → request status after mode4 @\(String(format: "%.1f", elapsed))s"
                )
                self.logger.log("HUD STA TEST", "requested WifiSTA status after mode4 checkpoint=\(String(format: "%.1f", elapsed))s")
            }

            try? await Task.sleep(for: .seconds(1.0))
            guard !Task.isCancelled, self.hudSTAPersistenceTestActive else { return }
            let expected = self.hudSTAPersistenceTestExpectedAddress
            if !self.hudSTAPersistenceTestSawStatusEvent {
                self.hudSTAPersistenceTestStatus = "Inconclusive: HUD emitted no STA status event in mode 4"
                self.logger.log("HUD STA TEST", "RESULT inconclusive no-status-event expectedIP=\(expected)")
            } else if self.hudSTAPersistenceTestLastLinkUp {
                let same = self.hudSTAPersistenceTestLastAddress == expected
                self.hudSTAPersistenceTestStatus = same
                    ? "PASS candidate: STA survived mode 4 at same IP \(expected)"
                    : "STA remained up, but IP changed to \(self.hudSTAPersistenceTestLastAddress)"
                self.logger.log(
                    "HUD STA TEST",
                    "RESULT sta-survived linkUp=1 expectedIP=\(expected) observedIP=\(self.hudSTAPersistenceTestLastAddress) sameIP=\(same ? 1 : 0)"
                )
            } else {
                self.hudSTAPersistenceTestStatus = "FAIL candidate: HUD reported STA disconnected in mode 4"
                self.logger.log("HUD STA TEST", "RESULT sta-dropped linkUp=0 expectedIP=\(expected)")
            }
            self.hudSTAPersistenceTestActive = false
            self.hudSTAPersistenceTestTask = nil
        }
    }

    func restoreHUDMode6AfterSTAPersistenceTest() {
        guard hudU2WLiveRelayActive, bluetooth.state == .connected else {
            hudSTAPersistenceTestStatus = "Enable Map Mode relay first"
            return
        }
        hudSTAPersistenceTestTask?.cancel()
        hudSTAPersistenceTestTask = nil
        hudSTAPersistenceTestActive = false
        hudU2WKivicKickTask?.cancel()
        hudU2WKivicKickCount = 0
        hudSTAPersistenceTestStatus = "Sending mode 6 only — no Wi-Fi credentials…"
        logger.log("HUD STA TEST", "MODE6-ONLY restore requested; intentionally not sending WifiSTAMode credentials")
        bluetooth.enqueue(HudCommands.kivicMode(6), label: "STA persistence test → mode6-only restore (no credentials)")

        hudSTAPersistenceTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for attempt in 1...6 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, self.hudU2WLiveRelayActive else { return }
                let relay = await self.u2wHUDRelayStatus()
                if relay.currentSessionReady {
                    self.hudSTAPersistenceTestStatus = "Mode 6-only restore succeeded — current HUD stream active in \(attempt)s"
                    self.logger.log("HUD STA TEST", "MODE6-ONLY RESULT success seconds=\(attempt) session=\(relay.sessionID)")
                    self.hudSTAPersistenceTestTask = nil
                    return
                }
            }
            self.hudSTAPersistenceTestStatus = "Mode 6-only restore did not stream within 6s; use Retry HUD display or Disable/Enable"
            self.logger.log("HUD STA TEST", "MODE6-ONLY RESULT no-stream-within-6s")
            self.hudSTAPersistenceTestTask = nil
        }
    }

    func requestHUDU2WSTAStatus() {
        guard bluetooth.state == .connected else {
            hudU2WSTAStatus = "HUD BLE disconnected"
            return
        }
        bluetooth.enqueue(HudCommands.wifiSTAStatusRequest(), label: "HUD/U2W live relay → request STA status")
        logger.log("HUD/U2W STA", "Requested stock WifiSTAStatusEventPacket")
    }

    func stopHUDU2WSTAHomeProbe() {
        hudU2WMapModeAttemptGeneration &+= 1
        endMapModeDirectOBDOwnership(reason: "physical Map Mode disabled")
        hudU2WSTAStatusTask?.cancel()
        hudU2WSTAStatusTask = nil
        hudU2WJoinRecoveryTask?.cancel()
        hudU2WJoinRecoveryTask = nil
        hudU2WDisplayHealthTask?.cancel()
        hudU2WDisplayHealthTask = nil
        hudU2WPendingSessionMonitorTask?.cancel()
        hudU2WPendingSessionMonitorTask = nil
        hudU2WDisplayRecoveryTask?.cancel()
        hudU2WDisplayRecoveryTask = nil
        hudU2WCurrentSessionWasReady = false
        hudU2WReadySessionID = "—"
        hudU2WConsecutiveUnhealthySTAStatus = 0
        hudU2WLastSTAStatusAt = .distantPast
        hudU2WDisplayRecoveryCount = 0
        hudSTAPersistenceTestTask?.cancel()
        hudSTAPersistenceTestTask = nil
        hudSTAPersistenceTestActive = false
        hudU2WNativeOBDProbeTask?.cancel()
        hudU2WNativeOBDProbeTask = nil
        hudU2WNativeOBDProbeActive = false
        hudU2WNativeOBDProbePending = false
        bluetooth.endOBDSpeedProbeForensics(reason: "Map Mode disabled")
        hudU2WNativeOBDProbeStatus = hudU2WNativeOBDProbeEnabled
            ? "Armed — enable Map Mode to start item 10"
            : "Off"
        if hudOBDDeepProbeV3Active || bluetooth.obdDeepSpeedProbeActive {
            stopHUDOBDDeepSpeedProbeV3(reason: "Map Mode disabled")
        }
        if hudOBDInternalProbeV4Active {
            stopHUDOBDInternalSpeedProbeV4(reason: "Map Mode disabled")
        }
        hudU2WRelayFrameTask?.cancel()
        hudU2WRelayFrameTask = nil
        hudU2WKivicKickTask?.cancel()
        hudU2WKivicKickTask = nil
        hudU2WKivicKickCount = 0
        hudU2WAutomaticViewerRecoveryCount = 0
        hudU2WAutomaticJoinRecoveryCount = 0
        hudU2WSTAResetInProgress = false
        hudU2WIgnoreEmptyStatusUntil = .distantPast
        hudU2WFrameRelay.stop(reason: "relay stopped")
        // v24.32: Map Mode enable/disable is the sole MainVideo ownership gate.
        // Disabling Map Mode always returns to zero live-video workload.
        mainVideo.stop(reason: "live U2W Map Mode disabled — Map Mode owns MainVideo")
        hudU2WLiveRelayActive = false
        updateMapModeIdleTimerPolicy(reason: "Map Mode disabled")
        hudU2WSTAConnected = false
        hudU2WSTAAddress = ""
        hudU2WSTAReason = ""
        hudU2WSTAStatus = "Stopping…"

        if bluetooth.state == .connected {
            // Do not erase the saved STA credentials on every stop. Field logs showed
            // the asynchronous "Empty network" response from that clear command could
            // bleed into the next start and poison rapid retry attempts. Mode 4 is
            // sufficient to leave KivicCast; the next start can reuse/overwrite the
            // credentials normally.
            bluetooth.enqueue(HudCommands.kivicMode(4), label: "HUD/U2W live relay → restore IOS_HUD_MODE(4) (preserve STA credentials)")
            // The probe keeps OBD_DRIVING_VELOCITY hidden while Map Mode remains
            // active so a second probe can run without tearing down OBD. Once Map
            // Mode itself exits, clear that diagnostic slot before restoring the
            // normal dashboard; any resulting OBD disconnect is self-healed below.
            bluetooth.enqueue(
                HudCommands.obdCustomItem(position: 0, itemIndex: Int32(HudOBDItem.none.rawValue)),
                label: "HUD/U2W Map Mode exit → clear diagnostic OBD custom item"
            )
            bluetooth.enqueue(HudCommands.fullScreen(true), label: "HUD/U2W Map Mode exit → full screen ON")
            restoreDashboardOperatingMode(reason: "HUD/U2W live relay stopped")

        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let url = URL(string: "http://192.168.50.2/cgi-bin/u2whud-stop.cgi") {
                var request = URLRequest(url: url)
                request.timeoutInterval = 3
                _ = try? await URLSession.shared.data(for: request)
            }
            self.hudU2WSTAStatus = "Stopped — normal HUD mode restored"
            self.logger.log("HUD/U2W STA", "live relay stopped; mode 4 restore requested")
        }
    }

    // MARK: - Navigation presentation / lane guidance

    var laneGuidanceThresholdMeters: Int {
        Int((settings.laneGuidanceDistanceMiles * 1609.344).rounded())
    }

    func receiveLiveLaneGuidance(_ state: RouteGuidanceAdapterClient.LiveLaneGuidanceState?) {
        guard let state else {
            guard liveLaneSessionActive else { return }
            logger.log("CARPLAY LANE", "Live Route Guidance ended; clearing live lane state")
            liveLaneSessionActive = false
            liveLaneCacheByManeuver.removeAll()
            liveLaneCurrentManeuverIndex = nil
            liveLaneSource = nil
            liveLaneLastRouteState = nil
            activeLiveLaneGuidanceIndex = nil
            activeLiveLaneEventIndex = nil
            if activeLaneIsLive {
                clearLaneGuidancePolicy(reason: "live Route Guidance inactive")
            }
            return
        }

        liveLaneSessionActive = true

        if liveLaneSource != state.source {
            if let previous = liveLaneSource {
                logger.log("CARPLAY LANE", "Source changed \(previous) → \(state.source); dropping old live lane state")
            }
            liveLaneCacheByManeuver.removeAll()
            liveLaneCurrentManeuverIndex = nil
            activeLiveLaneGuidanceIndex = nil
            activeLiveLaneEventIndex = nil
            if activeLaneIsLive {
                clearLaneGuidancePolicy(reason: "CarPlay source changed")
            }
            liveLaneSource = state.source
        }

        let enteredReroute = state.routeState == 5 && liveLaneLastRouteState != 5
        if enteredReroute {
            liveLaneCacheByManeuver.removeAll()
            liveLaneCurrentManeuverIndex = nil
            activeLiveLaneGuidanceIndex = nil
            activeLiveLaneEventIndex = nil
            if activeLaneIsLive {
                clearLaneGuidancePolicy(reason: "CarPlay reroute started")
            }
            logger.log("CARPLAY LANE", "Reroute state 5 entered; old lane state cleared")
        }
        liveLaneLastRouteState = state.routeState

        // Google Maps can transiently move the exported maneuver cursor backward
        // while its route table stabilizes. v90.34.6 treated every backward move
        // as a new route and repeatedly deleted valid lane data. Cursor movement
        // is now diagnostic only; explicit source/reroute/session evidence owns
        // lane-session resets.
        if let currentIndex = state.currentManeuverIndex,
           liveLaneCurrentManeuverIndex != currentIndex {
            let previous = liveLaneCurrentManeuverIndex.map(String.init) ?? "nil"
            liveLaneCurrentManeuverIndex = currentIndex
            logger.log(
                "CARPLAY LANE CURSOR",
                "current maneuver \(previous) → \(currentIndex) routeSeq=\(state.routeSequence) distance=\(state.distanceToManeuverMeters)m (no cache reset on cursor wobble)"
            )
        }


        if state.schemaVersion >= 2 {
            receiveResolvedV88LaneGuidance(state)
        } else {
            receiveLegacyV87LaneGuidance(state)
        }
    }

    /// U2W v8.8 resolves the protocol correctly on the adapter:
    /// 0x5204 TLV1 is a composedGuidanceEventIndex and 0x5201 InfoType 16
    /// selects the active event from that cache. The iPhone therefore consumes
    /// the already-resolved current lane event instead of guessing a mapping to
    /// the independently moving route-maneuver cursor.
    private func receiveResolvedV88LaneGuidance(_ state: RouteGuidanceAdapterClient.LiveLaneGuidanceState) {
        // The physical Google Maps capture establishes two distinct concepts:
        //   * 0x5204 events may be pre-cached well before they are needed.
        //   * 0x5201 InfoType 16 selects an event, while InfoType 18 says whether
        //     CarPlay is actively presenting that event right now.
        // A selector value of 0 is both a valid event id and the value observed
        // when Google Maps hides lane guidance. Therefore laneGuidanceShowing is
        // the activation edge; Persistent/Near-turn policy may keep an already
        // activated event after that flag falls, but a hidden selector must never
        // replace the latched event with cached event 0.
        let currentIndex = state.currentManeuverIndex

        if state.routeState == 0 {
            if activeLaneIsLive {
                clearLaneGuidancePolicy(reason: "v8.8 route ended")
            }
            return
        }

        if state.laneGuidanceShowing {
            guard let currentIndex else {
                logger.log(
                    "CARPLAY LANE RESOLVE",
                    "showing=1 but current route maneuver is unresolved routeSeq=\(state.routeSequence); waiting before latching lanes"
                )
                return
            }
            guard let selectedIndex = state.laneGuidanceIndex else {
                logger.log(
                    "CARPLAY LANE RESOLVE",
                    "showing=1 but v8.8 selector missing routeSeq=\(state.routeSequence) current=\(String(currentIndex))"
                )
                if activeLaneIsLive,
                   let activeManeuver = activeLiveLaneManeuverIndex,
                   activeManeuver != currentIndex {
                    clearLaneGuidancePolicy(reason: "new maneuver has no resolved v8.8 selector")
                }
                return
            }

            guard !state.lanes.isEmpty,
                  let laneSequence = state.laneSequence else {
                // The selector can precede its matching pre-cached 0x5204 packet.
                // Never substitute another cached event. If the route cursor has
                // already advanced, remove the old maneuver's lanes while waiting.
                if activeLaneIsLive,
                   let activeManeuver = activeLiveLaneManeuverIndex,
                   activeManeuver != currentIndex {
                    clearLaneGuidancePolicy(reason: "v8.8 selected event not resolved for new maneuver")
                }
                logger.log(
                    "CARPLAY LANE RESOLVE",
                    "showing=1 selector=\(selectedIndex) unresolved routeSeq=\(state.routeSequence) current=\(String(currentIndex))"
                )
                return
            }

            let eventIndex = state.laneGuidanceEventIndex ?? selectedIndex
            if eventIndex != selectedIndex {
                logger.log(
                    "CARPLAY LANE RESOLVE",
                    "selector/event mismatch selector=\(selectedIndex) event=\(eventIndex); accepting exporter-resolved event"
                )
            }

            let context = "Live U2W v8.8 \(state.source) guidance=\(selectedIndex) event=\(eventIndex) laneSeq=\(laneSequence)"
            let changed = !activeLaneIsLive ||
                activeLiveLaneGuidanceIndex != selectedIndex ||
                activeLiveLaneEventIndex != eventIndex ||
                activeLiveLaneManeuverIndex != currentIndex ||
                activeLaneGuidance != state.lanes

            activeLiveLaneGuidanceIndex = selectedIndex
            activeLiveLaneEventIndex = eventIndex
            activeLiveLaneManeuverIndex = currentIndex

            if changed {
                setLaneGuidanceForCurrentManeuver(
                    state.lanes,
                    distanceMeters: state.distanceToManeuverMeters,
                    context: context,
                    isLive: true
                )
                // setLaneGuidanceForCurrentManeuver intentionally preserves the
                // live maneuver binding populated above.
                activeLiveLaneManeuverIndex = currentIndex
                logger.log(
                    "CARPLAY LANE ACTIVATE",
                    "v8.8 selector=\(selectedIndex) event=\(eventIndex) maneuver=\(String(currentIndex)) laneSeq=\(laneSequence) distance=\(state.distanceToManeuverMeters)m policy=\(settings.laneGuidanceMode.title) showingFlag=1 values=[\(state.lanes.map { String($0.wireValue) }.joined(separator: ","))]"
                )
            } else {
                updateActiveLaneDistanceMeters(state.distanceToManeuverMeters, context: context)
            }
            return
        }

        // CarPlay hid its stock lane layer. For custom Persistent/Near-turn
        // behavior, retain the last event only while we are still on the same
        // route maneuver. This is what makes Persistent actually persist without
        // allowing Google Maps' hidden selector=0 to overwrite the active event.
        if activeLaneIsLive {
            if let activeManeuver = activeLiveLaneManeuverIndex,
               let currentIndex,
               activeManeuver != currentIndex {
                logger.log(
                    "CARPLAY LANE LIFETIME",
                    "maneuver advanced \(activeManeuver) → \(currentIndex) while showing=0; clearing latched event guidance=\(activeLiveLaneGuidanceIndex.map(String.init) ?? "nil")"
                )
                clearLaneGuidancePolicy(reason: "live lane maneuver completed")
            } else {
                updateActiveLaneDistanceMeters(
                    state.distanceToManeuverMeters,
                    context: activeLaneContext
                )
                logger.log(
                    "CARPLAY LANE LATCH",
                    "showing=0 selector=\(state.laneGuidanceIndex.map(String.init) ?? "nil") ignored; keeping event=\(activeLiveLaneEventIndex.map(String.init) ?? "nil") maneuver=\(activeLiveLaneManeuverIndex.map(String.init) ?? "nil") policy=\(settings.laneGuidanceMode.title)"
                )
            }
        }
    }

    /// Backward-compatible fallback for U2W v8.7. That exporter incorrectly
    /// labeled the 0x5204 composed event id as maneuverIndex and retained only
    /// the last event of a burst, so complete live lane behavior is impossible
    /// with v8.7. Keep the old best-effort mapping without allowing transient
    /// backward cursor movement to wipe the cache.
    private func receiveLegacyV87LaneGuidance(_ state: RouteGuidanceAdapterClient.LiveLaneGuidanceState) {
        if !loggedLegacyV87LaneSchema {
            loggedLegacyV87LaneSchema = true
            logger.log("CARPLAY LANE", "U2W v8.7 lane schema detected; best-effort only — install v8.8 for active-event resolution")
        }

        if !state.lanes.isEmpty,
           let laneSequence = state.laneSequence,
           let laneIndex = state.laneManeuverIndex ?? state.currentManeuverIndex {
            let entry = LiveLaneCacheEntry(
                laneSequence: laneSequence,
                lanes: state.lanes,
                rawSummary: state.rawSummary
            )
            if liveLaneCacheByManeuver[laneIndex] != entry {
                liveLaneCacheByManeuver[laneIndex] = entry
                logger.log(
                    "CARPLAY LANE CACHE",
                    "legacy-v8.7 routeSeq=\(state.routeSequence) laneSeq=\(laneSequence) legacyIndex=\(laneIndex) values=[\(state.lanes.map { String($0.wireValue) }.joined(separator: ","))]"
                )
            }
        }

        guard let currentIndex = state.currentManeuverIndex,
              let cached = liveLaneCacheByManeuver[currentIndex] else { return }

        let context = "Legacy U2W v8.7 \(state.source) index=\(currentIndex) laneSeq=\(cached.laneSequence)"
        if !activeLaneIsLive || activeLiveLaneManeuverIndex != currentIndex || activeLaneGuidance != cached.lanes {
            activeLiveLaneManeuverIndex = currentIndex
            setLaneGuidanceForCurrentManeuver(
                cached.lanes,
                distanceMeters: state.distanceToManeuverMeters,
                context: context,
                isLive: true
            )
        } else {
            updateActiveLaneDistanceMeters(state.distanceToManeuverMeters, context: context)
        }
    }

    private func reassertLiveLaneAfterManeuverDelivery(maneuverIndex: Int?) {
        guard bluetooth.state == .connected else { return }

        postManeuverLaneClearTask?.cancel()
        postManeuverLaneClearTask = nil

        if activeLaneIsLive,
           shouldDisplayActiveLanes(),
           let activeManeuver = activeLiveLaneManeuverIndex,
           let maneuverIndex,
           activeManeuver == maneuverIndex {
            // The stock firmware can clear the lane layer when the maneuver packet
            // redraws. Re-send lanes immediately after delivery of the maneuver
            // that owns the active event.
            sendActiveLaneGuidance(label: "Lane policy → post-maneuver reassert")
            logger.log(
                "CARPLAY LANE REASSERT",
                "after maneuver delivery index=\(maneuverIndex) guidance=\(activeLiveLaneGuidanceIndex.map(String.init) ?? "nil")"
            )
            return
        }

        // v90.35.3.23: the inverse case needs an explicit post-maneuver clear.
        // Field evidence showed that the new maneuver packet can redraw the HUD's
        // previously cached lane layer even though app state was already empty.
        // Clear once in the same BLE queue and once more after the stock renderer
        // settles. The generation guard prevents the delayed clear from deleting
        // any new lane event that arrives during that short window.
        let generation = lanePresentationGeneration
        bluetooth.enqueue(HudCommands.clearLaneGuidance(), label: "Lane policy → post-maneuver clear")
        logger.log(
            "CARPLAY LANE CLEAR",
            "after maneuver delivery index=\(maneuverIndex.map(String.init) ?? "nil") no owning live lanes; clear generation=\(generation)"
        )

        postManeuverLaneClearTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled,
                  self.bluetooth.state == .connected,
                  self.navigation.navigationActive,
                  self.lanePresentationGeneration == generation else { return }

            let newManeuverOwnsLanes =
                self.activeLaneIsLive &&
                self.shouldDisplayActiveLanes() &&
                self.activeLiveLaneManeuverIndex == maneuverIndex
            guard !newManeuverOwnsLanes else { return }

            self.bluetooth.enqueue(
                HudCommands.clearLaneGuidance(),
                label: "Lane policy → post-maneuver settle clear"
            )
            self.logger.log(
                "CARPLAY LANE CLEAR",
                "settle clear index=\(maneuverIndex.map(String.init) ?? "nil") generation=\(generation)"
            )
        }
    }

    private func updateActiveLaneDistanceMeters(_ distanceMeters: Int, context: String) {
        let wasVisible = shouldDisplayActiveLanes()
        activeLaneDistanceMeters = max(0, distanceMeters)
        activeLaneContext = context
        let isVisible = shouldDisplayActiveLanes()
        if wasVisible != isVisible {
            logger.log(
                "HUD LANE POLICY",
                "distance gate crossed distance=\(activeLaneDistanceMeters)m threshold=\(laneGuidanceThresholdMeters)m visible=\(isVisible)"
            )
            reevaluateActiveLaneGuidance(reason: "live distance threshold crossed")
        }
    }

    func applyNavigationPresentationSettings() {
        navigation.showCurrentStreet = settings.navigationShowCurrentStreet
        navigation.showCurrentTurnText = settings.navigationShowCurrentTurnText
        logger.log(
            "NAV PRESENTATION",
            "currentStreet=\(settings.navigationShowCurrentStreet ? "ON" : "OFF") " +
            "turnText=\(settings.navigationShowCurrentTurnText ? "ON" : "OFF") lanes=\(settings.laneGuidanceMode.title) " +
            "threshold=\(String(format: "%.1f", settings.laneGuidanceDistanceMiles))mi placement=\(settings.lanePlacementMode.title)"
        )

        // Re-send the currently visible maneuver so the current-street toggle is
        // immediately observable during parked replay and normal navigation.
        if bluetooth.state == .connected, navigation.navigationActive {
            navigation.sendCurrent(owner: navigation.feedOwner)
        }
        reevaluateActiveLaneGuidance(reason: "settings changed")
    }

    private func shouldDisplayActiveLanes() -> Bool {
        guard !activeLaneGuidance.isEmpty else { return false }
        switch settings.laneGuidanceMode {
        case .off:
            return false
        case .persistent:
            return true
        case .nearTurn:
            return activeLaneDistanceMeters <= laneGuidanceThresholdMeters
        }
    }

    private func reevaluateActiveLaneGuidance(reason: String) {
        laneGuidanceRefreshTask?.cancel()
        laneGuidanceRefreshTask = nil

        guard bluetooth.state == .connected else { return }
        guard shouldDisplayActiveLanes() else {
            bluetooth.enqueue(HudCommands.clearLaneGuidance(), label: "Lane policy → clear (\(reason))")
            restoreNormalNavigationAfterLaneProbeIfNeeded(reason: "lane hidden: \(reason)")
            logger.log(
                "HUD LANE POLICY",
                "hidden reason=\(reason) mode=\(settings.laneGuidanceMode.title) distance=\(activeLaneDistanceMeters)m threshold=\(laneGuidanceThresholdMeters)m placement=\(settings.lanePlacementMode.title)"
            )
            return
        }

        if settings.lanePlacementMode == .centerNative {
            restoreNormalNavigationAfterLaneProbeIfNeeded(reason: "center-native selected")
        } else {
            activateRightLaneWidgetProbeIfNeeded(reason: reason)
        }

        sendActiveLaneGuidance(label: "Lane policy → show (\(reason))")
        laneGuidanceRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: self.laneGuidanceRefreshInterval)
                guard !Task.isCancelled,
                      self.bluetooth.state == .connected,
                      self.navigation.navigationActive,
                      self.shouldDisplayActiveLanes() else { break }
                self.sendActiveLaneGuidance(label: "Lane policy → persistence refresh")
            }
        }
    }

    private func activateRightLaneWidgetProbeIfNeeded(reason: String) {
        guard navigation.navigationActive,
              let rightWidget = settings.lanePlacementMode.rightWidgetName else { return }

        // v90.34.10.1 latched only a Boolean. If the user changed from the
        // Navigation probe to NaviMini while lanes were already visible, the
        // guard returned early and the HUD never received the new right-widget
        // dashboard packet. Track the active candidate so a placement change
        // reconfigures the right side immediately during parked replay.
        let reconfiguring = laneRightSideProbeActive && laneRightSideProbeWidget != rightWidget
        if laneRightSideProbeActive && !reconfiguring { return }

        laneRightSideProbeActive = true
        laneRightSideProbeWidget = rightWidget
        // Static firmware inspection shows setLaneInstructions() fans the same
        // lane list to center/left/right widgets. Keep the proven center
        // Navigation widget in place for a safe road test, while temporarily
        // replacing the normal right-side ETA with the selected candidate. If
        // that candidate implements lanes, we should see a second/right-side
        // response. The center gray lane box may still appear during this probe
        // because the stock command cannot address one widget independently.
        bluetooth.enqueue(
            HudCommands.dashboard(
                left: obd.navigationLeft.rawValue,
                center: "Navigation",
                right: rightWidget,
                navigationLayout: true
            ),
            label: "Lane right-side probe → \(rightWidget)"
        )
        logger.log(
            "HUD LANE PROBE",
            "\(reconfiguring ? "reconfigure" : "activate") right=\(rightWidget) replaces ETA center=Navigation reason=\(reason); stock-only/no filesystem write"
        )
        scheduleTimeWeatherPostDashboardReassert(reason: "Lane right-side probe dashboard")

        // setWidgets() creates a fresh widget and hydrates cached values, but
        // explicitly re-send the current maneuver so any hidden side navigation
        // implementation receives the same native maneuver state before lanes.
        navigation.sendCurrent(owner: navigation.feedOwner)
    }

    private func restoreNormalNavigationAfterLaneProbeIfNeeded(reason: String) {
        guard laneRightSideProbeActive else { return }
        laneRightSideProbeActive = false
        laneRightSideProbeWidget = nil
        guard bluetooth.state == .connected else { return }
        obd.applyNavigationWidgets()
        if navigation.navigationActive {
            navigation.sendCurrent(owner: navigation.feedOwner)
        }
        logger.log(
            "HUD LANE PROBE",
            "restore normal Navigation dashboard right=\(obd.navigationRight.rawValue) reason=\(reason)"
        )
    }

    private func sendActiveLaneGuidance(label: String) {
        bluetooth.enqueue(HudCommands.laneGuidance(activeLaneGuidance), label: label)
        logger.log(
            "HUD LANE POLICY",
            "show context=\(activeLaneContext) mode=\(settings.laneGuidanceMode.title) distance=\(activeLaneDistanceMeters)m values=\(activeLaneGuidance.map { String($0.wireValue) }.joined(separator: ","))"
        )
    }

    func setLaneGuidanceForCurrentManeuver(
        _ lanes: [HudCommands.NativeLane],
        distanceMeters: Int,
        context: String,
        isLive: Bool = false
    ) {
        lanePresentationGeneration &+= 1
        postManeuverLaneClearTask?.cancel()
        postManeuverLaneClearTask = nil
        laneRendererResetTask?.cancel()
        laneRendererResetTask = nil
        activeLaneGuidance = lanes
        activeLaneDistanceMeters = max(0, distanceMeters)
        activeLaneContext = context
        activeLaneIsLive = isLive
        if !isLive {
            activeLiveLaneManeuverIndex = nil
        }
        reevaluateActiveLaneGuidance(reason: "new lane data")
    }

    func clearLaneGuidancePolicy(reason: String = "manual clear") {
        let hadLanePayload = !activeLaneGuidance.isEmpty

        lanePresentationGeneration &+= 1
        let generation = lanePresentationGeneration
        postManeuverLaneClearTask?.cancel()
        postManeuverLaneClearTask = nil
        laneRendererResetTask?.cancel()
        laneRendererResetTask = nil
        laneGuidanceRefreshTask?.cancel()
        laneGuidanceRefreshTask = nil
        activeLaneGuidance = []
        activeLaneDistanceMeters = 0
        activeLaneContext = ""
        activeLaneIsLive = false
        activeLiveLaneManeuverIndex = nil
        activeLiveLaneGuidanceIndex = nil
        activeLiveLaneEventIndex = nil
        guard bluetooth.state == .connected else {
            laneRightSideProbeActive = false
            laneRightSideProbeWidget = nil
            return
        }

        bluetooth.enqueue(HudCommands.clearLaneGuidance(), label: "Lane guidance clear")
        restoreNormalNavigationAfterLaneProbeIfNeeded(reason: "lane policy cleared: \(reason)")
        logger.log(
            "HUD LANE POLICY",
            "clear reason=\(reason) hadLanePayload=\(hadLanePayload ? 1 : 0) generation=\(generation)"
        )

        guard hadLanePayload, navigation.navigationActive else { return }
        schedulePhysicalLaneRendererResetAfterClear(generation: generation, reason: reason)
    }

    /// v90.35.3.24.3 physical-HUD stale-lane recovery.
    ///
    /// The 2026-09-20 field log proves the iPhone sent three valid
    /// HudLanesManueverCommandPacket laneCount=0 packets after maneuver 8 → 9,
    /// while the app's Map Mode preview had already cleared. The remaining
    /// failure is therefore renderer-local on the HUD. Re-applying the normal
    /// Navigation dashboard forces HudLauncher to create a fresh Navigation
    /// widget instance. We then hydrate the current maneuver and send one final
    /// empty-lane packet after the renderer has settled.
    ///
    /// Every step is guarded by lanePresentationGeneration and empty lane state:
    /// if a new CarPlay lane event arrives, setLaneGuidanceForCurrentManeuver()
    /// increments the generation and cancels this task before it can erase it.
    private func schedulePhysicalLaneRendererResetAfterClear(
        generation: UInt64,
        reason: String
    ) {
        laneRendererResetTask?.cancel()
        laneRendererResetTask = Task { @MainActor [weak self] in
            guard let self else { return }

            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled,
                  self.bluetooth.state == .connected,
                  self.navigation.navigationActive,
                  self.lanePresentationGeneration == generation,
                  self.activeLaneGuidance.isEmpty else { return }

            self.obd.applyNavigationWidgets()
            self.navigation.sendCurrent(owner: self.navigation.feedOwner)
            self.logger.log(
                "HUD LANE RESET",
                "recreated Navigation renderer after clear reason=\(reason) generation=\(generation)"
            )

            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled,
                  self.bluetooth.state == .connected,
                  self.navigation.navigationActive,
                  self.lanePresentationGeneration == generation,
                  self.activeLaneGuidance.isEmpty else { return }

            self.bluetooth.enqueue(
                HudCommands.clearLaneGuidance(),
                label: "Lane renderer reset → final clear"
            )
            self.logger.log(
                "HUD LANE RESET",
                "final clear after renderer recreation reason=\(reason) generation=\(generation)"
            )

            // v90.35.3.24.28: the Winding Wy field case showed that the physical
            // HUD can occasionally keep the previous lane overlay even after the
            // maneuver changed, CarPlay reported showing=false, and the app had
            // already sent multiple empty-lane packets. Give the stock renderer
            // one additional settle window, then send a guarded empty-lane packet.
            // A newly arrived lane event increments lanePresentationGeneration and
            // cancels this clear before it can erase valid guidance.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled,
                  self.bluetooth.state == .connected,
                  self.navigation.navigationActive,
                  self.lanePresentationGeneration == generation,
                  self.activeLaneGuidance.isEmpty else { return }

            self.bluetooth.enqueue(
                HudCommands.clearLaneGuidance(),
                label: "Lane renderer reset → guarded settle clear"
            )
            self.logger.log(
                "HUD LANE RESET",
                "guarded settle clear after renderer recreation reason=\(reason) generation=\(generation)"
            )
            self.laneRendererResetTask = nil
        }
    }

    // MARK: - v90.35 custom Map Mode cast

    var mapModePreviewSnapshot: HudMapModeSnapshot {
        makeMapModeSnapshot(useFrozenRouteWhenUnavailable: mapModeActive, allowDesignFallback: false)
    }

    var mapModePreviewSourceImage: UIImage? {
        guard hudU2WLiveRelayActive || mapModeActive else { return nil }
        if mapModeActive { return mapModeFrozenSourceImage }
        guard let age = mainVideo.lastFrameAgeSeconds, age < 1.5 else { return nil }
        return mainVideo.latestFrame
    }

    func enableMapMode() {
        guard !hudU2WLiveRelayActive else {
            mapModeStatus = "Stop the live U2W relay before using legacy mode-5 Map Mode"
            logger.log("MAP MODE", "Legacy mode-5 start blocked while live U2W relay is active")
            return
        }
        guard bluetooth.state == .connected else {
            mapModeStatus = "Connect the HUD over BLE first"
            return
        }
        guard !firmwareMaintenanceActive else {
            mapModeStatus = "Exit HUD Firmware Maintenance before starting Map Mode"
            return
        }
        guard !mapModeActive else { return }

        mapModeFrozenSnapshot = makeMapModeSnapshot(
            useFrozenRouteWhenUnavailable: false,
            allowDesignFallback: false
        )
        // Freeze the latest decoded U2W MainVideo frame before Wi-Fi moves from
        // Carlinkit to the HUD AP. The iPhone cannot remain associated with both
        // networks, so the physical mode-5 cast uses this last real map frame
        // unless a future shared-network path is physically validated.
        mapModeFrozenSourceImage = mainVideo.latestFrame
        mainVideo.stop(reason: "Map Mode HUD-Wi-Fi handoff — freeze last U2W frame")
        // Freeze the last U2W semantic route before Wi-Fi moves from Carlinkit
        // to the HUD AP. This prevents adapter timeout/release packets from
        // fighting the casting experiment while the two networks are mutually
        // exclusive on the iPhone. Normal polling resumes on Map Mode exit.
        routeGuidance.stop(reason: "Map Mode frozen-route Wi-Fi handoff")
        nowPlaying.stop(reason: "Map Mode HUD Wi-Fi handoff")
        beginMapModeDirectOBDOwnership(reason: "legacy Map Mode start")
        mapModeActive = true
        mapModeStatus = "Starting Map Mode cast server…"
        mapModeLastNetworkEvent = "Starting"
        UserDefaults.standard.set(true, forKey: hudWiFiRecoveryKey)

        do {
            try mapModeCastServer.start()
        } catch {
            mapModeActive = false
            mapModeStatus = "Could not start Map Mode cast server: \(error.localizedDescription)"
            routeGuidance.start(reason: "Map Mode cast-server start failed")
            nowPlaying.start(reason: "Map Mode cast-server start failed")
            mainVideo.stop(reason: "legacy Map Mode cast-server failed — navigation-priority cleanup")
            UserDefaults.standard.set(false, forKey: hudWiFiRecoveryKey)
            logger.log("MAP MODE", "Cast server start failed: \(error.localizedDescription)")
            return
        }

        startMapModeFrameLoop()

        // Exact stock iOS casting AP bootstrap already validated on HUD FW 1.1.27.
        bluetooth.enqueue(
            HudCommands.hudHotspotBaseband(is5G: true, forceEnable: false),
            label: "Map Mode → stock 5GHz HUD AP"
        )
        bluetooth.enqueue(HudCommands.kivicMode(5), label: "Map Mode → IOS_KIVICCAST_MODE(5)")
        bluetooth.enqueue(HudCommands.keepAlive(), label: "Map Mode → KeepAlive")
        logger.log(
            "MAP MODE",
            "Enabled custom cast; frozen route=\(mapModeFrozenSnapshot?.turningStreet ?? "—"); native OBD overlay probe retired"
        )

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.mapModeActive else { return }
            if !self.mapModeStatus.contains("streaming") {
                self.mapModeStatus = "HUD AP ready — join HUDWAY Drive Wi-Fi on iPhone; cast starts after KivicCast discovery"
            }
        }
    }

    func disableMapMode(reason: String = "manual") {
        mapModeFrameTask?.cancel()
        mapModeFrameTask = nil
        mapModeOBDOverlayTask?.cancel()
        mapModeOBDOverlayTask = nil
        mapModeCastServer.stop()
        mapModeActive = false
        endMapModeDirectOBDOwnership(reason: "legacy Map Mode disabled / \(reason)")
        mapModeFrozenSnapshot = nil
        mapModeFrozenSourceImage = nil

        guard bluetooth.state == .connected else {
            mapModeStatus = "Map Mode stopped locally — HUD restore armed for next BLE connection"
            UserDefaults.standard.set(true, forKey: hudWiFiRecoveryKey)
            return
        }

        // Release KivicCast mode and reconstruct normal Freeride/Navigation state.
        // v90.35.3.18 no longer touches the OBD custom-item compositor here.
        bluetooth.enqueue(
            HudCommands.hudHotspotBaseband(is5G: true, forceEnable: false),
            label: "Map Mode → stock HUD AP release"
        )
        bluetooth.enqueue(HudCommands.kivicMode(4), label: "Map Mode → restore IOS_HUD_MODE(4)")
        bluetooth.enqueue(HudCommands.fullScreen(true), label: "Map Mode → restore full screen")
        bluetooth.enqueue(HudCommands.keepAlive(), label: "Map Mode → restore KeepAlive")
        obd.applyWidgetSelection()
        restoreDashboardOperatingMode(reason: "Map Mode disabled / \(reason)")
        applyTimeWeather()
        reevaluateActiveLaneGuidance(reason: "Map Mode disabled")
        speedEngine.reassertOriginalSpeedMarker(reason: "Map Mode disabled")
        routeGuidance.start(reason: "Map Mode disabled — resume U2W polling")
        nowPlaying.start(reason: "Map Mode disabled — resume U2W polling")
        mainVideo.stop(reason: "legacy Map Mode disabled — navigation-priority cleanup")
        UserDefaults.standard.set(false, forKey: hudWiFiRecoveryKey)
        mapModeStatus = "Map Mode off — normal Freeride/Navigation restored"
        logger.log("MAP MODE", "Disabled reason=\(reason); normal HUD state restored")
    }

    private func startMapModeFrameLoop() {
        mapModeFrameTask?.cancel()
        mapModeFrameTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.mapModeActive {
                let snapshot = self.makeMapModeSnapshot(
                    useFrozenRouteWhenUnavailable: true,
                    allowDesignFallback: false
                )
                if let frame = HudMapModeFrameRenderer.jpeg(
                    snapshot: snapshot,
                    settings: self.mapModeSettings,
                    sourceMapImage: self.mapModeFrozenSourceImage ?? self.mainVideo.latestFrame,
                    suppressCustomSpeedForNativeOBDProbe: false,
                    warningHiddenTarget: nil
                ) {
                    self.mapModeCastServer.updateFrame(frame)
                }
                let targetFPS = HudMapModeSettings.supportedHUDFrameRates.max() ?? 15
                let intervalMS = Int64(max(1, Int((1000.0 / Double(targetFPS)).rounded())))
                try? await Task.sleep(for: .milliseconds(intervalMS))
            }
        }
    }

    private func handleMapModeCastEvent(_ event: String) {
        mapModeLastNetworkEvent = event
        logger.log("MAP CAST", event)
        guard mapModeActive else { return }
        if event.contains("HUD MJPEG client streaming") {
            mapModeStatus = "Map Mode streaming to HUD"
        } else if event.contains("HUD discovered Map Mode stream") {
            mapModeStatus = "HUD discovered iPhone Map Mode stream — opening MJPEG"
        }
    }

    private func startNativeOBDSpeedOverlayProbeIfNeeded() {
        mapModeOBDOverlayTask?.cancel()
        guard mapModeSettings.nativeOBDSpeedOverlayExperiment else {
            logger.log("MAP OBD PROBE", "Disabled by user")
            return
        }
        guard obd.connected else {
            logger.log("MAP OBD PROBE", "Skipped: HUD-side OBD is not connected")
            mapModeStatus = "Map Mode streaming — native OBD speed probe waiting for OBD"
            return
        }

        bluetooth.beginOBDSpeedProbeForensics(duration: 5.5, label: "automatic Map Mode OBD overlay")
        mapModeOBDOverlayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // KivicCast normally hides the stock widget layer. Reassert the
            // exact recovered custom OBD item after streaming begins and try the
            // non-fullscreen HUD visibility state. No APK/filesystem write occurs.
            self.bluetooth.enqueue(HudCommands.fullScreen(false), label: "Map OBD probe → stock HUD layer visible")
            for attempt in 1...3 {
                guard !Task.isCancelled, self.mapModeActive, self.bluetooth.state == .connected else { return }
                self.bluetooth.enqueue(
                    HudCommands.obdCustomItem(
                        position: 0,
                        itemIndex: Int32(HudOBDItem.drivingVelocity.rawValue)
                    ),
                    label: "Map OBD probe → Driving velocity position 0 attempt \(attempt)"
                )
                self.bluetooth.enqueue(HudCommands.keepAlive(), label: "Map OBD probe → KeepAlive \(attempt)")
                self.logger.log(
                    "MAP OBD PROBE",
                    "Sent stock OBD_DRIVING_VELOCITY itemIndex=10 position=0 attempt=\(attempt); custom cast speed intentionally blank"
                )
                try? await Task.sleep(for: .milliseconds(1200))
            }
            self.mapModeStatus = "Map Mode streaming — native OBD speed overlay probe sent"
        }
    }

    private func makeMapModeSnapshot(
        useFrozenRouteWhenUnavailable: Bool,
        allowDesignFallback: Bool
    ) -> HudMapModeSnapshot {
        let gpsSpeed = speedEngine.currentSpeedMph
        let speed = directELM.freshSpeedMph() ?? gpsSpeed
        let limit = speedEngine.currentSpeedLimitMph
        let liveRoute = routeGuidance.selectedSource != "—"

        var distance = routeGuidance.distanceToManeuverText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if distance.isEmpty || distance == "—" {
            distance = navigation.current.displayDistanceText
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if distance.isEmpty, navigation.current.distanceMeters > 0 {
            let feet = Int((Double(navigation.current.distanceMeters) * 3.28084).rounded())
            distance = feet >= 5280
                ? String(format: "%.1f mi", Double(feet) / 5280.0)
                : "\(feet) ft"
        }

        // Hide music when paused, stopped, unavailable or stale. Derive progress
        // from the last 750 ms media poll and the render clock (not from FPS).
        let mediaAge = nowPlaying.lastUpdateAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let mediaVisible = HudMapMusicBehavior.isVisible(
            polling: nowPlaying.running,
            reachable: nowPlaying.reachable,
            playing: nowPlaying.isPlaying,
            title: nowPlaying.title,
            ageSeconds: mediaAge
        )
        let mediaElapsed = mediaVisible
            ? HudMapMusicBehavior.interpolatedElapsedMs(
                nowPlaying.elapsedMs, durationMs: nowPlaying.durationMs, ageSeconds: mediaAge)
            : 0
        let musicAge = max(0, Date().timeIntervalSince(nowPlaying.lastTrackChangedAt ?? Date()))

        let current = HudMapModeSnapshot(
            speedMph: speed,
            speedLimitMph: limit,
            currentRoad: routeGuidance.currentRoad,
            turningStreet: navigation.current.streetName,
            maneuver: navigation.current.maneuver,
            maneuverText: navigation.current.sourceDescription ?? navigation.current.primaryText,
            exitNumber: navigation.current.exitNumber,
            distanceText: distance,
            distanceToManeuverMeters: routeGuidance.distanceToManeuverMeters > 0 ? routeGuidance.distanceToManeuverMeters : max(0, navigation.current.distanceMeters),
            destination: routeGuidance.destination,
            etaText: routeGuidance.etaText,
            timeLeftText: Self.mapModeTimeLeftText(routeGuidance.timeRemainingSeconds),
            laneValues: activeLaneGuidance.map { Int($0.wireValue) },
            laneGuidanceVisible: shouldDisplayActiveLanes(),
            routeRoads: routeGuidance.routeRoads,
            hasLiveRoute: liveRoute,
            musicPlaying: mediaVisible,
            musicTitle: mediaVisible ? nowPlaying.title : "",
            musicArtist: mediaVisible ? nowPlaying.artist : "",
            musicElapsedMs: mediaElapsed,
            musicDurationMs: nowPlaying.durationMs,
            musicTrackAgeSeconds: musicAge
        )

        if liveRoute { return current }

        if useFrozenRouteWhenUnavailable, var frozen = mapModeFrozenSnapshot {
            // Route freezing must not freeze music when the track changes/stops.
            frozen.musicPlaying = current.musicPlaying
            frozen.musicTitle = current.musicTitle
            frozen.musicArtist = current.musicArtist
            frozen.musicElapsedMs = current.musicElapsedMs
            frozen.musicDurationMs = current.musicDurationMs
            frozen.musicTrackAgeSeconds = current.musicTrackAgeSeconds
            frozen.speedMph = speed
            frozen.speedLimitMph = limit
            frozen.distanceToManeuverMeters = routeGuidance.distanceToManeuverMeters > 0 ? routeGuidance.distanceToManeuverMeters : max(0, navigation.current.distanceMeters)
            if !activeLaneGuidance.isEmpty {
                frozen.laneValues = activeLaneGuidance.map { Int($0.wireValue) }
            }
            frozen.laneGuidanceVisible = shouldDisplayActiveLanes()
            return frozen
        }

        guard allowDesignFallback else { return current }
        var fallback = HudMapModeSnapshot.previewFallback
        fallback.speedMph = speed > 0 ? speed : fallback.speedMph
        fallback.speedLimitMph = limit > 0 ? limit : fallback.speedLimitMph
        return fallback
    }

    private static func mapModeTimeLeftText(_ seconds: Int) -> String {
        guard seconds > 0 else { return "—" }
        if seconds < 60 { return "<1 min" }
        let minutes = Int(ceil(Double(seconds) / 60.0))
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let remaining = minutes % 60
        return remaining == 0 ? "\(hours) hr" : "\(hours) hr \(remaining) min"
    }

    // MARK: - HUD Wi-Fi / casting network exposure

    var hudWiFiExpectedSSID: String {
        bluetooth.connectedName ?? bluetooth.savedHUDName ?? "HUDWAY Drive"
    }

    func enableHUDWiFiExposure() {
        guard bluetooth.state == .connected else {
            hudWiFiExposureStatus = "Connect the HUD over BLE first"
            return
        }

        hudWiFiExposureTask?.cancel()
        hudWiFiExposureActive = true
        hudWiFiExposureStatus = "Starting stock 5-GHz HUDWAY AP…"
        UserDefaults.standard.set(true, forKey: hudWiFiRecoveryKey)

        // Physical stock-app log, HUD FW 1.1.27:
        //   HudHotspotBaseband(is5G:true, forceEnable:false)
        //   KivicMode(5)
        // Then HudLauncher itself starts WifiApEnabler ~2.6 s later, hostapd,
        // tethering/dnsmasq, and wlan0=192.168.43.1. Do NOT return to mode 4
        // during this bootstrap; v90.34.5.2 did so at 1.8 s and aborted it.
        logger.log(
            "HUD WIFI",
            "Stock AP bootstrap: 5GHz force=false → IOS_KIVICCAST_MODE(5); hold mode 5 for full SoftAP/DHCP startup"
        )
        bluetooth.enqueue(
            HudCommands.hudHotspotBaseband(is5G: true, forceEnable: false),
            label: "HUD Wi-Fi → stock 5GHz baseband (force OFF)"
        )
        bluetooth.enqueue(HudCommands.kivicMode(5), label: "HUD Wi-Fi → stock iOS KivicCast mode 5")
        bluetooth.enqueue(HudCommands.keepAlive(), label: "HUD Wi-Fi → bootstrap KeepAlive")

        hudWiFiExposureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(5000))
            guard !Task.isCancelled, self.hudWiFiExposureActive,
                  self.bluetooth.state == .connected else { return }
            // Stay in mode 5 for the whole maintenance session. Physical testing
            // proved forceEnable=true tears the SoftAP down, so that experiment is retired.
            self.hudWiFiExposureStatus = "Stock AP startup complete — join HUDWAY Wi-Fi; mode 5 held"
            self.bluetooth.enqueue(HudCommands.keepAlive(), label: "HUD Wi-Fi → post-bootstrap KeepAlive")
            self.hudWiFiExposureTask = nil
        }
    }

    /// Re-run the exact stock AP bootstrap and remain in IOS_KIVICCAST_MODE(5).
    func holdHUDWiFiCastingModeForDiagnostics() {
        guard bluetooth.state == .connected else {
            hudWiFiExposureStatus = "Connect the HUD over BLE first"
            return
        }
        hudWiFiExposureTask?.cancel()
        hudWiFiExposureActive = true
        UserDefaults.standard.set(true, forKey: hudWiFiRecoveryKey)
        logger.log("HUD WIFI", "Diagnostic: restart exact stock 5GHz force=false + IOS_KIVICCAST_MODE(5)")
        bluetooth.enqueue(
            HudCommands.hudHotspotBaseband(is5G: true, forceEnable: false),
            label: "HUD Wi-Fi diagnostic → stock 5GHz baseband"
        )
        bluetooth.enqueue(HudCommands.kivicMode(5), label: "HUD Wi-Fi diagnostic → hold iOS KivicCast mode 5")
        bluetooth.enqueue(HudCommands.keepAlive(), label: "HUD Wi-Fi diagnostic → KeepAlive")
        hudWiFiExposureStatus = "Stock cast mode 5 held — allow ~5 s, then reconnect laptop"
        hudWiFiExposureTask = nil
    }

    func disableHUDWiFiExposure(reason: String = "manual") {
        hudWiFiExposureTask?.cancel()
        hudWiFiExposureTask = nil
        hudWiFiExposureActive = false
        guard bluetooth.state == .connected else {
            hudWiFiExposureStatus = "HUD disconnected — Wi-Fi release armed for reconnect"
            UserDefaults.standard.set(true, forKey: hudWiFiRecoveryKey)
            return
        }
        // Match the stock OFF transition captured from the original HUDWAY app.
        logger.log("HUD WIFI", "Disable HUD AP reason=\(reason): stock 5GHz force=false + IOS_HUD_MODE(4)")
        bluetooth.enqueue(
            HudCommands.hudHotspotBaseband(is5G: true, forceEnable: false),
            label: "HUD Wi-Fi → stock AP release"
        )
        bluetooth.enqueue(HudCommands.kivicMode(4), label: "HUD Wi-Fi → restore iOS HUD mode 4")
        bluetooth.enqueue(HudCommands.fullScreen(true), label: "HUD Wi-Fi → full screen ON")
        bluetooth.enqueue(HudCommands.keepAlive(), label: "HUD Wi-Fi → KeepAlive")
        UserDefaults.standard.set(false, forKey: hudWiFiRecoveryKey)
        hudWiFiExposureStatus = "HUD Wi-Fi released"
    }

    // MARK: - HUD firmware maintenance / boot animation override

    func startFirmwareMaintenance() {
        guard bluetooth.state == .connected else {
            maintenance.status = "Connect the HUD over BLE first"
            return
        }
        firmwareMaintenanceTask?.cancel()
        stopPersistentMusic(sendRestorePackets: true, reason: "firmware maintenance started")
        firmwareMaintenanceActive = true
        routeGuidance.stop(reason: "HUD firmware maintenance Wi-Fi")
        nowPlaying.stop(reason: "HUD firmware maintenance Wi-Fi")
        mainVideoPreviewActive = false
        mainVideo.stop(reason: "HUD firmware maintenance Wi-Fi")
        enableHUDWiFiExposure()
        logger.log("HUD MAINT", "Starting boot-animation maintenance: stock 5GHz force=false mode 5")

        let ssid = hudWiFiExpectedSSID
        firmwareMaintenanceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(5400))
            guard !Task.isCancelled, self.firmwareMaintenanceActive,
                  self.bluetooth.state == .connected else { return }
            self.maintenance.status = "HUD AP ready. Join \(ssid) (password 87654321) in iPhone Wi-Fi Settings, then return and tap Reconnect ADB."
            // Try ADB once in case iOS already re-associated with the remembered HUD network.
            do {
                try await self.maintenance.connectADB(retries: 2)
            } catch {
                self.maintenance.lastError = nil
                self.maintenance.status = "HUD AP ready. Join \(ssid) (password 87654321) in iPhone Wi-Fi Settings, then return and tap Reconnect ADB."
                self.logger.log("HUD MAINT", "Initial ADB probe waiting for manual HUD Wi-Fi join")
            }
            self.firmwareMaintenanceTask = nil
        }
    }

    func reconnectFirmwareMaintenanceADB() {
        guard firmwareMaintenanceActive else { return }
        firmwareMaintenanceTask?.cancel()
        firmwareMaintenanceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.maintenance.connectADB(retries: 4)
            } catch {
                self.maintenance.lastError = error.localizedDescription
                self.maintenance.status = "ADB reconnect failed: \(error.localizedDescription)"
                self.logger.log("HUD MAINT", "Reconnect failed: \(error.localizedDescription)")
            }
            self.firmwareMaintenanceTask = nil
        }
    }

    func exitFirmwareMaintenance() {
        firmwareMaintenanceTask?.cancel()
        firmwareMaintenanceTask = nil
        maintenance.disconnectADB()
        firmwareMaintenanceActive = false
        disableHUDWiFiExposure(reason: "exit firmware maintenance")
        logger.log("HUD MAINT", "Exited maintenance; restoring normal HUD mode and U2W polling")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard let self, self.bluetooth.state == .connected, !self.firmwareMaintenanceActive else { return }
            self.routeGuidance.start(reason: "firmware maintenance ended")
            self.nowPlaying.start(reason: "firmware maintenance ended")
            self.mainVideo.stop(reason: "firmware maintenance ended — MainVideo remains idle until explicit Map Mode")
        }
    }

    enum NativeLaneTestPreset: String, CaseIterable, Identifiable {
        case fourStraightUseThird
        case fourStraightUseMiddleTwo
        case fourMixedUseLeftTurn
        case fourMixedUseRightBranch

        var id: String { rawValue }

        var title: String {
            switch self {
            case .fourStraightUseThird:
                return "4 straight • use lane 3"
            case .fourStraightUseMiddleTwo:
                return "4 straight • use lanes 2–3"
            case .fourMixedUseLeftTurn:
                return "4 mixed • use straight+left"
            case .fourMixedUseRightBranch:
                return "4 mixed • use straight+right"
            }
        }

        var lanes: [HudCommands.NativeLane] {
            switch self {
            case .fourStraightUseThird:
                return [
                    .init(type: .straight, recommended: false),
                    .init(type: .straight, recommended: false),
                    .init(type: .straight, recommended: true),
                    .init(type: .straight, recommended: false),
                ]
            case .fourStraightUseMiddleTwo:
                return [
                    .init(type: .straight, recommended: false),
                    .init(type: .straight, recommended: true),
                    .init(type: .straight, recommended: true),
                    .init(type: .straight, recommended: false),
                ]
            case .fourMixedUseLeftTurn:
                return [
                    .init(type: .left, recommended: false),
                    .init(type: .straightLeft, recommended: true),
                    .init(type: .straight, recommended: false),
                    .init(type: .right, recommended: false),
                ]
            case .fourMixedUseRightBranch:
                return [
                    .init(type: .left, recommended: false),
                    .init(type: .straight, recommended: false),
                    .init(type: .straightRight, recommended: true),
                    .init(type: .right, recommended: false),
                ]
            }
        }
    }

    func sendNativeLaneTest(_ preset: NativeLaneTestPreset) {
        guard bluetooth.state == .connected else { return }
        bluetooth.enqueue(
            HudCommands.laneGuidance(preset.lanes),
            label: "Native lane test → \(preset.title)"
        )
        logger.log(
            "HUD NATIVE LANES",
            "preset=\(preset.title) values=\(preset.lanes.map { String($0.wireValue) }.joined(separator: ","))"
        )
    }

    func clearNativeLaneTest() {
        clearLaneGuidancePolicy(reason: "native/replay test clear")
        logger.log("HUD NATIVE LANES", "clear")
    }

    func sendRecordedCarPlayLaneReplayStep(_ step: RecordedCarPlayLaneReplay.Step) {
        guard bluetooth.state == .connected else { return }

        // Parked diagnostic replay: send the captured maneuver through the same
        // native HUDWAY path, immediately followed by the captured 0x5204 lane
        // topology normalized to HudLanesManueverCommandPacket values.
        navigation.showCurrentStreet = settings.navigationShowCurrentStreet
        navigation.showCurrentTurnText = settings.navigationShowCurrentTurnText
        navigation.navigationOn()
        navigation.send(step.instruction)
        setLaneGuidanceForCurrentManeuver(
            step.nativeLanes,
            distanceMeters: step.instruction.distanceMeters,
            context: "Recorded \(step.source) rec \(step.captureRecord) group \(step.laneGroupIndex)"
        )
        logger.log(
            "HUD LANE REPLAY",
            "source=\(step.source) rec=\(step.captureRecord) group=\(step.laneGroupIndex) road=\(step.currentRoad) maneuver=\(step.maneuverDescription) angles=\(step.laneAngleSummary) hud=\(step.hudValueSummary)"
        )
    }

    // MARK: - Persistent stock music renderer experiment

    func startPersistentMusic(mini: Bool) {
        guard bluetooth.state == .connected else {
            persistentMusicStatus = "Connect the HUD over BLE first"
            return
        }
        guard !firmwareMaintenanceActive else {
            persistentMusicStatus = "Exit HUD Firmware Maintenance first"
            return
        }

        persistentMusicTask?.cancel()
        persistentMusicActive = true
        persistentMusicMini = mini
        persistentMusicStatus = mini
            ? "Persistent mini music active • reassert every 5 s"
            : "Persistent full music active • reassert every 5 s"

        musicFilterInitialized = true
        bluetooth.enqueue(
            HudCommands.musicNotificationFilter(enabled: true),
            label: "Persistent music → native filter ON"
        )
        bluetooth.enqueue(
            HudCommands.widgetsMiniState(mini),
            label: "Persistent music → HUD mini state \(mini ? "ON" : "OFF")"
        )
        sendPersistentMusicFrame(reason: "start")

        persistentMusicTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: self.persistentMusicRefreshInterval)
                guard !Task.isCancelled,
                      self.persistentMusicActive,
                      self.bluetooth.state == .connected,
                      !self.firmwareMaintenanceActive else { break }

                if self.persistentMusicMini {
                    // Keep the stock mini layout selected during this explicit
                    // experiment. This command is global to the stock HUD UI.
                    self.bluetooth.enqueue(
                        HudCommands.widgetsMiniState(true),
                        label: "Persistent music → mini-state reassert"
                    )
                }
                self.sendPersistentMusicFrame(reason: "5 s keepalive")
            }
        }

        logger.log(
            "HUD PERSISTENT MUSIC",
            "started renderer=\(mini ? "mini" : "full") interval=5s stock-timeout=\(settings.notificationExposureSeconds)s"
        )
    }

    func stopPersistentMusic() {
        stopPersistentMusic(sendRestorePackets: true, reason: "manual stop")
    }

    private func stopPersistentMusic(sendRestorePackets: Bool, reason: String) {
        persistentMusicTask?.cancel()
        persistentMusicTask = nil
        let wasActive = persistentMusicActive
        let wasMini = persistentMusicMini
        persistentMusicActive = false
        persistentMusicMini = false
        persistentMusicStatus = "Persistent music stopped"

        if sendRestorePackets, bluetooth.state == .connected {
            if wasMini {
                bluetooth.enqueue(
                    HudCommands.widgetsMiniState(false),
                    label: "Persistent music → restore normal HUD state"
                )
            }
            bluetooth.enqueue(
                HudCommands.musicNotificationFilter(enabled: settings.notifyMusic),
                label: "Persistent music → restore Music filter \(settings.notifyMusic ? "ON" : "OFF")"
            )
            musicFilterInitialized = settings.notifyMusic
        }

        if wasActive {
            logger.log("HUD PERSISTENT MUSIC", "stopped reason=\(reason)")
        }
    }

    private func sendPersistentMusicFrame(reason: String) {
        guard persistentMusicActive, bluetooth.state == .connected else { return }

        let artist = nowPlaying.artist.isEmpty ? "HUDWAY" : nowPlaying.artist
        let track = nowPlaying.title == "No CarPlay media" || nowPlaying.title.isEmpty
            ? "Persistent Music Test"
            : nowPlaying.title

        bluetooth.enqueue(
            HudCommands.musicNotification(artist: artist, track: track),
            label: "Persistent music → \(artist) — \(track)"
        )
        persistentMusicStatus = "\(persistentMusicMini ? "Mini" : "Full") • \(artist) — \(track)"
        logger.log(
            "HUD PERSISTENT MUSIC",
            "reassert reason=\(reason) renderer=\(persistentMusicMini ? "mini" : "full") artist=\(artist) track=\(track)"
        )
    }

    func sendNativeMusicMiniTest(artist: String? = nil, track: String? = nil) {
        guard bluetooth.state == .connected else { return }

        let resolvedArtist = artist ?? (nowPlaying.artist.isEmpty ? "Kenshi Yonezu" : nowPlaying.artist)
        let resolvedTrack = track ?? (nowPlaying.title == "No CarPlay media" ? "Flamingo" : nowPlaying.title)

        // Diagnostic-only firmware-native path. These are BLE commands only:
        // no ADB, filesystem, updater, or firmware writes are involved.
        bluetooth.enqueue(
            HudCommands.musicNotificationFilter(enabled: true),
            label: "Mini music test → native filter ON"
        )
        bluetooth.enqueue(
            HudCommands.widgetsMiniState(true),
            label: "Mini music test → HUD mini state ON"
        )
        bluetooth.enqueue(
            HudCommands.musicNotification(
                artist: resolvedArtist,
                track: resolvedTrack
            ),
            label: "Mini music test → \(resolvedArtist) — \(resolvedTrack)"
        )
        logger.log("HUD MINI MUSIC", "enabled artist=\(resolvedArtist) track=\(resolvedTrack)")
    }

    func restoreFromNativeMusicMiniTest() {
        guard bluetooth.state == .connected else { return }
        bluetooth.enqueue(
            HudCommands.widgetsMiniState(false),
            label: "Mini music test → HUD mini state OFF"
        )
        bluetooth.enqueue(
            HudCommands.musicNotificationFilter(enabled: settings.notifyMusic),
            label: "Mini music test → restore Music filter \(settings.notifyMusic ? "ON" : "OFF")"
        )
        musicFilterInitialized = settings.notifyMusic
        logger.log("HUD MINI MUSIC", "restored normal state")
    }


    func sendNativeMusicTest() {
        pushNowPlayingMetadataToHUD(
            artist: nowPlaying.artist.isEmpty ? "Kenshi Yonezu" : nowPlaying.artist,
            track: nowPlaying.title == "No CarPlay media" ? "Flamingo" : nowPlaying.title
        )
    }


    func pushNowPlayingMetadataToHUD(artist: String? = nil, track: String? = nil) {
        guard bluetooth.state == .connected else { return }

        let resolvedArtist = artist ?? nowPlaying.artist
        let resolvedTrack = track ?? nowPlaying.title
        guard !resolvedArtist.isEmpty,
              !resolvedTrack.isEmpty,
              resolvedTrack != "No CarPlay media" else { return }

        guard settings.notifyMusic else {
            if musicFilterInitialized {
                musicFilterInitialized = false
                bluetooth.enqueue(
                    HudCommands.musicNotificationFilter(enabled: false),
                    label: "Disable native Music notification filter"
                )
            }
            return
        }

        if !musicFilterInitialized {
            musicFilterInitialized = true
            bluetooth.enqueue(
                HudCommands.musicNotificationFilter(enabled: true),
                label: "Enable native Music notification filter"
            )
        }

        bluetooth.enqueue(
            HudCommands.musicNotification(
                artist: resolvedArtist,
                track: resolvedTrack
            ),
            label: "Native music: \(resolvedArtist) — \(resolvedTrack)"
        )

    }


    private func scheduleHUDRehydration(reason: String) {
        if hudU2WLiveRelayActive {
            // Mode 6 emits a firmware/session hello on this HUD. Rehydrating Freeride /
            // Navigation profiles during an active KivicCast STA session overrides the
            // casting state and was observed to collapse a valid stream after ~1 second.
            logger.log("HUD REHYDRATE", "Suppressed during live U2W relay reason=\(reason)")
            return
        }
        hudRehydrateTask?.cancel()
        hudReassertTask?.cancel()
        timeWeatherColdOffSyncTask?.cancel()
        timeWeatherColdOffSyncTask = nil

        hudRehydrateTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Phase 1: establish only base transport/session state promptly.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, self.bluetooth.state == .connected else { return }
            self.rehydrateBaseHUD(reason: reason)

            // Phase 2: let the physical HUD firmware finish loading defaults,
            // then overwrite every persisted user-visible setting.
            try? await Task.sleep(for: .milliseconds(1650))
            guard !Task.isCancelled, self.bluetooth.state == .connected else { return }
            self.rehydrateUserHUD(reason: reason)

            // Phase 3: firmware has previously re-applied defaults after our
            // first packets. Reassert display-critical state once more.
            self.hudReassertTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled,
                      self.bluetooth.state == .connected else { return }
                self.reassertDisplayCriticalState(reason: reason)
                self.scheduleTimeWeatherColdOffSynchronization(reason: reason)
                self.hudReassertTask = nil
            }

            self.hudRehydrateTask = nil
        }
    }

    private func rehydrateBaseHUD(reason: String) {
        logger.log("HUD REHYDRATE", "PHASE 1 base BEGIN reason=\(reason)")
        bluetooth.enqueue(HudCommands.systemTime(), label: "Rehydrate → system time")
        bluetooth.enqueue(HudCommands.keepAlive(), label: "Rehydrate → keep alive")
        bluetooth.enqueue(HudCommands.phoneName(UIDevice.current.name), label: "Rehydrate → phone name")
        bluetooth.enqueue(HudCommands.fullScreen(true), label: "Rehydrate → full screen")
        bluetooth.enqueue(HudCommands.imperialUnits(), label: "Rehydrate → imperial units (mi/mph)")
        speedEngine.primeRectangularStyle()
        logger.log("HUD REHYDRATE", "PHASE 1 base END")
    }

    private func rehydrateUserHUD(reason: String) {
        logger.log("HUD REHYDRATE", "PHASE 2 persisted state BEGIN")

        bluetooth.enqueue(HudCommands.imperialUnits(), label: "Persisted units → imperial (mi/mph)")
        applyBrightness()
        applyDisplayCalibration()
        applyColorTheme()
        applyNotificationSettings()
        obd.hudDidBecomeReady()
        restoreDashboardOperatingMode(reason: "phase 2 persisted state / \(reason)")
        routeGuidance.reassertPhysicalHUD(reason: "HUD rehydrate phase 2 / \(reason)")
        // Important ordering: dashboard/profile packets can restore firmware's
        // default bottom panel, so the persisted time/weather state must follow.
        applyTimeWeather()
        ambientLight.rehydrateHUDState()
        speedEngine.primeRectangularStyle()
        speedEngine.rehydrateHUDState()


        musicFilterInitialized = false
        pushNowPlayingMetadataToHUD()

        logger.log(
            "HUD REHYDRATE",
            "PHASE 2 END brightness=\(settings.brightness) autoBrightness=\(settings.autoBrightness) " +
            "timeWeather=\(settings.showTimeWeather) scale=\(settings.displayScaleAdjustment) perspective=\(settings.displayPerspectiveAdjustment) " +
            "color=\(settings.colorTheme.rawValue) OBDauto=\(obd.autoConnect) " +
            "speedLimit=\(speedEngine.showSpeedLimit) warning=original-auto"
        )
    }

    private func reassertDisplayCriticalState(reason: String) {
        logger.log("HUD REHYDRATE", "PHASE 3 display reassert BEGIN reason=\(reason)")

        // These are deliberately resent after firmware startup so the HUD's
        // own boot defaults cannot win. Rectangular speed-limit style is
        // hard-coded inside the speed engine/command path.
        bluetooth.enqueue(HudCommands.imperialUnits(), label: "Reassert → imperial units (mi/mph)")
        applyBrightness()
        applyDisplayCalibration()
        applyColorTheme()
        obd.applyWidgetSelection()
        restoreDashboardOperatingMode(reason: "phase 3 display reassert / \(reason)")
        routeGuidance.reassertPhysicalHUD(reason: "HUD rehydrate phase 3 / \(reason)")
        // Final authoritative packet after dashboard reconstruction. The
        // onDashboardProfileApplied callback also performs one delayed reassert.
        applyTimeWeather()
        ambientLight.rehydrateHUDState()
        speedEngine.rehydrateHUDState()


        logger.log("HUD REHYDRATE", "PHASE 3 display reassert END")
    }

}