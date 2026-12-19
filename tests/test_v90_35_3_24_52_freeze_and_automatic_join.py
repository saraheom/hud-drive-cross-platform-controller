"""v24.52 source contracts for December 18 frozen-route and late-adapter cases."""
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
NAV = (ROOT / 'ios/HUDController/Navigation/RouteGuidanceAdapterClient.swift').read_text()
APP = (ROOT / 'ios/HUDController/App/AppState.swift').read_text()

def test_far_turn_freeze_needs_both_time_and_motion():
    assert 'longStallMinimumAgeSeconds: TimeInterval = 45' in NAV
    assert 'longStallMinimumTravelMeters = 150.0' in NAV
    assert 'observedMovingDistance >= longStallMinimumTravelMeters' in NAV
    assert 'sequenceAge >= longStallMinimumAgeSeconds' in NAV
    assert 'speedMph >= movingStagnationMinimumSpeedMph' in NAV

def test_stale_latch_cannot_be_readmitted_when_car_stops():
    assert 'if staleSequenceBySource[kind] == snapshot.sequence {' in NAV
    assert 'snapshots.removeValue(forKey: kind)' in NAV
    assert 'Route Guidance frozen — waiting for new adapter sequence' in NAV

def test_genuine_new_sequence_recovers_automatically():
    assert 'if progressed || lastSequenceProgressAtBySource[kind] == nil {' in NAV
    assert 'staleSequenceBySource[kind] = nil' in NAV
    assert 'stalledMovingDistanceMetersBySource[kind] = 0' in NAV
    assert 'Fresh sequence resumed source=' in NAV

def test_never_ready_has_independent_monitor():
    assert 'self.startHUDU2WPendingSessionMonitor()' in APP
    assert 'private func startHUDU2WPendingSessionMonitor() {' in APP
    assert 'Date().timeIntervalSince(startedAt) >= 48' in APP
    assert 'consecutiveReachableChecks >= 2' in APP
    assert 'self.scheduleHUDU2WDisplayHealthRecovery(reason:' in APP

def test_initial_monitor_avoids_unneeded_mode_churn():
    assert 'if self.hudU2WCurrentSessionWasReady { return }' in APP
    assert 'if relay.currentSessionReady {' in APP
    assert 'self.startHUDU2WDisplayHealthMonitor()' in APP
    assert 'let ingressReady = self.hudU2WFrameRelay.connected' in APP
    assert 'relay.sessionID == "—" || !ingressReady' in APP
    assert 'self.hudU2WDisplayRecoveryCount >= 2' in APP

def test_monitor_cancelled_on_bluetooth_loss_and_manual_stop():
    assert APP.count('hudU2WPendingSessionMonitorTask?.cancel()') >= 4
    assert 'self.hudU2WPendingSessionMonitorTask = nil' in APP
    assert 'hudU2WPendingSessionMonitorTask = nil' in APP


def test_completed_viewer_kick_handle_does_not_block_never_ready_recovery():
    # The existing prime routine does not nil its task handle on completion.
    # A nonnil guard here would make this new monitor permanently ineffective.
    monitor = APP.split('private func startHUDU2WPendingSessionMonitor() {', 1)[1].split('private func startHUDU2WDisplayHealthMonitor()', 1)[0]
    assert 'self.hudU2WKivicKickTask == nil' not in monitor
