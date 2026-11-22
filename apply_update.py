#!/usr/bin/env python3
"""v90.35.3.24.37: recover stalled MainVideo workers and replace Route Spotlight with Custom.

Only operates on the reviewed source blobs; stages all edits, validates, then writes.
No Git push or repository mutation happens without user action.
"""
from pathlib import Path
import hashlib, argparse, sys, subprocess

SHA = {
    'ios/HUDController/Models/HudMapModeSettings.swift': '338350013e62c41af1ab54d6444d932febcd001a',
    'ios/HUDController/UI/NavigationHUDPreviewCard.swift': '682d5785464868395d05cbf5393cfc64799a230f',
    'ios/HUDController/MapMode/HudMapModeCanvas.swift': '5cbfb0789bdd9603f8bbcb09650a20b40eef9a09',
    'ios/HUDController/MapMode/U2WMainVideoClient.swift': '058aeb832c83b7aaa69d935f654116f9d9876185',
    'ios/HUDControllerTests/V90352436RouteSpotlightAndRecoveryTests.swift': '4c2a5c0175511bd48c186571e22ad7c96fb4ee8c',
    'ios/HUDController/MapMode/HudRouteSpotlightProcessor.swift': 'f2153854d50b5e65e7762860cf3978a8c6c04d96',
}

def git_hash(b):
    return hashlib.sha1(b'blob ' + str(len(b)).encode() + b'\0' + b).hexdigest()

def rep(t, old, new, name):
    count = t.count(old)
    if count != 1:
        raise RuntimeError(f'{name}: expected exactly one anchor; found {count}: {old[:110]!r}')
    return t.replace(old, new, 1)


def patch_settings(t):
    t = rep(t, '    case lightHUD\n    case routeSpotlight\n',
            '    case lightHUD\n    case custom\n', 'custom appearance enum')
    t = rep(t, '        case .routeSpotlight: return "Route Spotlight (experimental)"',
            '        case .custom: return "Custom"', 'custom appearance label')
    t = rep(t, '    var mapAppearanceRaw: String\n', '''    var mapAppearanceRaw: String
    // Optional for backwards-compatible decoding of older visual presets.
    var customMapBrightness: Double?
    var customMapSaturation: Double?
    var customMapContrast: Double?
    var customMapDimming: Double?
''', 'optional preset values')
    t = rep(t, '        mapAppearanceRaw = settings.mapAppearance.rawValue\n', '''        mapAppearanceRaw = settings.mapAppearance.rawValue
        customMapBrightness = settings.customMapBrightness
        customMapSaturation = settings.customMapSaturation
        customMapContrast = settings.customMapContrast
        customMapDimming = settings.customMapDimming
''', 'snapshot saves custom values')
    t = rep(t, '''    var mapAppearance: HudMapAppearance {
        didSet {
            defaults.set(mapAppearance.rawValue, forKey: "HUD.MapMode.mapAppearance")
            presetValueDidChange()
        }
    }
''', '''    var mapAppearance: HudMapAppearance {
        didSet {
            defaults.set(mapAppearance.rawValue, forKey: "HUD.MapMode.mapAppearance")
            presetValueDidChange()
        }
    }

    // Map-only color controls. Default values reproduce the current Dark HUD
    // filter exactly; other overlays/OBD/music remain unfiltered. Persist with
    // both UserDefaults and the selected layout preset.
    var customMapBrightness: Double { didSet { persist(customMapBrightness, key: "HUD.MapMode.Custom.brightness") } }
    var customMapSaturation: Double { didSet { persist(customMapSaturation, key: "HUD.MapMode.Custom.saturation") } }
    var customMapContrast: Double { didSet { persist(customMapContrast, key: "HUD.MapMode.Custom.contrast") } }
    var customMapDimming: Double { didSet { persist(customMapDimming, key: "HUD.MapMode.Custom.dimming") } }

    func resetCustomMapFilter() {
        customMapBrightness = -0.30
        customMapSaturation = 0.82
        customMapContrast = 1.18
        customMapDimming = 0.0
    }
''', 'custom settings persisted')
    t = rep(t, '''        let raw = store.string(forKey: "HUD.MapMode.mapAppearance") ?? HudMapAppearance.followSource.rawValue
        mapAppearance = HudMapAppearance(rawValue: raw) ?? .followSource
''', '''        let raw = store.string(forKey: "HUD.MapMode.mapAppearance") ?? HudMapAppearance.followSource.rawValue
        // Migrate the retired Route Spotlight option to safe adjustable Dark HUD.
        mapAppearance = raw == "routeSpotlight" ? .custom : (HudMapAppearance(rawValue: raw) ?? .followSource)
        customMapBrightness = min(0.25, max(-0.70, double("HUD.MapMode.Custom.brightness", default: -0.30)))
        customMapSaturation = min(1.60, max(0.0, double("HUD.MapMode.Custom.saturation", default: 0.82)))
        customMapContrast = min(1.80, max(0.70, double("HUD.MapMode.Custom.contrast", default: 1.18)))
        customMapDimming = min(0.50, max(0.0, double("HUD.MapMode.Custom.dimming", default: 0.0)))
''', 'default settings / migration')
    t = rep(t, '''        mapAppearance = HudMapAppearance(rawValue: preset.mapAppearanceRaw) ?? .followSource
''', '''        mapAppearance = preset.mapAppearanceRaw == "routeSpotlight" ? .custom
            : (HudMapAppearance(rawValue: preset.mapAppearanceRaw) ?? .followSource)
        if let value = preset.customMapBrightness { customMapBrightness = min(0.25, max(-0.70, value)) }
        if let value = preset.customMapSaturation { customMapSaturation = min(1.60, max(0.0, value)) }
        if let value = preset.customMapContrast { customMapContrast = min(1.80, max(0.70, value)) }
        if let value = preset.customMapDimming { customMapDimming = min(0.50, max(0.0, value)) }
''', 'apply older/newer presets')
    return t


