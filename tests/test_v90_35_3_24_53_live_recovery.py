"""Source contracts for the Dec 19 regression. Device behavior requires iOS."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / 'ios/HUDController'
VIDEO = (ROOT/'MapMode/U2WMainVideoClient.swift').read_text()
APP = (ROOT/'App/AppState.swift').read_text()

def test_live_idr_cancels_history_before_decoder_submission():
    block = VIDEO.split('if accepted.kind == .idr, inPlaceBootstrapRequested',1)[1]
    assert block.index('startsIDR(accepted.data)') < block.index('onLiveHistoryWinner?(historyID)') < block.index('decoder.consume(accepted.data)')
    assert 'self.historyID == id' in VIDEO and 'startupSnapshotFetchTask?.cancel()' in VIDEO

def test_live_bridge_is_not_fed_twice_on_failure():
    assert 'source: "live-during-history"' in VIDEO
    assert VIDEO.count('if !inPlace { self.feedStartupBytes(bridge') == 2
    assert 'if !alreadyConsumed { self.feedStartupBytes(bridge' in VIDEO
    assert 'manual-color-lifecycle-preserved' not in VIDEO

def test_progress_and_diagnostic_export():
    assert 'bytesAreFresh, !slicesRecent' in VIDEO
    assert 'bytes_without_slice_progress' in VIDEO
    assert 'LiveMap_Diagnostic_v90.35.3.24.53_' in (ROOT/'MapMode/LiveMapDiagnosticRecorder.swift').read_text()
    assert 'LiveMapRecoveryPolicy.canReplayColorHistory(probe.stats)' in VIDEO

def test_restart_uses_known_adapter_before_verifying_new_jpeg():
    block = APP.split('private func scheduleHUDU2WDisplayHealthRecovery',1)[1]
    assert block.index('u2whud-start.cgi') < block.index('guard self.hudU2WFrameRelay.sentFrameCount > sentBefore') < block.index('HudCommands.kivicMode(6)')
    assert 'Self.recognizesHUDRelay(text)' in APP
    assert 'for checkpoint in 1...8' in block
