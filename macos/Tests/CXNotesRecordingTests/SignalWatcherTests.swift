import XCTest
@testable import CXNotesRecording

/// Port of services/signalWatcher.test.js. ROOM is the peak a MacBook Pro's
/// built-in mic produces in an EMPTY room (2084, measured 2026-08-14); speech
/// ran 146-441 per poll. The ranges overlap, which is why the watcher does not
/// try to tell talking from a room.
final class SignalWatcherTests: XCTestCase {
    let SPEECH = 8000, ROOM = 2084, SILENCE = 0

    final class Harness {
        var verdicts: [SignalDeadVerdict] = []
        var now: Double = 1000
        var watcher: SignalWatcher!
        init(mode: RecordingMode = .dual) {
            watcher = SignalWatcher(mode: mode, requiredDeadMs: 45000,
                                    onDead: { [unowned self] in self.verdicts.append($0) },
                                    now: { [unowned self] in self.now })
        }
        func poll(_ peaks: (Int) -> (Int?, Int?), _ count: Int = 1) {
            for i in 0..<count {
                let (s, m) = peaks(i)
                watcher.update(system: s, mic: m)
                now += 150
            }
        }
    }

    func talking(_ system: Int?) -> (Int) -> (Int?, Int?) {
        { [SPEECH, ROOM] i in (system, i % 2 == 0 ? SPEECH : ROOM) }
    }

    func testReplaysAug13Shape() {
        let h = Harness(); h.poll(talking(SILENCE), 800)
        XCTAssertEqual(h.verdicts.count, 1)
        XCTAssertEqual(h.verdicts[0].track, "system")
    }

    func testFiresOnlyOnce() {
        let h = Harness(); h.poll(talking(SILENCE), 4000)
        XCTAssertEqual(h.verdicts.count, 1)
    }

    func testWaitsOutFullWindow() {
        let h = Harness()
        h.poll(talking(SILENCE), 100)
        XCTAssertEqual(h.verdicts.count, 0)
        h.poll(talking(SILENCE), 700)
        XCTAssertEqual(h.verdicts.count, 1)
    }

    func testWorkingSystemNeverFlagged() {
        let h = Harness(); h.poll(talking(SPEECH), 4000)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testEarlyBurstClearsSuspicion() {
        let h = Harness()
        h.poll({ [SPEECH] _ in (SPEECH, SPEECH) }, 5)
        h.poll(talking(SILENCE), 4000)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testSilenceOnBothTracksIsNotEvidence() {
        let h = Harness(); h.poll({ [SILENCE] _ in (SILENCE, SILENCE) }, 4000)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testUnreadableSystemNeverSilent() {
        let h = Harness(); h.poll(talking(nil), 4000)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testSystemOnlyNeverFires() {
        let h = Harness(mode: .system); h.poll({ [SILENCE] _ in (SILENCE, nil) }, 4000)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testStrayLSBIsNotSignal() {
        let h = Harness(); h.poll(talking(SignalWatcher.defaultSignalThreshold), 800)
        XCTAssertEqual(h.verdicts.count, 1)
    }

    func testJustAboveThresholdIsSignal() {
        let h = Harness(); h.poll(talking(SignalWatcher.defaultSignalThreshold + 1), 800)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testRearmClearsVerdictAndClock() {
        let h = Harness()
        h.poll(talking(SILENCE), 800)
        XCTAssertEqual(h.verdicts.count, 1)
        h.watcher.rearm()
        XCTAssertFalse(h.watcher.isDead())
        h.poll(talking(SILENCE), 100)
        XCTAssertEqual(h.verdicts.count, 1)
        h.poll(talking(SILENCE), 700)
        XCTAssertEqual(h.verdicts.count, 2)
    }

    func testRearmKeepsMicEvidence() {
        let h = Harness(); h.poll(talking(SILENCE), 800); h.watcher.rearm()
        XCTAssertTrue(h.watcher.micHasSignal)
    }

    func testRearmCanWidenWindow() {
        let h = Harness()
        h.poll(talking(SILENCE), 800)
        XCTAssertEqual(h.verdicts.count, 1)
        h.watcher.rearm(requiredDeadMs: SignalWatcher.defaultEscalationMs)
        h.poll(talking(SILENCE), 1000)
        XCTAssertEqual(h.verdicts.count, 1)
        h.poll(talking(SILENCE), 1100)
        XCTAssertEqual(h.verdicts.count, 2)
    }

    func testRestartThatWorksClearsForGood() {
        let h = Harness(); h.poll(talking(SILENCE), 800); h.watcher.rearm()
        h.poll(talking(SPEECH), 4000)
        XCTAssertEqual(h.verdicts.count, 1)
        XCTAssertFalse(h.watcher.isDead())
    }

    func testNoTimeCountedBeforeFirstPoll() {
        let h = Harness()
        h.now += 60000
        h.watcher.update(system: SILENCE, mic: ROOM)
        h.watcher.update(system: SILENCE, mic: SPEECH)
        XCTAssertEqual(h.verdicts.count, 0)
    }

    func testUnreadablePollsPauseWindow() {
        let h = Harness()
        h.poll(talking(SILENCE), 200)
        h.poll(talking(nil), 4000)
        XCTAssertEqual(h.verdicts.count, 0)
        h.poll(talking(SILENCE), 700)
        XCTAssertEqual(h.verdicts.count, 1)
    }
}