def patch_ui(t):
    return rep(t, '''            if state.mapModeSettings.mapAppearance == .followSource {
                Text("Follow source uses the CarPlay map appearance.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
''', '''            if state.mapModeSettings.mapAppearance == .followSource {
                Text("Follow source uses the CarPlay map appearance.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if state.mapModeSettings.mapAppearance == .custom {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Custom live-map color filter")
                        .font(.caption.weight(.semibold))
                    Text("Starts with Dark HUD values. Affects the CarPlay map image only; speed, turn instructions, and music keep their colors.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    tuningSlider(
                        icon: "sun.max", title: "Brightness",
                        value: Binding(
                            get: { state.mapModeSettings.customMapBrightness },
                            set: { state.mapModeSettings.customMapBrightness = $0 }
                        ),
                        range: -0.70...0.25, step: 0.01,
                        format: { String(format: "%+.2f", $0) }
                    )
                    tuningSlider(
                        icon: "circle.lefthalf.filled", title: "Contrast",
                        value: Binding(
                            get: { state.mapModeSettings.customMapContrast },
                            set: { state.mapModeSettings.customMapContrast = $0 }
                        ),
                        range: 0.70...1.80, step: 0.02,
                        format: { String(format: "%.2f×", $0) }
                    )
                    tuningSlider(
                        icon: "drop.halffull", title: "Saturation",
                        value: Binding(
                            get: { state.mapModeSettings.customMapSaturation },
                            set: { state.mapModeSettings.customMapSaturation = $0 }
                        ),
                        range: 0.0...1.60, step: 0.02,
                        format: { String(format: "%.2f×", $0) }
                    )
                    tuningSlider(
                        icon: "moon.stars", title: "Extra dimming",
                        value: Binding(
                            get: { state.mapModeSettings.customMapDimming },
                            set: { state.mapModeSettings.customMapDimming = $0 }
                        ),
                        range: 0.0...0.50, step: 0.02,
                        format: { String(format: "%.0f%%", $0 * 100) }
                    )
                    Button("Reset to Dark HUD values") {
                        state.mapModeSettings.resetCustomMapFilter()
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            }
''', 'expand custom filter UI')


