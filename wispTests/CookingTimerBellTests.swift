import AVFoundation
import Foundation
import Testing
@testable import wisp

/// When a finished timer rings inside the app, and what makes it stop.
@MainActor
struct CookingTimerBellTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private final class RecordingBell: CookingTimerRinging {
        var rings = 0
        var isRinging = false
        func ring() { rings += 1; isRinging = true }
        func stop() { isRinging = false }
    }

    private func harness() async -> (store: CookingTimerStore, clock: ControllableCookingTimerClock, bell: RecordingBell) {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let clock = ControllableCookingTimerClock(t0)
        let bell = RecordingBell()
        let store = CookingTimerStore(
            clock: clock,
            scheduler: RecordingCookingTimerScheduler(),
            authorizer: ControllableCookingTimerAuthorizer(authorization: .authorized),
            defaults: defaults,
            bell: bell
        )
        await store.prepareNotifications()
        return (store, clock, bell)
    }

    @Test func ringsOnceWhenATimerEnds() async {
        let (store, clock, bell) = await harness()
        store.addTimer(label: "Eggs", minutes: 1)
        store.markElapsed()
        #expect(bell.rings == 0)
        clock.now = t0.addingTimeInterval(61)
        store.markElapsed()
        store.markElapsed()
        #expect(bell.rings == 1)
        #expect(bell.isRinging)
    }

    @Test func aTimerThatEndedInTheBackgroundDoesNotRingAgain() async {
        let (store, clock, bell) = await harness()
        store.addTimer(label: "Eggs", minutes: 1)
        store.onBackground()
        clock.now = t0.addingTimeInterval(10 * 60)
        await store.onForeground()
        #expect(store.completion != nil)
        #expect(bell.rings == 0)
    }

    @Test(arguments: ["dismiss", "cancel", "reset", "clear", "background"])
    func stopsRinging(_ action: String) async throws {
        let (store, clock, bell) = await harness()
        let timer = try #require(store.addTimer(label: "Eggs", minutes: 1))
        clock.now = t0.addingTimeInterval(60)
        store.markElapsed()
        #expect(bell.isRinging)
        switch action {
        case "dismiss": store.dismissCompletion()
        case "cancel": store.cancel(id: timer.id)
        case "reset": store.reset(id: timer.id)
        case "clear": store.clearFinished()
        default: store.onBackground()
        }
        #expect(!bell.isRinging)
    }

    @Test func cancelingAnotherTimerKeepsItRinging() async throws {
        let (store, clock, bell) = await harness()
        store.addTimer(label: "Eggs", minutes: 1)
        let rice = try #require(store.addTimer(label: "Rice", minutes: 18))
        clock.now = t0.addingTimeInterval(60)
        store.markElapsed()
        store.cancel(id: rice.id)
        #expect(bell.isRinging)
    }

    /// iOS falls back to its default sound for a missing file or one over 30
    /// seconds, without an error.
    @Test func theSoundWorksForNotifications() throws {
        let url = try #require(Bundle.main.url(
            forResource: CookingTimerBell.resource, withExtension: CookingTimerBell.fileExtension))
        let duration = try AVAudioPlayer(contentsOf: url).duration
        #expect(duration > 20 && duration < 30)
    }
}
