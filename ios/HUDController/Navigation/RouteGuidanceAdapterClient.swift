import Foundation
import Observation

/// Live CarPlay Route Guidance feed exported by the patched Carlinkit U2W.
///
/// The adapter exposes normalized JSON at 192.168.50.2.  We intentionally keep
/// this client independent from ScreenCaptureKit/OCR. CarPlay Route Guidance is
/// the only automatic navigation source: when the adapter feed is stale or
/// unavailable, the HUD returns to Freeride instead of falling back to OCR.
@MainActor
@Observable
final class RouteGuidanceAdapterClient {
    enum SourceKind: String, CaseIterable, Hashable {
        case googleMaps = "Google Maps"
        case appleMaps = "Apple Maps"
        case waze = "Waze"
        case other = "Other"

        var priority: Int {
            switch self {
            case .googleMaps: 300
            case .appleMaps: 200
            case .waze: 100
            case .other: 0
            }
        }

        static func classify(_ raw: String) -> SourceKind {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.contains("google") { return .googleMaps }
            if s.contains("waze") { return .waze }
            if s.contains("apple") || s == "maps" || s.contains("apple maps") { return .appleMaps }
            return .other
        }
    }

    struct ManeuverSnapshot: Codable, Equatable {
        var index: Int
        var description: String
        var type: Int
        var afterRoad: String
        var distanceMeters: Int
        var displayDistanceText: String
        var drivingSide: Int
    }

    /// U2W v8.7 decoded iAP2 0x5204 LaneGuidanceInformation lane record.
    /// Angles remain source-faithful signed degrees so the app can log exactly
    /// what Apple Maps / Google Maps supplied before normalizing to the five
    /// native HudLauncher lane shapes.
    struct LaneSnapshot: Codable, Equatable {
        var index: Int
        var status: Int
        var recommended: Bool
        var angles: [Int]
    }

    struct LaneGuidanceSnapshot: Codable, Equatable {
        var sequence: Int
        // U2W v8.8: 0x5204 TLV1 is a composed guidance-event id, not a
        // route-maneuver index. v8.7 called it maneuverIndex; keep that optional
        // legacy field so older exporters still decode without breaking nav.
        var guidanceEventIndex: Int?
        var maneuverIndex: Int?
        var lanes: [LaneSnapshot]
    }

    /// Per-poll lane state delivered to AppState. This intentionally includes
    /// the current Route Guidance maneuver index even when the 0x5204 payload is
    /// for a future maneuver, allowing AppState to cache first and activate only
    /// when that maneuver actually becomes current.
    struct LiveLaneGuidanceState: Equatable {
        var schemaVersion: Int
        var source: String
        var routeSequence: Int
        var routeState: Int
        var currentManeuverIndex: Int?
        var distanceToManeuverMeters: Int
        var laneGuidanceShowing: Bool
        // U2W v8.8 resolves RouteGuidanceUpdate InfoType 16 against its cached
        // 0x5204 composedGuidanceEventIndex table and publishes the selected id.
        var laneGuidanceIndex: Int?
        var laneSequence: Int?
        var laneGuidanceEventIndex: Int?
        // Legacy v8.7 field retained only for best-effort compatibility.
        var laneManeuverIndex: Int?
        var lanes: [HudCommands.NativeLane]
        var rawSummary: String
    }

    struct Snapshot: Codable, Equatable {
        var version: Int
        var sequence: Int
        var source: String
        var routeState: Int
        var active: Bool
        var currentRoad: String
        var destination: String
        var estimatedArrivalUnixSeconds: Int
        var timeRemainingSeconds: Int
        var distanceRemainingMeters: Int
        var distanceRemainingText: String
        var distanceRemainingUnits: Int
        var distanceToManeuverMeters: Int
        var distanceToManeuverText: String
        var distanceToManeuverUnits: Int
        var currentManeuverIndex: Int?
        var nextManeuverIndex: Int?
        // v90.34.1 accepts the corrected exporter schema when available while
        // remaining compatible with U2W v8.6. In v8.6 a *single* 0x000D list
        // member was accidentally exported as nextManeuverIndex instead of the
        // primary/current index.
        var currentManeuverIndices: [Int]?
        var secondaryCurrentManeuverIndex: Int?
        var maneuverCount: Int
        var laneGuidanceShowing: Bool
        // U2W v8.8: current lane guidance event selected by 0x5201 InfoType 16.
        // Optional so v8.6/v8.7 JSON remains decodable.
        var laneGuidanceIndex: Int?
        // Optional for backwards compatibility with U2W v8.6. JSONDecoder will
        // decode this as nil when the old exporter omits the key entirely.
        var laneGuidance: LaneGuidanceSnapshot?
        var maneuvers: [ManeuverSnapshot]
    }

    private struct TimedSnapshot {
        var snapshot: Snapshot
        var receivedAt: Date
    }