def patch_canvas(t):
    t = rep(t, '''                    hasLiveRoute: snapshot.hasLiveRoute,
                    zoom: settings.sourceMapZoom,
''', '''                    customBrightness: settings.customMapBrightness,
                    customSaturation: settings.customMapSaturation,
                    customContrast: settings.customMapContrast,
                    customDimming: settings.customMapDimming,
                    zoom: settings.sourceMapZoom,
''', 'map-only filter params to crop')
    t = rep(t, '''                HudMapModeSchematic(
                    snapshot: snapshot,
                    appearance: settings.mapAppearance,
                    routeBlue: routeBlue
                )
''', '''                HudMapModeSchematic(
                    snapshot: snapshot,
                    appearance: settings.mapAppearance,
                    routeBlue: routeBlue
                )
                .saturation(settings.mapAppearance == .custom ? settings.customMapSaturation : 1.0)
                .brightness(settings.mapAppearance == .custom ? settings.customMapBrightness : 0.0)
                .contrast(settings.mapAppearance == .custom ? settings.customMapContrast : 1.0)
                .overlay(Color.black.opacity(settings.mapAppearance == .custom ? settings.customMapDimming : 0.0))
''', 'customization demo updates as sliders move')
    t = rep(t, '''    let hasLiveRoute: Bool
    let zoom: Double
''', '''    let customBrightness: Double
    let customSaturation: Double
    let customContrast: Double
    let customDimming: Double
    let zoom: Double
''', 'source crop properties')
    t = rep(t, '''        case .routeSpotlight:
            if hasLiveRoute, let routeImage = HudRouteSpotlightProcessor.render(image) {
                Image(uiImage: routeImage)
                    .resizable()
                    .scaledToFill()
            } else {
                // Route extraction is best-effort on a compressed *raster*.
                // An ambiguous/unrecognizable route must not become invented geometry.
                base
                    .saturation(0.82)
                    .brightness(-0.30)
                    .contrast(1.18)
            }
''', '''        case .custom:
            base
                .saturation(customSaturation)
                .brightness(customBrightness)
                .contrast(customContrast)
                .overlay(Color.black.opacity(customDimming))
''', 'remove route extraction and add adjustable image filter')
    return t


