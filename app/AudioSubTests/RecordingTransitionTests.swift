import XCTest
@testable import AudioSub

final class RecordingTransitionTests: XCTestCase {
    func testStopWhileStartingOnlyCancels() {
        let step = recordingTransition(RecordingSnapshot(phase: .startingLive), .requestStop)
        XCTAssertEqual(step.snapshot.phase, .startingLive)
        XCTAssertTrue(step.snapshot.startCancelled)
        XCTAssertEqual(step.effect, .none)
        XCTAssertFalse(step.stopsServiceProcess)
    }

    func testStopWhileLiveKeepsProcessAndWaitsForTail() {
        let step = recordingTransition(
            RecordingSnapshot(phase: .live, liveFailure: "старая"),
            .requestStop)
        XCTAssertEqual(step.snapshot.phase, .live)
        XCTAssertNil(step.snapshot.liveFailure)
        XCTAssertEqual(step.effect, .stopLive(graceful: true, then: .useLiveFailure))
        XCTAssertFalse(step.stopsServiceProcess)
    }

    func testTailThenIdleWhenStopHasNoFailure() {
        let stopping = recordingTransition(RecordingSnapshot(phase: .live), .beginStopping)
        XCTAssertEqual(stopping.snapshot.phase, .stopping)
        let done = recordingTransition(stopping.snapshot, .finishStop(.useLiveFailure))
        XCTAssertEqual(done.snapshot.phase, .idle)
        XCTAssertFalse(done.stopsServiceProcess)
    }

    func testFailureDuringTailBecomesFailed() {
        let step = recordingTransition(
            RecordingSnapshot(phase: .stopping, liveFailure: "обрыв"),
            .finishStop(.useLiveFailure))
        XCTAssertEqual(step.snapshot.phase, .failed(message: "обрыв", canOpenSettings: false))
    }

    func testFinishStopFromLiveIsForbidden() {
        let step = recordingTransition(RecordingSnapshot(phase: .live), .finishStop(.useLiveFailure))
        XCTAssertEqual(step.snapshot.phase, .live)
        XCTAssertEqual(step.effect, .none)
    }

    func testStopWhileRestartingGoesIdleWithoutTailAndKeepsProcess() {
        let step = recordingTransition(
            RecordingSnapshot(phase: .restarting(attempt: 1, reason: "упал")),
            .requestStop)
        XCTAssertEqual(step.snapshot.phase, .restarting(attempt: 1, reason: "упал"))
        XCTAssertEqual(step.effect, .stopLive(graceful: false, then: .forceIdle))
        XCTAssertFalse(step.stopsServiceProcess)
        let stopping = recordingTransition(step.snapshot, .beginStopping)
        let done = recordingTransition(stopping.snapshot, .finishStop(.forceIdle))
        XCTAssertEqual(done.snapshot.phase, .idle)
    }

    func testStopIgnoredOutsideLiveStartAndRestart() {
        let phases: [Phase] = [
            .idle,
            .failed(message: "ошибка", canOpenSettings: false),
            .installing(InstallProgress(title: "Готовлю установку")),
            .stopping,
        ]
        for phase in phases {
            let step = recordingTransition(RecordingSnapshot(phase: phase), .requestStop)
            XCTAssertEqual(step.snapshot.phase, phase)
            XCTAssertEqual(step.effect, .none)
            XCTAssertFalse(step.stopsServiceProcess)
        }
    }

    func testRestartReturnsToLive() {
        let step = recordingTransition(
            RecordingSnapshot(phase: .restarting(attempt: 1, reason: "упал")),
            .becameLive)
        XCTAssertEqual(step.snapshot.phase, .live)
    }

    func testFailureDuringStoppingIsRemembered() {
        let step = recordingTransition(RecordingSnapshot(phase: .stopping), .serviceFailed(message: "хвост"))
        XCTAssertEqual(step.snapshot.phase, .stopping)
        XCTAssertEqual(step.snapshot.liveFailure, "хвост")
        XCTAssertEqual(step.effect, .none)
        XCTAssertFalse(step.stopsServiceProcess)
    }

    func testBecameLiveOnlyFromCleanStarting() {
        let ready = recordingTransition(RecordingSnapshot(phase: .startingLive), .becameLive)
        XCTAssertEqual(ready.snapshot.phase, .live)

        let cancelled = recordingTransition(
            RecordingSnapshot(phase: .startingLive, startCancelled: true),
            .becameLive)
        XCTAssertEqual(cancelled.snapshot.phase, .startingLive)

        let failed = recordingTransition(
            RecordingSnapshot(phase: .startingLive, liveFailure: "нет звука"),
            .becameLive)
        XCTAssertEqual(failed.snapshot.phase, .startingLive)

        let idle = recordingTransition(RecordingSnapshot(phase: .idle), .becameLive)
        XCTAssertEqual(idle.snapshot.phase, .idle)
    }