    private let logger: LogManager
    private let navigation: HudNavigationController
    private let endpoint = URL(string: "http://192.168.50.2/cgi-bin/u2wrgd-live.cgi")!
    /// Transport liveness is based on successful HTTP responses, NOT sequence
    /// progression. Apple Maps legitimately holds an unchanged active 0x5201 for
    /// tens of seconds at stoplights and before joining the first routed road.
    private let endpointStaleInterval: TimeInterval = 4.5
    /// v90.35.3.9: a malformed/partial CGI response is a transport fault, not proof
    /// that CarPlay navigation ended. Preserve the last valid guidance long enough
    /// for U2W to recover instead of immediately dropping the physical HUD to Freeride.
    private let transportFailureHoldoverInterval: TimeInterval = 90.0
    /// A HTTP-200 response whose JSON is temporarily malformed proves the U2W
    /// endpoint is still reachable.  Field logs on MLK Drive showed this can last
    /// longer than the old 45 s transport holdover while Google Maps continues the
    /// same route.  Keep the last valid route substantially longer for this narrow
    /// failure mode; only a successfully decoded inactive route is authoritative.
    private let malformedResponseHoldoverInterval: TimeInterval = 180.0
    private let pollInterval: Duration = .milliseconds(750)
    private var pollTask: Task<Void, Never>?
    private var snapshots: [SourceKind: TimedSnapshot] = [:]
    private var lastDeliveredSignature = ""
    private var lastEtaMilliseconds: Int64?
    private var selectedKind: SourceKind?
    private var requestCounter = 0
    private var successCounter = 0
    private var lastSequenceBySource: [SourceKind: Int] = [:]
    private var lastSequenceProgressAtBySource: [SourceKind: Date] = [:]
    private var stagnationConfirmationsBySource: [SourceKind: Int] = [:]
    private var staleSequenceBySource: [SourceKind: Int] = [:]
    // v24.52: Avoid treating repeated HTTP 200 as fresh guidance when the
    // adapter publisher freezes far from a maneuver. Count only actual moving
    // distance while the sequence stays fixed, with stoplight-safe thresholds.
    private var stalledMovingDistanceMetersBySource: [SourceKind: Double] = [:]
    private var lastStalledMotionSampleAtBySource: [SourceKind: Date] = [:]
    private let longStallMinimumAgeSeconds: TimeInterval = 45
    private let longStallMinimumTravelMeters = 150.0
    private var lastEndpointSuccessAt: Date?
    /// v90.35.3.24.13: supplied by AppState from the existing iPhone GPS speed pipeline.
    /// It is used only as corroborating evidence before declaring a successful-HTTP
    /// Route Guidance snapshot stale; speed never substitutes for CarPlay guidance.
    var vehicleSpeedMphProvider: (() -> Int)?
    private let movingStagnationAge: TimeInterval = 10.0
    private let movingStagnationConfirmations = 3
    private let movingStagnationMinimumSpeedMph = 7
    private let movingStagnationNearManeuverMeters = 45
    private var transportHoldoverStartedAt: Date?
    private var inactiveStartedAtBySource: [SourceKind: Date] = [:]
    private let inactiveRouteEndConfirmationInterval: TimeInterval = 12.0
    private var lastValidInstruction: NavigationInstruction?
    private var rerouteAwaitingFreshManeuver = false
    private var rerouteCandidateSignature: String?
    private var rerouteCandidateConfirmations = 0
    private var rerouteCandidateLastSequence: Int?
    private var lastRouteState: Int?
    private var rerouteGraceSource: SourceKind?
    private var rerouteGraceUntil: Date?
    private let rerouteGraceInterval: TimeInterval = 3.0
    private var lastLaneTelemetrySignature = ""

    var onWillActivate: (() -> Void)?
    var onAdapterReachable: (() -> Void)?
    var onRoadContextChanged: ((CarPlayRouteContext?) -> Void)?
    var onLaneGuidanceChanged: ((LiveLaneGuidanceState?) -> Void)?
    // Fired immediately after a native HUD maneuver packet is enqueued. Lane
    // graphics are a separate firmware layer and can be cleared by a maneuver
    // redraw, so AppState reasserts an eligible active lane packet right after.
    var onManeuverDelivered: ((Int?) -> Void)?

    private(set) var running = false
    private(set) var status = "Adapter feed idle"
    private(set) var selectedSource = "—"
    private(set) var currentRoad = "—"
    private(set) var destination = "—"
    private(set) var etaText = "—"
    private(set) var timeRemainingSeconds = 0
    private(set) var routeRoads: [String] = []
    private(set) var distanceToManeuverMeters = 0
    private(set) var distanceToManeuverText = "—"
    private(set) var lastError = ""
    private(set) var lastUpdateAt: Date?
    private(set) var lastSequence = 0

    init(logger: LogManager, navigation: HudNavigationController) {
        self.logger = logger
        self.navigation = navigation
    }