def patch_video(t):
    t = rep(t, '''    private var decoderRecoveryPending = false
''', '''    private var decoderRecoveryPending = false

    // v24.37 independent receiver supervisor: the main-actor timer can replace
    // an unresponsive MainVideo worker without issuing recovery onto its blocked
    // H.264/VideoToolbox serial queue. Never reset the physical HUD/JPEG stream.
    private var workerProbeID = 0
    private var pendingWorkerProbe: (id: Int, generation: Int, sentAt: Date)?
    private var lastWorkerProbeAt = Date.distantPast
    private var workerSupervisorRecoveries = 0
    private var workerSupervisorLifetimeRecoveries = 0
    private var workerSupervisorWindowStartedAt = Date.distantPast
    private var lastWorkerSupervisorRecoveryAt = Date.distantPast
''', 'independent receiver supervisor state')
    # Preserve the existing immediate worker-stop behavior for normal starts,
    # but the independent supervisor detaches a blocked worker before starting.
    t = rep(t, '''        preflightPassLogged = false
        decoderRecoveryPending = false
        backgroundedAt = nil
''', '''        preflightPassLogged = false
        decoderRecoveryPending = false
        workerSupervisorRecoveries = 0
        workerSupervisorLifetimeRecoveries = 0
        workerSupervisorWindowStartedAt = .distantPast
        lastWorkerSupervisorRecoveryAt = .distantPast
        pendingWorkerProbe = nil
        lastWorkerProbeAt = .distantPast
        backgroundedAt = nil
''', 'fresh supervisor budget on new Map Mode session')
    t = rep(t, '''        worker.onRawBytes = { [weak self] data in
            self?.diagnosticRecorder.ingestRawH264(data)
        }
''', '''        worker.onRawBytes = { [weak self] data in
            self?.diagnosticRecorder.ingestRawH264(data)
        }
        worker.onQueueHeartbeat = { [weak self] probeID in
            Task { @MainActor [weak self] in
                guard let self, self.running, self.workerGeneration == generation else { return }
                if let pending = self.pendingWorkerProbe,
                   pending.id == probeID, pending.generation == generation {
                    self.pendingWorkerProbe = nil
                }
            }
        }
''', 'worker heartbeat listener')
    t = rep(t, '''        worker?.stop()
        workerGeneration &+= 1
        let generation = workerGeneration
''', '''        worker?.retireWhenQueueAvailable()
        workerGeneration &+= 1
        pendingWorkerProbe = nil
        lastWorkerProbeAt = .distantPast
        let generation = workerGeneration
''', 'reset heartbeat at worker generation')
    t = rep(t, '''                guard self.worker != nil else {
''', '''                // A ping is dispatched to the decoder's serial queue. Unlike
                // MainVideo byte/frame counters it proves that *queued work* can
                // still execute; a blocked VideoToolbox wait prevents the reply.
                if let pending = self.pendingWorkerProbe,
                   pending.generation == self.workerGeneration,
                   now.timeIntervalSince(pending.sentAt) > 10,
                   self.frameCount > 0,
                   self.lastDecodedFrameAt.map({ now.timeIntervalSince($0) > 8 }) == true {
                    self.replaceUnresponsiveVideoWorker(reason: "no serial-queue heartbeat for 10s; decoder output stalled")
                    continue
                }
                if self.pendingWorkerProbe == nil,
                   now.timeIntervalSince(self.lastWorkerProbeAt) >= 4,
                   let worker = self.worker {
                    self.workerProbeID &+= 1
                    let probeID = self.workerProbeID
                    self.pendingWorkerProbe = (id: probeID, generation: self.workerGeneration, sentAt: now)
                    self.lastWorkerProbeAt = now
                    worker.requestQueueHeartbeat(probeID)
                }

                guard self.worker != nil else {
''', 'watchdog independent queue pulse')
    t = rep(t, '''                guard self.connected, let connectedAt = self.connectedAt else {
                    if self.adapterRelayVersion.contains("v8.31") {
''', '''                guard self.connected, let connectedAt = self.connectedAt else {
                    // On v8.31 a FAILED_SAFE/EOF state is terminal for the old
                    // worker. A new TCP client is required; adapter status polling
                    // cannot revive a socket that has already gone away.
                    if self.transportPhase == "FAILED_SAFE",
                       self.frameCount > 0,
                       self.lastDecodedFrameAt.map({ now.timeIntervalSince($0) > 8 }) == true {
                        self.replaceUnresponsiveVideoWorker(reason: "terminal raw TCP state; live video absent")
                        continue
                    }
                    if self.adapterRelayVersion.contains("v8.31") {
''', 'recover true terminal TCP state')
    t = rep(t, '''                if self.adapterRelayVersion.contains("v8.31") {
                    self.connected = false
                    self.connectedAt = nil
                    self.transportPhase = "FAILED_SAFE"
                    self.status = "Live map source stalled — Navigation remains active"
                    self.logger.log("U2W VIDEO WATCH", "v8.31 raw source silent byteAge=\\(String(format: \"%.1f\", byteAge))s; FAIL CLOSED, no relay ensure/reconnect")
                    self.diagnosticRecorder.record("watchdog", "raw_source_stall", fields: ["byte_age": byteAge, "received_bytes": self.receivedBytes])
                    self.diagnosticRecorder.triggerEvidenceWindow("raw_source_stall", detail: String(format: "raw TCP source silent %.1fs", byteAge))
                    continue
                }
'''.replace('\\(', '\\('), '''                if self.adapterRelayVersion.contains("v8.31") {
                    self.logger.log("U2W VIDEO WATCH", "v8.31 raw source silent byteAge=\\(String(format: \"%.1f\", byteAge))s; requesting bounded supervisor TCP replacement")
                    self.diagnosticRecorder.record("watchdog", "raw_source_stall", fields: ["byte_age": byteAge, "received_bytes": self.receivedBytes])
                    self.diagnosticRecorder.triggerEvidenceWindow("raw_source_stall", detail: String(format: "raw TCP source silent %.1fs", byteAge))
                    self.replaceUnresponsiveVideoWorker(reason: "raw v8.31 TCP received no bytes for >=15s")
                    continue
                }
'''.replace('\\(', '\\('), 'raw v8.31 source silence no longer permanent fail-closed')
    t = rep(t, '''        backgroundProbeScene = "Active"
        let now = Date()
''', '''        backgroundProbeScene = "Active"
        // Old unanswered pings may simply reflect normal iOS suspension.
        // Re-probe on foreground before judging queue responsiveness.
        pendingWorkerProbe = nil
        lastWorkerProbeAt = .distantPast
        let now = Date()
''', 'foreground fresh heartbeat')
    t = rep(t, '''    private func restartWorkerWithReadOnlyBootstrap(reason: String) {
''', '''    /// Never synchronously wait for the stalled worker's serial queue.
    /// Retire the old generation and start a new TCP/decoder client while the
    /// independent HUD JPEG relay, navigation and OBD remain untouched.
    private func replaceUnresponsiveVideoWorker(reason: String) {
        guard running, worker != nil else { return }
        let now = Date()
        if now.timeIntervalSince(workerSupervisorWindowStartedAt) >= 600 {
            workerSupervisorWindowStartedAt = now
            workerSupervisorRecoveries = 0
        }
        // An unresponsive old queue can retain its VideoToolbox resources. A
        // lifetime cap prevents accumulated orphan generations / memory pressure.
        guard workerSupervisorRecoveries < 3, workerSupervisorLifetimeRecoveries < 4,
              now.timeIntervalSince(lastWorkerSupervisorRecoveryAt) >= 30 else { return }
        // A background task is a finite iOS allowance, not indefinite runtime.
        // Defer replacement if iOS has almost exhausted that allowance; the
        // foreground watchdog will resume the recovery when execution returns.
        if UIApplication.shared.applicationState == .background,
           UIApplication.shared.backgroundTimeRemaining < 8 { return }
        workerSupervisorRecoveries += 1
        workerSupervisorLifetimeRecoveries += 1
        lastWorkerSupervisorRecoveryAt = now
        logger.log("U2W VIDEO SUPERVISOR", "REPLACING_WORKER generation=\\(workerGeneration) attempt=\\(workerSupervisorRecoveries)/3 reason=\\(reason)")
        diagnosticRecorder.record("worker_supervisor", "replace_worker", fields: ["reason": reason, "generation": workerGeneration, "attempt": workerSupervisorRecoveries])
        let oldWorker = worker
        worker = nil
        pendingWorkerProbe = nil
        connected = false
        connectedAt = nil
        transportPhase = "RECONNECT_DELAY"
        latestFrame = nil
        // Queue-affine cleanup executes only if/when a blocked VideoToolbox
        // operation returns. Crucially, it cannot block the new generation.
        oldWorker?.retireWhenQueueAvailable()
        startWorker(reason: "supervisor / \\(reason)", startupBootstrap: true)
    }

    private func restartWorkerWithReadOnlyBootstrap(reason: String) {
''', 'bounded replacement of blocked receiver')
    t = rep(t, '''        worker?.stop(); worker = nil
        workerGeneration &+= 1
''', '''        worker?.retireWhenQueueAvailable(); worker = nil
        workerGeneration &+= 1
''', 'nonblocking normal MainVideo shutdown')
    t = rep(t, '''        worker?.stop()
        worker = nil
        connected = false
        connectedAt = nil
        startWorker(reason: reason, startupBootstrap: true)
''', '''        worker?.retireWhenQueueAvailable()
        worker = nil
        connected = false
        connectedAt = nil
        startWorker(reason: reason, startupBootstrap: true)
''', 'nonblocking fallback bootstrap replacement')
    t = rep(t, '''    private var connection: NWConnection?
''', '''    private var connection: NWConnection?
    // Read-only socket handle for an independent supervisor to cancel without
    // waiting for a blocked VideoToolbox/Network receive callback.
    private let supervisorConnectionLock = NSLock()
    private var supervisorCancellableConnection: NWConnection?

    private func setSupervisorConnection(_ connection: NWConnection?) {
        supervisorConnectionLock.lock()
        supervisorCancellableConnection = connection
        supervisorConnectionLock.unlock()
    }
''', 'supervisor-safe connection cancellation handle')
    t = rep(t, '''        self.connection = connection
''', '''        self.connection = connection
        setSupervisorConnection(connection)
''', 'track socket for independent cancellation')
    t = rep(t, '''        connection?.cancel(); connection = nil
''', '''        connection?.cancel(); connection = nil
        setSupervisorConnection(nil)
''', 'clear handle on ordinary worker shutdown')
    t = rep(t, '''        connection = nil
        decoder.discardPendingAccessUnit()
''', '''        connection = nil
        setSupervisorConnection(nil)
        decoder.discardPendingAccessUnit()
''', 'clear handle on transport reconnect')
    t = rep(t, '''    var onDecoderRecovery: ((String) -> Void)?
''', '''    var onDecoderRecovery: ((String) -> Void)?
    var onQueueHeartbeat: ((Int) -> Void)?
''', 'worker heartbeat closure')
    t = rep(t, '''    func setHardwareDecoderPreference(_ enabled: Bool) {
''', '''    /// A queue acknowledgement is independent of network and VideoToolbox
    /// status; if a synchronous decoder operation hangs, this cannot reply.
    func requestQueueHeartbeat(_ probeID: Int) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.onQueueHeartbeat?(probeID)
        }
    }

    func retireWhenQueueAvailable() {
        supervisorConnectionLock.lock()
        let socket = supervisorCancellableConnection
        supervisorConnectionLock.unlock()
        // NWConnection.cancel() is nonblocking; closing the old socket allows
        // U2W to accept the replacement iPhone client even if the decoder's
        // serial queue cannot yet process the queued stop command.
        socket?.cancel()
        queue.async { self.stop() }
    }

    func setHardwareDecoderPreference(_ enabled: Bool) {
''', 'nonblocking queue retirement + ping')
    t = rep(t, '''    private static let invalidSessionStatus: OSStatus = -12903
''', '''    private static let invalidSessionStatus: OSStatus = -12903
    // November 21 phone-lock drive: VideoToolbox produced one -12911 callback
    // and the video queue stopped progressing. Treat malfunction as fatal now.
    private static let decoderMalfunctionStatus: OSStatus = -12911
''', 'detect VideoToolbox -12911 malfunction')
    t = rep(t, '''            if decodeStatus == Self.invalidSessionStatus {
                onDiagnostic?(
                    "FATAL VideoToolbox invalid session status=\\(decodeStatus) au=\\(submittedAccessUnits); immediate decoder reset requested; worker applies bounded transport recovery"
                )
                requestHardRecovery(reason: "kVTInvalidSessionErr (-12903) from VTDecompressionSessionDecodeFrame")
                return
            }
''', '''            if decodeStatus == Self.invalidSessionStatus || decodeStatus == Self.decoderMalfunctionStatus {
                onDiagnostic?(
                    "FATAL VideoToolbox session malfunction status=\\(decodeStatus) au=\\(submittedAccessUnits); requesting bounded decoder recovery"
                )
                let reason = decodeStatus == Self.decoderMalfunctionStatus
                    ? "kVTVideoDecoderMalfunctionErr (-12911) from decode submission"
                    : "kVTInvalidSessionErr (-12903) from decode submission"
                requestHardRecovery(reason: reason)
                return
            }
''', 'immediate malfunction on submission')
    t = rep(t, '''            } else if status == Self.invalidSessionStatus {
                requestHardRecovery(reason: "kVTInvalidSessionErr (-12903) from VideoToolbox output callback")
''', '''            } else if status == Self.invalidSessionStatus || status == Self.decoderMalfunctionStatus {
                let reason = status == Self.decoderMalfunctionStatus
                    ? "kVTVideoDecoderMalfunctionErr (-12911) from VideoToolbox output callback"
                    : "kVTInvalidSessionErr (-12903) from VideoToolbox output callback"
                requestHardRecovery(reason: reason)
''', 'immediate malfunction on callback')
    t = rep(t, '''        let invalidVideoToolboxSession = reason.contains("kVTInvalidSessionErr (-12903)")
''', '''        let invalidVideoToolboxSession = reason.contains("kVTInvalidSessionErr (-12903)") ||
            reason.contains("kVTVideoDecoderMalfunctionErr (-12911)")
''', 'same lifecycle recovery for -12911')
    t = rep(t, '''                if reason.contains("kVTInvalidSessionErr (-12903)") ||
                    reason.contains("codecBadDataErr (-8969)") {
''', '''                if reason.contains("kVTInvalidSessionErr (-12903)") ||
                    reason.contains("kVTVideoDecoderMalfunctionErr (-12911)") ||
                    reason.contains("codecBadDataErr (-8969)") {
''', 'in-place bootstrap on decoder malfunction')
    t = rep(t, '''    func finishDelayedFramesForStallProbe() {
        guard let decompressionSession else { return }
        let finishStatus = VTDecompressionSessionFinishDelayedFrames(decompressionSession)
        let waitStatus = VTDecompressionSessionWaitForAsynchronousFrames(decompressionSession)
        onDiagnostic?(
            "Decoder stall soft-flush finishStatus=\\(finishStatus) waitStatus=\\(waitStatus)"
        )
    }
''', '''    func finishDelayedFramesForStallProbe() {
        // v24.37: VTDecompressionSessionWaitForAsynchronousFrames can block the
        // *same serial queue* that handles raw TCP reads and recovery commands.
        // This decoder already uses synchronous single-access-unit submission;
        // the watchdog should observe progress, not synchronously drain here.
        onDiagnostic?("Decoder stall nonblocking probe; avoiding VideoToolbox synchronous wait on TCP queue")
    }
''', 'remove indefinite VideoToolbox drain on transport queue')
    return t