    func testBeginStartClearsFlagsAndRefusesBusyPhases() {
        let started = recordingTransition(
            RecordingSnapshot(phase: .failed(message: "была", canOpenSettings: true), startCancelled: true, liveFailure: "старая"),
            .beginStart)
        XCTAssertEqual(started.snapshot.phase, .startingLive)
        XCTAssertFalse(started.snapshot.startCancelled)
        XCTAssertNil(started.snapshot.liveFailure)

        let busy: [Phase] = [
            .installing(InstallProgress(title: "Ставлю")),
            .startingLive,
            .live,
            .restarting(attempt: 2, reason: "снова"),
            .stopping,
        ]
        for phase in busy {
            let step = recordingTransition(RecordingSnapshot(phase: phase), .beginStart)
            XCTAssertEqual(step.snapshot.phase, phase)
        }
        let importing = recordingTransition(RecordingSnapshot(phase: .idle, isImporting: true), .beginStart)
        XCTAssertEqual(importing.snapshot.phase, .idle)
    }

    func testCancelledStartEndsIdleNotFailed() {
        let stopping = recordingTransition(
            RecordingSnapshot(phase: .startingLive, startCancelled: true),
            .beginStopping)
        let done = recordingTransition(stopping.snapshot, .abortStart(.cancelled))
        XCTAssertEqual(done.snapshot.phase, .idle)
        XCTAssertFalse(done.stopsServiceProcess)
    }

    func testScreenDeniedOpensSettingsFailure() {
        let stopping = recordingTransition(RecordingSnapshot(phase: .startingLive), .beginStopping)
        let done = recordingTransition(stopping.snapshot, .abortStart(.denied("Нет разрешения")))
        XCTAssertEqual(done.snapshot.phase, .failed(message: "Нет разрешения", canOpenSettings: true))
    }

    func testOtherStartErrorIsFailedWithoutSettings() {
        let stopping = recordingTransition(RecordingSnapshot(phase: .startingLive), .beginStopping)
        let done = recordingTransition(stopping.snapshot, .abortStart(.failed("порт занят")))
        XCTAssertEqual(done.snapshot.phase, .failed(message: "порт занят", canOpenSettings: false))
    }

    func testServiceCrashDoesNotBecomeIdle() {
        let step = recordingTransition(RecordingSnapshot(phase: .live), .serviceFailed(message: "процесс умер"))
        XCTAssertEqual(step.snapshot.phase, .live)
        XCTAssertEqual(step.effect, .restartService(reason: "процесс умер"))
        XCTAssertFalse(step.stopsServiceProcess)
        let restarting = recordingTransition(
            step.snapshot,
            .beginRestart(attempt: 1, reason: "процесс умер"))
        XCTAssertEqual(restarting.snapshot.phase, .restarting(attempt: 1, reason: "процесс умер"))
    }

    func testCrashDuringRestartIsIgnoredHere() {
        let phase = Phase.restarting(attempt: 1, reason: "первый")
        let step = recordingTransition(RecordingSnapshot(phase: phase), .serviceFailed(message: "второй"))
        XCTAssertEqual(step.snapshot.phase, phase)
        XCTAssertEqual(step.effect, .none)
    }

    func testTooManyCrashesFailAfterStopping() {
        let stopping = recordingTransition(
            RecordingSnapshot(phase: .restarting(attempt: 3, reason: "опять")),
            .beginStopping)
        let done = recordingTransition(stopping.snapshot, .finishStop(.forceFailed("падает снова")))
        XCTAssertEqual(done.snapshot.phase, .failed(message: "падает снова", canOpenSettings: false))
    }

    func testQuitStopsProcessAfterTailAndDoesNotForceIdle() {
        let step = recordingTransition(RecordingSnapshot(phase: .live), .requestQuit)
        XCTAssertEqual(step.snapshot.phase, .live)
        XCTAssertEqual(step.effect, .stopLive(graceful: true, then: .unchanged))
        XCTAssertTrue(step.stopsServiceProcess)
        let stopping = recordingTransition(step.snapshot, .beginStopping)
        let done = recordingTransition(stopping.snapshot, .finishStop(.unchanged))
        XCTAssertEqual(done.snapshot.phase, .stopping)
    }