    func start(reason: String) {
        guard pollTask == nil else { return }
        running = true
        status = "Connecting to U2W Route Guidance…"
        logger.log("CARPLAY RGD", "Live adapter polling started reason=\(reason) endpoint=\(endpoint.absoluteString)")
        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.pollOnce()
                try? await Task.sleep(for: self.pollInterval)
            }
        }
    }

    func stop(reason: String) {
        pollTask?.cancel()
        pollTask = nil
        running = false
        snapshots.removeAll()
        lastSequenceBySource.removeAll()
        lastSequenceProgressAtBySource.removeAll()
        stagnationConfirmationsBySource.removeAll()
        // Preserve confirmed stale sequences across a HUD BLE reconnect.
        stalledMovingDistanceMetersBySource.removeAll()
        lastStalledMotionSampleAtBySource.removeAll()
        lastEndpointSuccessAt = nil
        transportHoldoverStartedAt = nil
        inactiveStartedAtBySource.removeAll()
        selectedKind = nil
        lastDeliveredSignature = ""
        lastEtaMilliseconds = nil
        lastValidInstruction = nil
        rerouteAwaitingFreshManeuver = false
        rerouteCandidateSignature = nil
        rerouteCandidateConfirmations = 0
        rerouteCandidateLastSequence = nil
        lastRouteState = nil
        rerouteGraceSource = nil
        rerouteGraceUntil = nil
        lastLaneTelemetrySignature = ""
        onRoadContextChanged?(nil)
        onLaneGuidanceChanged?(nil)
        selectedSource = "—"
        currentRoad = "—"
        destination = "—"
        etaText = "—"
        timeRemainingSeconds = 0
        routeRoads = []
        distanceToManeuverMeters = 0
        distanceToManeuverText = "—"
        status = "Adapter feed stopped"
        navigation.navigationOff(owner: .carPlayAdapter)
        logger.log("CARPLAY RGD", "Live adapter polling stopped reason=\(reason)")
    }

    func refreshNow() {
        Task { @MainActor [weak self] in await self?.pollOnce() }
    }

    private func pollOnce() async {
        requestCounter += 1
        var request = URLRequest(url: endpoint)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 1.5
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            if requestCounter == 1 || requestCounter % 80 == 0 {
                onAdapterReachable?()
            }

            // Decode faults are intentionally handled separately from reachability.
            // A HTTP-200 payload proves the exporter/adapter is present even if one
            // atomic JSON publication was observed mid-write or otherwise malformed.
            do {
                let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
                successCounter += 1
                lastError = ""
                ingest(snapshot, at: Date())
                return
            } catch {
                let now = Date()
                lastError = error.localizedDescription
                if shouldHoldLastActiveRoute(now: now, maximumAge: malformedResponseHoldoverInterval) {
                    if transportHoldoverStartedAt == nil {
                        transportHoldoverStartedAt = now
                        logger.log(
                            "CARPLAY RGD HOLD",
                            "Malformed HTTP-200 Route Guidance payload while active route is retained; holding up to \(Int(malformedResponseHoldoverInterval))s bytes=\(data.count) error=\(error.localizedDescription)"
                        )
                    }
                    status = "Route feed malformed — holding last guidance"
                    if requestCounter <= 3 || requestCounter % 20 == 0 {
                        logger.log(
                            "CARPLAY RGD",
                            "Poll decode failed request=\(requestCounter) during reachable holdover bytes=\(data.count): \(error.localizedDescription)"
                        )
                    }
                    return
                }

                transportHoldoverStartedAt = nil
                status = "U2W route payload invalid — HUD returned to Freeride"
                pruneAndSelect(now: now)
                if requestCounter <= 3 || requestCounter % 20 == 0 {
                    logger.log("CARPLAY RGD", "Poll decode failed request=\(requestCounter): \(error.localizedDescription)")
                }
                return
            }
        } catch {
            let now = Date()
            lastError = error.localizedDescription

            // Network/HTTP failures get a bounded holdover. A decoded inactive
            // payload still exits promptly through ingest(), so extending this does
            // not delay a normal Google Maps route end.
            if shouldHoldLastActiveRoute(now: now, maximumAge: transportFailureHoldoverInterval) {
                if transportHoldoverStartedAt == nil {
                    transportHoldoverStartedAt = now
                    logger.log(
                        "CARPLAY RGD HOLD",
                        "Transport fault while active route is retained; holding last HUD guidance up to \(Int(transportFailureHoldoverInterval))s error=\(error.localizedDescription)"
                    )
                }
                status = "Route feed interrupted — holding last guidance"
                if requestCounter <= 3 || requestCounter % 20 == 0 {
                    logger.log("CARPLAY RGD", "Poll failed request=\(requestCounter) during holdover: \(error.localizedDescription)")
                }
                return
            }

            transportHoldoverStartedAt = nil
            status = "U2W feed unavailable — HUD returned to Freeride"
            pruneAndSelect(now: now)
            if requestCounter <= 3 || requestCounter % 20 == 0 {
                logger.log("CARPLAY RGD", "Poll failed request=\(requestCounter): \(error.localizedDescription)")
            }
        }
    }

    private func shouldHoldLastActiveRoute(now: Date, maximumAge: TimeInterval) -> Bool {
        guard let selectedKind,
              let timed = snapshots[selectedKind],
              timed.snapshot.active,
              timed.snapshot.routeState != 0,
              let lastEndpointSuccessAt else { return false }
        return now.timeIntervalSince(lastEndpointSuccessAt) <= maximumAge
    }

    private func ingest(_ snapshot: Snapshot, at now: Date) {
        let kind = SourceKind.classify(snapshot.source)
        if let started = transportHoldoverStartedAt {
            logger.log(
                "CARPLAY RGD HOLD",
                "Route feed recovered after \(String(format: "%.1f", now.timeIntervalSince(started)))s seq=\(snapshot.sequence) state=\(snapshot.routeState) active=\(snapshot.active ? 1 : 0)"
            )
            transportHoldoverStartedAt = nil
        }
        if snapshot.routeState == 5, kind != .other {
            rerouteGraceSource = kind
            rerouteGraceUntil = now.addingTimeInterval(rerouteGraceInterval)
        }
        lastUpdateAt = now
        lastEndpointSuccessAt = now
        lastSequence = snapshot.sequence
        let progressed = lastSequenceBySource[kind] != snapshot.sequence
        if progressed || lastSequenceProgressAtBySource[kind] == nil {
            if let staleSequence = staleSequenceBySource[kind], staleSequence != snapshot.sequence {
                logger.log(
                    "CARPLAY RGD STALE",
                    "Fresh sequence resumed source=\(kind.rawValue) oldStaleSeq=\(staleSequence) newSeq=\(snapshot.sequence); automatic HUD navigation recovery allowed"
                )
            }
            lastSequenceProgressAtBySource[kind] = now
            stagnationConfirmationsBySource[kind] = 0
            if staleSequenceBySource[kind] != snapshot.sequence { staleSequenceBySource[kind] = nil }
            stalledMovingDistanceMetersBySource[kind] = 0
            lastStalledMotionSampleAtBySource[kind] = now
        }
        lastSequenceBySource[kind] = snapshot.sequence

        // A stalled sequence must remain quarantined even when the car stops.
        // The old code could briefly re-admit a stale maneuver each time the
        // instantaneous speed dropped below 7 mph after declaring it stale.
        if staleSequenceBySource[kind] == snapshot.sequence {
            snapshots.removeValue(forKey: kind)
            pruneAndSelect(now: now)
            status = "Route Guidance frozen — waiting for new adapter sequence"
            return
        }

        // v90.35.3.24.13 regression: the 2026-09-26 Google Maps feed recovered
        // from a short HTTP timeout but then served the same seq=1428 / 15 m Adams
        // Ave snapshot for minutes while GPS showed the vehicle continuing to move.
        // A successful HTTP response is therefore not sufficient liveness evidence.
        // Only declare a snapshot stale when sequence age + near-turn distance +
        // sustained vehicle motion agree. This preserves legitimate unchanged
        // Apple Maps snapshots at stoplights while preventing an obsolete 50-ft
        // maneuver from remaining on the physical HUD indefinitely.
        if kind != .other, snapshot.active, snapshot.routeState == 1, !progressed,
           let progressAt = lastSequenceProgressAtBySource[kind] {
            let sequenceAge = now.timeIntervalSince(progressAt)
            let speedMph = max(0, vehicleSpeedMphProvider?() ?? 0)
            let nearTurn = snapshot.distanceToManeuverMeters > 0 &&
                snapshot.distanceToManeuverMeters <= movingStagnationNearManeuverMeters
            let priorSample = lastStalledMotionSampleAtBySource[kind] ?? now
            let interval = min(1.5, max(0, now.timeIntervalSince(priorSample)))
            lastStalledMotionSampleAtBySource[kind] = now
            if speedMph >= movingStagnationMinimumSpeedMph {
                stalledMovingDistanceMetersBySource[kind, default: 0] += Double(speedMph) * 0.44704 * interval
            }
            let observedMovingDistance = stalledMovingDistanceMetersBySource[kind, default: 0]
            let nearTurnStall = sequenceAge >= movingStagnationAge && nearTurn
            let longTravelStall = sequenceAge >= longStallMinimumAgeSeconds &&
                observedMovingDistance >= longStallMinimumTravelMeters
            if (nearTurnStall || longTravelStall), speedMph >= movingStagnationMinimumSpeedMph {
                let confirmations = (stagnationConfirmationsBySource[kind] ?? 0) + 1
                stagnationConfirmationsBySource[kind] = confirmations
                if confirmations >= movingStagnationConfirmations {
                    let alreadyDeclared = staleSequenceBySource[kind] == snapshot.sequence
                    staleSequenceBySource[kind] = snapshot.sequence
                    snapshots.removeValue(forKey: kind)
                    if !alreadyDeclared {
                        logger.log(
                            "CARPLAY RGD STALE",
                            "DECLARED stale source=\(kind.rawValue) seq=\(snapshot.sequence) age=\(String(format: "%.1f", sequenceAge))s movingDistance=\(Int(observedMovingDistance))m speed=\(speedMph)mph maneuverDistance=\(snapshot.distanceToManeuverMeters)m currentRoad=\(snapshot.currentRoad) action=release-obsolete-HUD-guidance-until-sequence-advances"
                        )
                    }
                    lastError = "Route Guidance sequence stalled while vehicle continued moving"
                    pruneAndSelect(now: now)
                    status = "Route feed stale — waiting for fresh maneuver"
                    return
                }
            } else {
                stagnationConfirmationsBySource[kind] = 0
            }
        } else if progressed {
            stagnationConfirmationsBySource[kind] = 0
        }

        // v90.35.3.24.8: Google Maps can emit a short run of valid state-0 samples
        // while navigation is still active. The 2026-09-23 field capture held state 0
        // for 5.2 s, tripped the old five-second route-end threshold, then returned to
        // a valid state 3 roughly one second later. Hold a previously active route for
        // 12 seconds of continuously decoded inactive state; any genuinely active
        // sample immediately cancels this timer. Transport/malformed holdovers remain
        // substantially longer and unchanged.
        if kind != .other,
           (!snapshot.active || snapshot.routeState == 0),
           let previous = snapshots[kind]?.snapshot,
           previous.active,
           previous.routeState != 0 {
            let started = inactiveStartedAtBySource[kind] ?? now
            inactiveStartedAtBySource[kind] = started
            let elapsed = now.timeIntervalSince(started)
            if elapsed < inactiveRouteEndConfirmationInterval {
                status = "Confirming CarPlay route end…"
                logger.log(
                    "CARPLAY RGD HOLD",
                    "Ignoring transient inactive run source=\(kind.rawValue) seq=\(snapshot.sequence) state=\(snapshot.routeState) elapsed=\(String(format: "%.1f", elapsed))s; holding active HUD guidance for \(Int(inactiveRouteEndConfirmationInterval))s"
                )
                return
            }
            logger.log(
                "CARPLAY RGD HOLD",
                "Confirmed route inactive after \(String(format: "%.1f", elapsed))s continuous state=\(snapshot.routeState) source=\(kind.rawValue)"
            )
            inactiveStartedAtBySource[kind] = nil
        } else if snapshot.active && snapshot.routeState != 0 {
            inactiveStartedAtBySource[kind] = nil
        }

        // Every successful HTTP response proves that the adapter/runtime is alive.
        // An unchanged sequence simply means the route state did not change.
        snapshots[kind] = TimedSnapshot(snapshot: snapshot, receivedAt: now)
        pruneAndSelect(now: now)
    }

    private func pruneAndSelect(now: Date) {
        snapshots = snapshots.filter { _, timed in
            now.timeIntervalSince(timed.receivedAt) <= endpointStaleInterval
        }

        let candidates = snapshots.compactMap { kind, timed -> (SourceKind, TimedSnapshot)? in
            // Adapter-only policy: only the three requested CarPlay navigation
            // sources are eligible for automatic HUD ownership. A brief routeState
            // 0 is retained only when it follows an observed same-source state 5
            // reroute; ordinary route teardown state 0 still exits Navigation.
            let inRerouteGrace = rerouteGraceSource == kind &&
                (rerouteGraceUntil.map { now <= $0 } ?? false)
            guard kind != .other,
                  (timed.snapshot.active && timed.snapshot.routeState != 0 || inRerouteGrace) else { return nil }
            return (kind, timed)
        }
        .sorted { lhs, rhs in
            if lhs.0.priority != rhs.0.priority { return lhs.0.priority > rhs.0.priority }
            return lhs.1.receivedAt > rhs.1.receivedAt
        }

        guard let winner = candidates.first else {
            if selectedKind != nil {
                logger.log("CARPLAY RGD", "No reachable active Route Guidance source; releasing adapter ownership")
            }
            selectedKind = nil
            selectedSource = "—"
            currentRoad = "—"
            destination = "—"
            etaText = "—"
            timeRemainingSeconds = 0
            routeRoads = []
            distanceToManeuverMeters = 0
            distanceToManeuverText = "—"
            lastDeliveredSignature = ""
            lastEtaMilliseconds = nil
            lastValidInstruction = nil
            rerouteAwaitingFreshManeuver = false
            rerouteCandidateSignature = nil
            rerouteCandidateConfirmations = 0
            rerouteCandidateLastSequence = nil
            lastRouteState = nil
            rerouteGraceSource = nil
            rerouteGraceUntil = nil
            lastLaneTelemetrySignature = ""
            onRoadContextChanged?(nil)
            onLaneGuidanceChanged?(nil)
            navigation.navigationOff(owner: .carPlayAdapter)
            status = lastError.isEmpty ? "Waiting for active CarPlay route — HUD stays in Freeride" : "U2W feed unavailable — HUD returned to Freeride"
            return
        }

        let kind = winner.0
        let timed = winner.1
        let snapshot = timed.snapshot
        let sourceChanged = selectedKind != kind
        if sourceChanged {
            logger.log(
                "CARPLAY RGD SOURCE",
                "Selected \(kind.rawValue) from live candidates; priority Google Maps > Apple Maps > Waze"
            )
            selectedKind = kind
            lastDeliveredSignature = ""
            lastEtaMilliseconds = nil
            lastValidInstruction = nil
            rerouteAwaitingFreshManeuver = false
            rerouteCandidateSignature = nil
            rerouteCandidateConfirmations = 0
            rerouteCandidateLastSequence = nil
            lastRouteState = nil
            if rerouteGraceSource != kind {
                rerouteGraceSource = nil
                rerouteGraceUntil = nil
            }
        }

        selectedSource = kind == .other ? (snapshot.source.isEmpty ? "Other" : snapshot.source) : kind.rawValue
        currentRoad = snapshot.currentRoad.isEmpty ? "—" : snapshot.currentRoad
        destination = snapshot.destination.isEmpty ? "—" : snapshot.destination
        timeRemainingSeconds = max(0, snapshot.timeRemainingSeconds)
        routeRoads = Self.uniqueRouteRoads(from: snapshot)
        distanceToManeuverMeters = max(0, snapshot.distanceToManeuverMeters)
        distanceToManeuverText = displayDistance(snapshot)
        status = "Live Route Guidance • \(selectedSource) • seq \(snapshot.sequence)"

        let primaryManeuver = primaryCurrentManeuver(in: snapshot)
        let nextRoad = primaryManeuver?.afterRoad.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        onRoadContextChanged?(
            CarPlayRouteContext(
                source: selectedSource,
                sequence: snapshot.sequence,
                routeState: snapshot.routeState,
                currentRoad: snapshot.currentRoad,
                nextRoad: nextRoad,
                distanceToManeuverMeters: max(0, snapshot.distanceToManeuverMeters),
                receivedAt: timed.receivedAt
            )
        )

        // Publish lane telemetry on every selected-source poll. AppState uses the
        // repeated distance value to implement the configurable Near-turn gate,
        // while lane sequence/signature deduping prevents unnecessary BLE resets.
        publishLiveLaneGuidance(snapshot, source: selectedSource)

        let enteredReroute = snapshot.routeState == 5 && lastRouteState != 5
        let exitedReroute = snapshot.routeState != 5 && lastRouteState == 5
        if enteredReroute {
            rerouteGraceSource = kind
            rerouteGraceUntil = now.addingTimeInterval(rerouteGraceInterval)
            rerouteAwaitingFreshManeuver = true
            rerouteCandidateSignature = nil
            rerouteCandidateConfirmations = 0
            rerouteCandidateLastSequence = nil
            logger.log(
                "CARPLAY RGD REROUTE",
                "Entered rerouting state seq=\(snapshot.sequence); holding last valid HUD maneuver until a fresh current-maneuver record stabilizes"
            )
        }
        if exitedReroute {
            rerouteAwaitingFreshManeuver = true
            rerouteCandidateSignature = nil
            rerouteCandidateConfirmations = 0
            rerouteCandidateLastSequence = nil
            logger.log(
                "CARPLAY RGD REROUTE",
                "Left explicit rerouting state seq=\(snapshot.sequence) state=\(snapshot.routeState); preserving HUD through 5→0→3→1 transition while waiting for two progressive snapshots of the new current maneuver"
            )
        }
        lastRouteState = snapshot.routeState

        let resolvedInstruction = makeInstruction(snapshot)
        let instruction: NavigationInstruction?
        if snapshot.routeState == 5 {
            // During rerouting, 0x5201 and the most recent 0x5202 table can be
            // temporarily out of phase. Never jump to an old/future table entry.
            instruction = lastValidInstruction
        } else if rerouteAwaitingFreshManeuver {
            if snapshot.routeState == 0 || snapshot.routeState == 3 {
                instruction = lastValidInstruction
            } else if let resolvedInstruction {
                let candidateSignature = instructionIdentity(resolvedInstruction, snapshot: snapshot)
                if rerouteCandidateLastSequence != snapshot.sequence {
                    if rerouteCandidateSignature == candidateSignature {
                        rerouteCandidateConfirmations += 1
                    } else {
                        rerouteCandidateSignature = candidateSignature
                        rerouteCandidateConfirmations = 1
                    }
                    rerouteCandidateLastSequence = snapshot.sequence
                }
                if rerouteCandidateConfirmations >= 2 {
                    rerouteAwaitingFreshManeuver = false
                    rerouteGraceSource = nil
                    rerouteGraceUntil = nil
                    lastValidInstruction = resolvedInstruction
                    instruction = resolvedInstruction
                    logger.log(
                        "CARPLAY RGD REROUTE",
                        "Accepted recalculated current maneuver after \(rerouteCandidateConfirmations) progressive snapshots seq=\(snapshot.sequence) signature=\(candidateSignature)"
                    )
                } else {
                    instruction = lastValidInstruction
                }
            } else {
                instruction = lastValidInstruction
            }
        } else if let resolvedInstruction {
            lastValidInstruction = resolvedInstruction
            instruction = resolvedInstruction
        } else {
            // Missing/0xFFFF current index means the route table is in a short
            // transitional state. Hold the last valid maneuver instead of falling
            // back to maneuver[0], which can belong to the previous route.
            instruction = lastValidInstruction
        }

        guard let instruction else {
            status = "Live Route Guidance • \(selectedSource) • waiting for current maneuver"
            logger.log(
                "CARPLAY RGD HUD",
                "No usable current maneuver for seq=\(snapshot.sequence) primary=\(primaryCurrentIndex(in: snapshot).map(String.init) ?? "nil") exportedCurrent=\(snapshot.currentManeuverIndex.map(String.init) ?? "nil") exportedSecond=\(snapshot.nextManeuverIndex.map(String.init) ?? "nil"); HUD remains Freeride until a valid maneuver arrives"
            )
            return
        }

        if !navigation.navigationActive || navigation.feedOwner != .carPlayAdapter || sourceChanged {
            onWillActivate?()
            navigation.navigationOn(owner: .carPlayAdapter)
        } else {
            navigation.assurePhysicalNavigationMode(
                owner: .carPlayAdapter,
                reason: "live Route Guidance heartbeat seq=\(snapshot.sequence)",
                minimumInterval: 8.0
            )
        }

        let arrivalMs = calculatedArrivalMilliseconds(snapshot)
        if let arrivalMs {
            etaText = Self.formatETA(milliseconds: arrivalMs)
            if shouldSendETA(arrivalMs) {
                navigation.sendETA(arrivalTimeMilliseconds: arrivalMs, owner: .carPlayAdapter)
                lastEtaMilliseconds = arrivalMs
            }
        } else {
            etaText = "—"
        }

        let signature = [
            selectedSource,
            "\(snapshot.sequence)",
            instruction.maneuver.rawValue,
            "\(instruction.distanceMeters)",
            instruction.primaryText,
            instruction.streetName,
            instruction.displayDistanceText
        ].joined(separator: "|")

        // RouteGuidanceUpdate is normally ~1 Hz. Sequence changes are useful for
        // freshness, but avoid spending BLE bandwidth if every HUD-visible field
        // is identical to the previous instruction.
        let visibleSignature = [
            selectedSource,
            instruction.maneuver.rawValue,
            "\(instruction.distanceMeters)",
            instruction.primaryText,
            instruction.streetName,
            instruction.currentStreet
        ].joined(separator: "|")

        if visibleSignature != lastDeliveredSignature {
            navigation.current = instruction
            navigation.sendCurrent(owner: .carPlayAdapter)
            onManeuverDelivered?(primaryCurrentIndex(in: snapshot))
            lastDeliveredSignature = visibleSignature
            logger.log(
                "CARPLAY RGD HUD",
                "source=\(selectedSource) seq=\(snapshot.sequence) routeState=\(snapshot.routeState) primary=\(primaryCurrentIndex(in: snapshot).map(String.init) ?? "nil") exportedCurrent=\(snapshot.currentManeuverIndex.map(String.init) ?? "nil") exportedSecond=\(snapshot.nextManeuverIndex.map(String.init) ?? "nil") maneuver=\(instruction.maneuver.label) distance=\(instruction.distanceMeters)m display=\(instruction.displayDistanceText) street=\(instruction.streetName) eta=\(etaText) signature=\(signature)"
            )
        }
    }

    /// Rebuild the physical HUD Navigation presentation from the currently
    /// selected live CarPlay snapshot without changing route ownership. Used after
    /// a HUD firmware/session reset, where the iPhone can keep receiving fresh
    /// Route Guidance while the physical HUD has fallen back to Freeride.
    func reassertPhysicalHUD(reason: String) {
        guard let selectedKind,
              let timed = snapshots[selectedKind],
              timed.snapshot.active,
              timed.snapshot.routeState != 0,
              navigation.navigationActive,
              navigation.feedOwner == .carPlayAdapter,
              let instruction = lastValidInstruction else {
            logger.log("CARPLAY RGD RESYNC", "No active selected guidance to reassert reason=\(reason)")
            return
        }

        let snapshot = timed.snapshot
        onWillActivate?()
        navigation.reassertNavigationMode(owner: .carPlayAdapter, reason: reason, delayed: true)
        if let arrivalMs = calculatedArrivalMilliseconds(snapshot) {
            navigation.sendETA(arrivalTimeMilliseconds: arrivalMs, owner: .carPlayAdapter)
            lastEtaMilliseconds = arrivalMs
        }
        navigation.current = instruction
        navigation.sendCurrent(owner: .carPlayAdapter)
        publishLiveLaneGuidance(snapshot, source: selectedSource)
        onManeuverDelivered?(primaryCurrentIndex(in: snapshot))
        lastDeliveredSignature = ""
        logger.log(
            "CARPLAY RGD RESYNC",
            "Reasserted Navigation mode + ETA + maneuver + lanes from source=\(selectedSource) seq=\(snapshot.sequence) reason=\(reason)"
        )
    }

    private func publishLiveLaneGuidance(_ snapshot: Snapshot, source: String) {
        let lane = snapshot.laneGuidance
        let native = lane.map(Self.normalizedNativeLanes) ?? []
        let rawSummary = lane?.lanes
            .sorted(by: { $0.index < $1.index })
            .map { item in
                let angles = item.angles.map(String.init).joined(separator: ",")
                return "#\(item.index){status=\(item.status),recommended=\(item.recommended ? 1 : 0),angles=[\(angles)]}"
            }
            .joined(separator: " ") ?? "none"

        let state = LiveLaneGuidanceState(
            schemaVersion: snapshot.version,
            source: source,
            routeSequence: snapshot.sequence,
            routeState: snapshot.routeState,
            currentManeuverIndex: primaryCurrentIndex(in: snapshot),
            distanceToManeuverMeters: max(0, snapshot.distanceToManeuverMeters),
            laneGuidanceShowing: snapshot.laneGuidanceShowing,
            laneGuidanceIndex: snapshot.laneGuidanceIndex,
            laneSequence: lane?.sequence,
            laneGuidanceEventIndex: lane?.guidanceEventIndex,
            laneManeuverIndex: lane?.maneuverIndex,
            lanes: native,
            rawSummary: rawSummary
        )
        onLaneGuidanceChanged?(state)

        let telemetrySignature = [
            source,
            "route=\(snapshot.sequence)",
            "current=\(state.currentManeuverIndex.map(String.init) ?? "nil")",
            "showing=\(snapshot.laneGuidanceShowing ? 1 : 0)",
            "laneIndex=\(snapshot.laneGuidanceIndex.map(String.init) ?? "nil")",
            "laneSeq=\(lane?.sequence ?? -1)",
            "laneEvent=\(lane.flatMap(\.guidanceEventIndex).map(String.init) ?? "nil")",
            "laneManeuverLegacy=\(lane.flatMap(\.maneuverIndex).map(String.init) ?? "nil")",
            "native=\(native.map { String($0.wireValue) }.joined(separator: ","))"
        ].joined(separator: "|")
        if telemetrySignature != lastLaneTelemetrySignature {
            lastLaneTelemetrySignature = telemetrySignature
            logger.log(
                "CARPLAY LANE RX",
                "schema=\(snapshot.version) source=\(source) routeSeq=\(snapshot.sequence) routeState=\(snapshot.routeState) current=\(state.currentManeuverIndex.map(String.init) ?? "nil") distance=\(state.distanceToManeuverMeters)m showing=\(snapshot.laneGuidanceShowing) laneIndex=\(snapshot.laneGuidanceIndex.map(String.init) ?? "nil") laneSeq=\(lane.map { String($0.sequence) } ?? "nil") laneEvent=\(lane.flatMap(\.guidanceEventIndex).map(String.init) ?? "nil") laneManeuverLegacy=\(lane.flatMap(\.maneuverIndex).map(String.init) ?? "nil") native=[\(native.map { String($0.wireValue) }.joined(separator: ","))] raw=\(rawSummary)"
            )
        }
    }

    /// Normalize a CarPlay lane's one-or-more signed direction angles into the
    /// five shapes implemented by stock HudLauncher. The physical v8.4-v8.6
    /// captures use -90/-45/0/+45/+90; wider future values are conservatively
    /// bucketed by direction and can never disrupt the normal maneuver feed.
    nonisolated static func nativeLaneType(for angles: [Int]) -> HudCommands.NativeLaneType? {
        guard !angles.isEmpty else { return nil }
        var hasLeft = false
        var hasStraight = false
        var hasRight = false
        for angle in angles {
            if angle <= -23 { hasLeft = true }
            else if angle >= 23 { hasRight = true }
            else { hasStraight = true }
        }

        // Stock firmware has no left+right/fork glyph. Straight is the safest
        // neutral representation for that theoretical shape.
        if hasLeft && hasRight { return .straight }
        if hasLeft && hasStraight { return .straightLeft }
        if hasRight && hasStraight { return .straightRight }
        if hasLeft { return .left }
        if hasRight { return .right }
        if hasStraight { return .straight }
        return nil
    }

    nonisolated static func normalizedNativeLanes(_ guidance: LaneGuidanceSnapshot) -> [HudCommands.NativeLane] {
        guidance.lanes
            .sorted(by: { $0.index < $1.index })
            .compactMap { lane in
                guard let type = nativeLaneType(for: lane.angles) else { return nil }
                return HudCommands.NativeLane(
                    type: type,
                    recommended: lane.recommended || lane.status == 2
                )
            }
    }

    private func sanitizedCurrentIndex(_ index: Int?) -> Int? {
        guard let index, index >= 0, index < 0xFFFF else { return nil }
        return index
    }

    /// CarPlay field 0x000D is a *list of currently relevant maneuver indexes*.
    /// The first valid element is the primary HUD maneuver. U2W v8.6 contains one
    /// exporter bug: when that list contains exactly one UInt16, it is written to
    /// `nextManeuverIndex` and `currentManeuverIndex` is null. That is the dominant
    /// normal shape for both Google Maps and Apple Maps, so refusing the second
    /// field in that one specific schema shape made Google stay in Freeride and
    /// made Apple hold an old maneuver indefinitely.
    ///
    /// Prefer the corrected array schema when a future exporter supplies it, then
    /// the legacy primary field, and finally apply the v8.6 single-index compatibility
    /// shim only when the exported primary is absent. If both legacy fields exist,
    /// the second remains secondary and is never promoted.
    private func primaryCurrentIndex(in snapshot: Snapshot) -> Int? {
        if let indexes = snapshot.currentManeuverIndices {
            for index in indexes {
                if let valid = sanitizedCurrentIndex(index) { return valid }
            }
        }
        if let current = sanitizedCurrentIndex(snapshot.currentManeuverIndex) {
            return current
        }
        guard snapshot.currentManeuverIndex == nil,
              let legacySingle = sanitizedCurrentIndex(snapshot.nextManeuverIndex),
              snapshot.maneuvers.contains(where: { $0.index == legacySingle }) else {
            return nil
        }
        return legacySingle
    }

    private func primaryCurrentManeuver(in snapshot: Snapshot) -> ManeuverSnapshot? {
        guard let index = primaryCurrentIndex(in: snapshot) else { return nil }
        return snapshot.maneuvers.first(where: { $0.index == index })
    }

    private func instructionIdentity(_ instruction: NavigationInstruction, snapshot: Snapshot) -> String {
        [
            primaryCurrentIndex(in: snapshot).map(String.init) ?? "nil",
            instruction.maneuver.rawValue,
            instruction.primaryText,
            instruction.streetName,
            instruction.currentStreet
        ].joined(separator: "|")
    }

    /// Resolve the HUD maneuver distance without treating a legitimate CarPlay
    /// zero as "missing". Apple Maps can advance to a destination placeholder
    /// whose maneuver-table distance remains stale (observed: 1931 m / 1.2 mi)
    /// while the live Route Guidance fields explicitly report 0.
    ///
    /// The maneuver-table value remains a compatibility fallback only when the
    /// live numeric field is zero *and* CarPlay exported no display-distance
    /// text, which is the ambiguous/missing-data shape seen in older captures.
    nonisolated static func resolvedManeuverDistanceMeters(
        snapshot: Snapshot,
        maneuver: ManeuverSnapshot
    ) -> Int {
        let liveMeters = max(0, snapshot.distanceToManeuverMeters)
        let liveText = snapshot.distanceToManeuverText
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let routeExplicitlyArrived =
            snapshot.routeState == 2 &&
            snapshot.distanceRemainingMeters == 0 &&
            snapshot.timeRemainingSeconds == 0

        if routeExplicitlyArrived {
            return 0
        }

        if snapshot.distanceToManeuverMeters > 0 || !liveText.isEmpty {
            return liveMeters
        }

        return max(0, maneuver.distanceMeters)
    }

    /// Apple Maps may replace the real "Arrive at <destination>" maneuver with
    /// a blank destination placeholder at the end of a route. Prefer the route
    /// destination for that placeholder instead of falling back to currentRoad.
    nonisolated static func resolvedManeuverStreet(
        snapshot: Snapshot,
        maneuver: ManeuverSnapshot,
        mapped: HudManeuver
    ) -> String {
        let afterRoad = maneuver.afterRoad.trimmingCharacters(in: .whitespacesAndNewlines)
        if !afterRoad.isEmpty {
            return afterRoad
        }

        let description = maneuver.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty {
            return description
        }

        if mapped == .destination {
            let destination = snapshot.destination.trimmingCharacters(in: .whitespacesAndNewlines)
            if !destination.isEmpty {
                return destination
            }
        }

        return snapshot.currentRoad
    }

    private func makeInstruction(_ snapshot: Snapshot) -> NavigationInstruction? {
        guard let maneuver = primaryCurrentManeuver(in: snapshot) else { return nil }

        let mapped = Self.mapManeuverType(maneuver.type)
        let street = Self.resolvedManeuverStreet(
            snapshot: snapshot,
            maneuver: maneuver,
            mapped: mapped
        )
        let primary = Self.primaryText(for: maneuver.type, description: maneuver.description, street: street)

        return NavigationInstruction(
            maneuver: mapped,
            distanceMeters: Self.resolvedManeuverDistanceMeters(
                snapshot: snapshot,
                maneuver: maneuver
            ),
            primaryText: primary,
            streetName: street,
            displayDistanceText: displayDistance(snapshot),
            currentStreet: snapshot.currentRoad,
            sourceDescription: maneuver.description,
            exitNumber: Self.roundaboutExit(for: maneuver.type)
        )
    }

    private func calculatedArrivalMilliseconds(_ snapshot: Snapshot) -> Int64? {
        // iAP2 exposes both an absolute ETA and TimeRemainingToDestination. Use
        // the absolute phone-provided ETA when present so a cached delta field
        // cannot drift between polls. If it is absent, match the original HUDWAY
        // implementation exactly: ETA = current time + remaining seconds.
        if snapshot.estimatedArrivalUnixSeconds > 1_000_000_000 {
            return Int64(snapshot.estimatedArrivalUnixSeconds) * 1000
        }
        if snapshot.timeRemainingSeconds > 0 && snapshot.timeRemainingSeconds < 7 * 24 * 3600 {
            let now = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
            return now + Int64(snapshot.timeRemainingSeconds) * 1000
        }
        return nil
    }

    private func shouldSendETA(_ value: Int64) -> Bool {
        guard let previous = lastEtaMilliseconds else { return true }
        return abs(value - previous) >= 15_000
    }

    private func displayDistance(_ snapshot: Snapshot) -> String {
        let raw = snapshot.distanceToManeuverText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        // Captured CarPlay display-unit values on this U.S. route: 1=miles,
        // 4=feet.  Keep unknown units numeric-data-safe by returning raw text.
        switch snapshot.distanceToManeuverUnits {
        case 1: return raw.contains(" ") ? raw : "\(raw) mi"
        case 4: return raw.contains(" ") ? raw : "\(raw) ft"
        default: return raw
        }
    }

    private static func uniqueRouteRoads(from snapshot: Snapshot) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        let candidates = [snapshot.currentRoad] + snapshot.maneuvers.flatMap { [$0.afterRoad, $0.description] }
        for raw in candidates {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !seen.contains(value) else { continue }
            let lower = value.lowercased()
            guard !lower.hasPrefix("turn "), !lower.hasPrefix("keep "), !lower.hasPrefix("toward ") else { continue }
            seen.insert(value)
            output.append(value)
        }
        return output
    }

    private static func formatETA(milliseconds: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000.0)
        return d.formatted(date: .omitted, time: .shortened)
    }

    /// Apple's CPManeuverType raw-value map (0...53) collapsed into the native
    /// HUDWAY maneuver vocabulary.
    private static func mapManeuverType(_ type: Int) -> HudManeuver {
        switch type {
        case 1, 20: return .left
        case 2, 21: return .right
        case 3, 5, 11: return .straight
        case 4, 18, 19, 26: return .uTurn
        case 6, 7, 28...46: return .roundabout
        case 8: return .exitRight
        case 9: return .keepRight
        case 10, 12, 24, 25, 27: return .destination
        case 13, 52: return .keepLeft
        case 14, 53: return .keepRight
        case 22: return .exitLeft
        case 23: return .exitRight
        case 47: return .sharpLeft
        case 48: return .sharpRight
        case 49: return .slightLeft
        case 50: return .slightRight
        case 51: return .straight
        default: return .straight
        }
    }

    private static func primaryText(for type: Int, description: String, street: String) -> String {
        let label: String
        switch mapManeuverType(type) {
        case .straight: label = type == 11 ? "Start route" : "Continue"
        case .slightRight: label = "Slight right"
        case .right: label = "Turn right"
        case .sharpRight: label = "Sharp right"
        case .slightLeft: label = "Slight left"
        case .left: label = "Turn left"
        case .sharpLeft: label = "Sharp left"
        case .uTurn: label = "Make a U-turn"
        case .keepRight: label = "Keep right"
        case .keepLeft: label = "Keep left"
        case .exitRight: label = "Take exit right"
        case .exitLeft: label = "Take exit left"
        case .roundabout:
            if let exit = roundaboutExit(for: type) { label = "Roundabout • exit \(exit)" }
            else { label = "Roundabout" }
        case .destination: label = "Arrive at destination"
        }
        if !description.isEmpty, description.lowercased().contains("toward") { return "\(label) \(description)" }
        return label
    }

    private static func roundaboutExit(for type: Int) -> Int? {
        guard (28...46).contains(type) else { return nil }
        return type - 27
    }
}