TEST_SWIFT = r'''import XCTest
@testable import HUDController

final class V90352436RouteSpotlightAndRecoveryTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testCustomAppearanceReplacesRetiredRouteSpotlight() throws {
        let settings = try source("HUDController/Models/HudMapModeSettings.swift")
        let canvas = try source("HUDController/MapMode/HudMapModeCanvas.swift")
        let ui = try source("HUDController/UI/NavigationHUDPreviewCard.swift")
        XCTAssertTrue(HudMapAppearance.allCases.contains(.custom))
        XCTAssertFalse(HudMapAppearance.allCases.contains { $0.rawValue == "routeSpotlight" })
        XCTAssertTrue(settings.contains("resetCustomMapFilter()"))
        XCTAssertTrue(canvas.contains(".saturation(customSaturation)"))
        XCTAssertTrue(canvas.contains(".brightness(customBrightness)"))
        XCTAssertTrue(canvas.contains(".contrast(customContrast)"))
        XCTAssertTrue(canvas.contains(".overlay(Color.black.opacity(customDimming))"))
        XCTAssertTrue(ui.contains("Custom live-map color filter"))
        XCTAssertTrue(ui.contains("Reset to Dark HUD values"))
    }

    func testBackwardsCompatibleCustomPresetValues() throws {
        let settings = try source("HUDController/Models/HudMapModeSettings.swift")
        XCTAssertTrue(settings.contains("var customMapBrightness: Double?"))
        XCTAssertTrue(settings.contains("var customMapSaturation: Double?"))
        XCTAssertTrue(settings.contains("var customMapContrast: Double?"))
        XCTAssertTrue(settings.contains("var customMapDimming: Double?"))
        XCTAssertTrue(settings.contains("raw == \"routeSpotlight\" ? .custom"))
    }

    func testMalfunctionAndIndependentWorkerRecoveryArePresent() throws {
        let video = try source("HUDController/MapMode/U2WMainVideoClient.swift")
        XCTAssertTrue(video.contains("decoderMalfunctionStatus: OSStatus = -12911"))
        XCTAssertTrue(video.contains("replaceUnresponsiveVideoWorker(reason:"))
        XCTAssertTrue(video.contains("worker.requestQueueHeartbeat(probeID)"))
        XCTAssertTrue(video.contains("retireWhenQueueAvailable()"))
        XCTAssertTrue(video.contains("supervisorCancellableConnection"))
        XCTAssertTrue(video.contains("avoiding VideoToolbox synchronous wait on TCP queue"))
        XCTAssertTrue(video.contains("beginInPlaceReadOnlyBootstrap"))
        XCTAssertTrue(video.contains("BYTE_OVERLAP_PROVEN"))
        XCTAssertTrue(video.contains("decoded_continuity_probe"))
    }
}
'''