    func testQuitWhileStoppingWaitsForTail() {
        let step = recordingTransition(RecordingSnapshot(phase: .stopping), .requestQuit)
        XCTAssertEqual(step.snapshot.phase, .stopping)
        XCTAssertEqual(step.effect, .joinStop)
        XCTAssertTrue(step.stopsServiceProcess)
    }

    func testQuitWhileStartingSkipsTailButStopsProcess() {
        let step = recordingTransition(RecordingSnapshot(phase: .startingLive), .requestQuit)
        XCTAssertEqual(step.effect, .stopLive(graceful: false, then: .unchanged))
        XCTAssertTrue(step.stopsServiceProcess)
    }

    func testQuitWhileIdleStillStopsProcess() {
        let step = recordingTransition(RecordingSnapshot(phase: .idle), .requestQuit)
        XCTAssertEqual(step.snapshot.phase, .idle)
        XCTAssertEqual(step.effect, .none)
        XCTAssertTrue(step.stopsServiceProcess)
    }

    func testFirstFailureDuringStartIsKept() {
        let first = recordingTransition(
            RecordingSnapshot(phase: .startingLive),
            .rememberFailure("первая"))
        XCTAssertEqual(first.snapshot.phase, .startingLive)
        XCTAssertEqual(first.snapshot.liveFailure, "первая")
        XCTAssertEqual(first.effect, .none)
        let second = recordingTransition(first.snapshot, .rememberFailure("вторая"))
        XCTAssertEqual(second.snapshot.liveFailure, "первая")
    }

    func testCaptureFailureWhileLiveStopsWithThatMessage() {
        let step = recordingTransition(RecordingSnapshot(phase: .live), .rememberFailure("нет дисплея"))
        XCTAssertEqual(step.snapshot.phase, .live)
        XCTAssertEqual(step.effect, .stopLive(graceful: true, then: .forceFailed("нет дисплея")))
        XCTAssertFalse(step.stopsServiceProcess)
    }

    func testDeferredRestartWaitsUntilIdle() {
        let live = recordingTransition(RecordingSnapshot(phase: .live), .deferServiceRestart)
        XCTAssertTrue(live.snapshot.restartAfterStop)
        XCTAssertEqual(live.effect, .none)
        XCTAssertFalse(live.stopsServiceProcess)

        let idle = recordingTransition(
            RecordingSnapshot(phase: .idle, restartAfterStop: true),
            .deferServiceRestart)
        XCTAssertFalse(idle.snapshot.restartAfterStop)
        XCTAssertEqual(idle.effect, .recycleService)
        XCTAssertTrue(idle.stopsServiceProcess)
    }

    func testInstallAndFolderDoNotInterruptRecording() {
        let live = RecordingSnapshot(phase: .live)
        XCTAssertEqual(recordingTransition(live, .beginInstall(InstallProgress(title: "Ставлю"))).snapshot.phase, .live)
        XCTAssertEqual(recordingTransition(live, .failFolder(message: "диск")).snapshot.phase, .live)
        XCTAssertEqual(
            recordingTransition(RecordingSnapshot(phase: .idle), .updateInstall(InstallProgress(title: "мимо"))).snapshot.phase,
            .idle)

        let installing = recordingTransition(
            RecordingSnapshot(phase: .idle),
            .beginInstall(InstallProgress(title: "Готовлю установку")))
        XCTAssertEqual(installing.snapshot.phase, .installing(InstallProgress(title: "Готовлю установку")))
        let updated = recordingTransition(installing.snapshot, .updateInstall(InstallProgress(title: "Проверяю модель")))
        XCTAssertEqual(updated.snapshot.phase, .installing(InstallProgress(title: "Проверяю модель")))
        XCTAssertEqual(recordingTransition(updated.snapshot, .finishInstall).snapshot.phase, .idle)
        XCTAssertEqual(
            recordingTransition(updated.snapshot, .failInstall(message: "сеть")).snapshot.phase,
            .failed(message: "сеть", canOpenSettings: false))
    }

    func testRejectStartWhileIdle() {
        let step = recordingTransition(
            RecordingSnapshot(phase: .idle),
            .rejectStart(message: "Нет модели. Нажмите «Установить».", canOpenSettings: false))
        XCTAssertEqual(
            step.snapshot.phase,
            .failed(message: "Нет модели. Нажмите «Установить».", canOpenSettings: false))
        XCTAssertFalse(step.stopsServiceProcess)
    }

    func testRejectStartWhileLiveIsForbidden() {
        let step = recordingTransition(
            RecordingSnapshot(phase: .live),
            .rejectStart(message: "нет", canOpenSettings: false))
        XCTAssertEqual(step.snapshot.phase, .live)
    }
}