def verify_new(staged: dict):
    s = staged['ios/HUDController/Models/HudMapModeSettings.swift']
    c = staged['ios/HUDController/MapMode/HudMapModeCanvas.swift']
    v = staged['ios/HUDController/MapMode/U2WMainVideoClient.swift']
    ui = staged['ios/HUDController/UI/NavigationHUDPreviewCard.swift']
    assert 'case routeSpotlight' not in s and 'case custom' in s
    assert 'HudRouteSpotlightProcessor' not in c
    assert 'hasLiveRoute: snapshot.hasLiveRoute' not in c
    assert 'if state.mapModeSettings.mapAppearance == .custom' in ui
    for token in ('customMapBrightness', 'customMapSaturation', 'customMapContrast', 'customMapDimming'):
        assert token in s and token in c
    for token in ('decoderMalfunctionStatus', 'replaceUnresponsiveVideoWorker', 'requestQueueHeartbeat',
                  'retireWhenQueueAvailable', 'IN_PLACE_BOOTSTRAP', 'BYTE_OVERLAP_PROVEN'):
        assert token in v
    assert 'VTDecompressionSessionWaitForAsynchronousFrames(decompressionSession)' not in v
    assert 'continuous_join=YES' not in v
    print('PASS: Custom map style + presets + video recovery markers present, experimental route extractor detached')

def main(repo: Path):
    repo = repo.resolve()
    if not (repo / '.git').exists():
        raise RuntimeError(f'Not a git checkout: {repo}')
    staged = {}
    originals = {}
    normalized = {}
    for path, sha in SHA.items():
        file = repo / path
        raw = file.read_bytes()
        # Git for Windows may check out CRLF even though GitHub blobs are LF.
        # Verify the normalized Git content while retaining original line endings.
        clean = raw.replace(b"\r\n", b"\n")
        actual = git_hash(clean)
        if actual != sha:
            raise RuntimeError(f'{path} changed since reviewed revision, expected {sha}, got {actual}. Nothing written.')
        originals[path] = raw
        normalized[path] = clean
    transforms = {
        'ios/HUDController/Models/HudMapModeSettings.swift': patch_settings,
        'ios/HUDController/UI/NavigationHUDPreviewCard.swift': patch_ui,
        'ios/HUDController/MapMode/HudMapModeCanvas.swift': patch_canvas,
        'ios/HUDController/MapMode/U2WMainVideoClient.swift': patch_video,
    }
    for path, func in transforms.items():
        staged[path] = func(normalized[path].decode('utf-8'))
    staged['ios/HUDControllerTests/V90352436RouteSpotlightAndRecoveryTests.swift'] = TEST_SWIFT
    verify_new(staged)
    # Stage every edit before replacing any production source. Do not write if
    # any baseline hash/anchor/contract is wrong.
    try:
        for path, content in staged.items():
            original = originals[path]
            separator = "\r\n" if b"\r\n" in original else "\n"
            (repo / path).write_bytes(content.replace("\n", separator).encode('utf-8'))
        (repo / 'ios/HUDController/MapMode/HudRouteSpotlightProcessor.swift').unlink()
        contract = repo / 'scripts/validate_swift_test_source_assertions.py'
        result = subprocess.run([sys.executable, str(contract)], cwd=repo, capture_output=True, text=True)
        print(result.stdout, end='')
        if result.returncode:
            print(result.stderr, file=sys.stderr)
            raise RuntimeError('Source-test preflight failed; rollback applied')
        print('PASS: 5 actual Swift source/test files updated; unused route detector removed')
    except BaseException:
        for path, content in originals.items():
            (repo / path).write_bytes(content)
        raise

if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('--repo', type=Path, required=True)
    args = p.parse_args()
    try:
        main(args.repo)
    except Exception as exc:
        print(f'ERROR: {exc}', file=sys.stderr)
        sys.exit(1)
