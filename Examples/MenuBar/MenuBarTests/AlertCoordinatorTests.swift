import AppKit
import Foundation
import SalahAlerts
import SalahCore
import Testing
import UserNotifications

@testable import MenuBar

/// The app's wiring of SalahAlerts: the engine gets the uncapped schedule, the scheduler the
/// budgeted plan, the tone follows the engine's precedence, a wake or a clock change, posted to
/// injected notification centers, catches up and replans, and each alert gets one banner.
@Suite("Alerts")
@MainActor
struct AlertCoordinatorTests {
  /// One coordinator with its clocks, center, player and system-event observer.
  @MainActor
  struct Rig {
    let clock: ManualClock
    let replanClock: ManualClock
    let center: MemoryNotificationCenter
    let player = FakeTonePlayer()
    let live: LiveState
    let coordinator: AlertCoordinator
    let workspaceCenter = NotificationCenter()
    let systemCenter = NotificationCenter()
    let observer: SystemEventObserver

    /// Starts the app at `date`, on a center of its own or on one that an earlier run of the app
    /// has used.
    init(
      at date: Date, settings: MenuBarSettings, budget: AlertBudget = AlertBudget(),
      center used: (MemoryNotificationCenter, TestTime)? = nil
    ) {
      // One time for both clocks, as the app's two clocks share its AppClock.
      let time = used?.1 ?? TestTime(date)
      clock = time.makeClock()
      replanClock = time.makeClock()
      let shared = time.shared
      center = used?.0 ?? MemoryNotificationCenter(now: { shared.value })
      live = LiveState(
        player: player, storage: TestStorage.nowPlaying(), signal: TestStorage.signal(),
        widgetKinds: [], diagnostics: Diagnostics(storage: nil))
      coordinator = AlertCoordinator(
        settings: settings, live: live, center: center, clock: clock, replanClock: replanClock,
        schedulerNow: { shared.value }, budget: budget)
      let coordinator = coordinator
      observer = SystemEventObserver(workspaceCenter: workspaceCenter, center: systemCenter) {
        coordinator.handle($0)
      }
    }

    /// The app quits: it sees no more events, and its engine no more alerts.
    func quit() {
      observer.cancel()
      clock.wake(at: nil) {}
      replanClock.wake(at: nil) {}
    }
  }

  /// Makkah with alerts on and a reminder `reminder` minutes before each prayer.
  static func settings(reminder: Int? = 10, playsTone: Bool = true) -> MenuBarSettings {
    var settings = Fixture.makkah
    settings.alerts = AlertPreferences(
      enabled: true, reminderMinutes: reminder, playsTone: playsTone)
    return settings
  }

  static func identifier(_ alert: PlannedAlert) -> String {
    alert.id.requestIdentifier(prefix: "com.omarkhaled.salah.examples.MenuBar.")
  }

  @Test("the engine gets every alert of two days; the scheduler gets the budgeted plan")
  func engineAndScheduler() async throws {
    let asr = try Fixture.event(.asr)
    let now = asr.time.addingTimeInterval(-3_600)
    let rig = Rig(at: now, settings: Self.settings())
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()

    let expected = try AlertPlanner().schedule(
      Fixture.makkah.schedule, namespace: "prayers", from: now.addingTimeInterval(-5 * 60),
      to: now.addingTimeInterval(2 * 86_400),
      settings: Self.settings().alerts.settings(for:))
    #expect(rig.coordinator.engineSchedule?.alerts == expected.alerts)
    #expect(expected.alerts.count == 20, "five prayers, at their time and ten minutes before")

    let plan = try #require(rig.coordinator.plan)
    #expect(plan.alerts.count == 60)
    #expect(try #require(plan.coverageByKind[.atTime]) > plan.coveredUntil)
    #expect(rig.center.pendingIdentifiers.count == 60)
    #expect(rig.coordinator.report?.confirmed.count == 60)
    #expect(rig.coordinator.report?.confirmedCoveredUntil == plan.coveredUntil)
  }

  @Test("a reminder the plan leaves out still comes due, with a banner and the tone")
  func remindersBeyondTheBudget() async throws {
    let asr = try Fixture.event(.asr)
    let maghrib = try Fixture.event(.maghrib)
    let rig = Rig(
      at: asr.time.addingTimeInterval(-30 * 60), settings: Self.settings(),
      budget: AlertBudget(maxPending: 2))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let plan = try #require(rig.coordinator.plan)
    #expect(plan.alerts.map(\.event.kind) == [.asr, .asr])
    let reminder = try #require(
      rig.coordinator.engineSchedule?.alerts.first {
        $0.event.kind == .maghrib && $0.kind == .before
      })
    #expect(!plan.alerts.contains(reminder))

    // The engine wakes just after a fire date.
    rig.clock.advance(to: maghrib.time.addingTimeInterval(-10 * 60 + 1))
    #expect(rig.coordinator.lastDue == [reminder])
    #expect(
      rig.live.nowPlaying?.alert == .init(prayer: .maghrib, observance: .ordinary, kind: .before))
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners.filter { $0 == Self.identifier(reminder) }.count == 1)
  }

  @Test("alerts due together play the tone the engine's precedence picks")
  func precedence() async throws {
    // Umm al-Qura's Isha is 90 minutes after Maghrib, so a 90-minute reminder for Isha falls
    // due with Maghrib's own alert.
    let maghrib = try Fixture.event(.maghrib)
    let rig = Rig(at: maghrib.time.addingTimeInterval(-60), settings: Self.settings(reminder: 90))
    rig.coordinator.replan()
    rig.clock.advance(to: maghrib.time.addingTimeInterval(1))
    let due = rig.coordinator.lastDue
    try #require(due.count == 2, "Maghrib's alert and Isha's reminder: \(due)")
    let preferred = try #require(InProcessAlertEngine.preferredAlert(among: due))
    #expect(preferred.event.kind == .maghrib && preferred.kind == .atTime)
    #expect(
      rig.live.nowPlaying?.alert == .init(prayer: .maghrib, observance: .ordinary, kind: .atTime))
    #expect(rig.player.plays.count == 1)
  }

  @Test("without the app's tone, alerts get banners and nothing plays")
  func noTone() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(playsTone: false))
    rig.coordinator.replan()
    rig.clock.advance(to: asr.time.addingTimeInterval(1))
    #expect(rig.coordinator.lastDue.map(\.event.kind) == [.asr])
    #expect(rig.player.plays.isEmpty)
  }

  /// Asr's at-time alert in the engine's schedule, and its request's identifier.
  static func asrAlert(_ rig: Rig) throws -> String {
    let alert = try #require(
      rig.coordinator.engineSchedule?.alerts.first { $0.event.kind == .asr && $0.kind == .atTime })
    return identifier(alert)
  }

  @Test("an alert on time gets one banner, while the system lists it nowhere")
  func onTime() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    #expect(rig.center.pendingIdentifiers.contains(request))

    // The engine's wake-up, 0.15 seconds after the alert's time.
    rig.clock.fire()
    #expect(rig.coordinator.lastDue.map(Self.identifier) == [request])
    #expect(!rig.center.pendingIdentifiers.contains(request))
    #expect(!rig.center.deliveredIdentifiers.contains(request))
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners == [request])
    #expect(rig.player.plays.count == 1)

    rig.clock.jump(to: asr.time.addingTimeInterval(1))
    #expect(rig.center.deliveredIdentifiers == [request])
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    #expect(rig.center.banners == [request])
  }

  @Test("an alert that an earlier run of the app scheduled gets one banner")
  func startedAgain() async throws {
    let asr = try Fixture.event(.asr)
    let first = Rig(at: asr.time.addingTimeInterval(-600), settings: Self.settings(reminder: nil))
    first.coordinator.replan()
    await first.coordinator.waitForApply()
    let request = try Self.asrAlert(first)
    first.quit()

    first.clock.jump(to: asr.time.addingTimeInterval(-60))
    let second = Rig(
      at: first.clock.now, settings: Self.settings(reminder: nil),
      center: (first.center, first.clock.time))
    second.coordinator.replan()
    await second.coordinator.waitForApply()
    second.clock.fire()
    #expect(second.coordinator.lastDue.map(Self.identifier) == [request])
    await second.coordinator.waitForDelivery()
    #expect(second.center.banners == [request])
  }

  @Test("an alert that comes out while the app is started again gets one banner")
  func startedAgainWhileItComesOut() async throws {
    let asr = try Fixture.event(.asr)
    let first = Rig(at: asr.time.addingTimeInterval(-600), settings: Self.settings(reminder: nil))
    first.coordinator.replan()
    await first.coordinator.waitForApply()
    let request = try Self.asrAlert(first)
    first.quit()

    // The system is delivering the alert and lists it nowhere. The engine catches it up.
    first.clock.jump(to: asr.time.addingTimeInterval(0.2))
    let second = Rig(
      at: first.clock.now, settings: Self.settings(reminder: nil),
      center: (first.center, first.clock.time))
    second.coordinator.replan()
    #expect(second.coordinator.lastDue.map(Self.identifier) == [request])
    await second.coordinator.waitForApply()
    // `deliver` looks for the alert, which is out by now.
    second.clock.jump(to: asr.time.addingTimeInterval(1))
    await second.coordinator.waitForDelivery()
    #expect(second.center.banners == [request])
  }

  @Test(
    "after a sleep through a prayer, the wake notification catches it up and replans",
    arguments: [false, true])
  func wake(theSystemIsBehind: Bool) async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-5 * 60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    #expect(rig.center.pendingIdentifiers.contains(request))
    #expect(rig.clock.wakeDate.map { $0 > asr.time } == true)
    // The Mac sleeps through Asr: the engine's wake-up doesn't run. The system shows the alert as
    // the Mac wakes, or a little after the app has seen the wake.
    rig.center.isBehind = theSystemIsBehind
    rig.clock.jump(to: asr.time.addingTimeInterval(2 * 60))
    rig.workspaceCenter.post(name: SystemEventObserver.didWake, object: nil)
    #expect(await eventually { rig.coordinator.lastDue.map(\.event.kind) == [.asr] })
    #expect(rig.live.nowPlaying?.alert?.prayer == .asr)
    #expect(rig.coordinator.replanCount == 2)
    #expect(rig.coordinator.plan?.effectiveRange.start == rig.clock.now)
    if theSystemIsBehind {
      try await Task.sleep(for: .milliseconds(150))
      #expect(rig.center.pendingIdentifiers.contains(request), "the request is the system's")
      rig.center.isBehind = false
    }
    await rig.coordinator.waitForDelivery()
    await rig.coordinator.waitForApply()
    #expect(rig.center.banners == [request])
    #expect(!rig.center.pendingIdentifiers.contains(request))
  }

  @Test(
    "after a sleep through a prayer, the engine's wake-up may report it before the wake",
    arguments: [2 * 60, 1.5] as [TimeInterval], [false, true])
  func wakeUpBeforeTheWakeNotification(
    late: TimeInterval, theSystemIsBehind: Bool
  ) async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-5 * 60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    #expect(rig.center.pendingIdentifiers.contains(request))
    // The Mac sleeps through Asr. The engine's wake-up waits on a clock that counts time asleep,
    // so it runs, late, as the Mac wakes, before the app sees the wake notification.
    rig.center.isBehind = theSystemIsBehind
    rig.clock.jump(to: asr.time.addingTimeInterval(late))
    rig.clock.fire()
    #expect(rig.coordinator.lastDue.map(\.event.kind) == [.asr])
    #expect(rig.player.plays.count == 1)
    // `deliver`'s task runs and checks the center before the wake arrives.
    try await Task.sleep(for: .milliseconds(100))
    rig.workspaceCenter.post(name: SystemEventObserver.didWake, object: nil)
    #expect(await eventually { rig.coordinator.replanCount == 2 })
    // The system shows the alert only after the new plan is in place.
    await rig.coordinator.waitForApply()
    rig.center.isBehind = false
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners == [request])
    #expect(!rig.center.pendingIdentifiers.contains(request))
    #expect(rig.player.plays.count == 1)
  }

  @Test("while the system is behind with an alert, another one gets its banner at once")
  func anotherAlertDuringTheWait() async throws {
    let asr = try Fixture.event(.asr)
    let maghrib = try Fixture.event(.maghrib)
    let rig = Rig(
      at: asr.time.addingTimeInterval(-60), settings: Self.settings(),
      budget: AlertBudget(maxPending: 1))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    #expect(rig.center.pendingIdentifiers == [request])
    rig.center.isBehind = true
    rig.clock.fire()
    #expect(rig.coordinator.lastDue.map(Self.identifier) == [request])

    // Maghrib's reminder isn't in the plan. `deliver` is still looking for Asr's alert.
    rig.clock.advance(to: maghrib.time.addingTimeInterval(-10 * 60 + 1))
    let reminder = try #require(rig.coordinator.lastDue.first)
    #expect(reminder.event.kind == .maghrib && reminder.kind == .before)
    #expect(await eventually(within: 3) { rig.center.banners == [Self.identifier(reminder)] })
    #expect(rig.center.pendingIdentifiers == [request], "the request is the system's")

    rig.center.isBehind = false
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners == [Self.identifier(reminder), request])
  }

  @Test("a setting that moves an alert into the past gets it one banner, and none at the old time")
  func movedIntoThePast() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    #expect(rig.center.pendingIdentifiers.contains(request))

    // Asr moves three minutes earlier, so it began two minutes ago.
    var settings = Self.settings(reminder: nil)
    settings.calculation.parameters.adjustments.asr = -3
    rig.coordinator.update(settings: settings)
    #expect(rig.coordinator.lastDue.map(Self.identifier) == [request])
    await rig.coordinator.waitForDelivery()
    await rig.coordinator.waitForApply()
    #expect(rig.center.banners == [request])
    rig.clock.jump(to: asr.time.addingTimeInterval(1))
    #expect(rig.center.banners == [request])
  }

  @Test("a clock change within the grace catches up; beyond it, the app stays quiet")
  func clockChange() async throws {
    let asr = try Fixture.event(.asr)
    let late = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    late.coordinator.replan()
    await late.coordinator.waitForApply()
    let request = try Self.asrAlert(late)
    late.clock.jump(to: asr.time.addingTimeInterval(6 * 60))
    late.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    #expect(await eventually { late.coordinator.replanCount == 2 })
    #expect(late.coordinator.lastDue.isEmpty, "five minutes is the at-time grace")
    #expect(late.player.plays.isEmpty)
    await late.coordinator.waitForApply()
    #expect(late.center.banners == [request], "the system's own")

    let onTime = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    onTime.coordinator.replan()
    await onTime.coordinator.waitForApply()
    #expect(onTime.center.pendingIdentifiers.contains(request))
    onTime.clock.jump(to: asr.time.addingTimeInterval(3 * 60))
    onTime.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    #expect(await eventually { onTime.coordinator.lastDue.map(\.event.kind) == [.asr] })
    #expect(onTime.player.plays.count == 1)
    await onTime.coordinator.waitForDelivery()
    await onTime.coordinator.waitForApply()
    #expect(onTime.center.banners == [request])
  }

  @Test("a time zone change replans")
  func timeZoneChange() async throws {
    let rig = Rig(at: try Fixture.event(.asr).time, settings: Self.settings())
    rig.coordinator.replan()
    rig.systemCenter.post(name: .NSSystemTimeZoneDidChange, object: nil)
    #expect(await eventually { rig.coordinator.replanCount == 2 })
  }

  @Test("a clock set back doesn't request an occurrence the engine already reported")
  func clockSetBackDoesNotReRequestAnAlert() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    #expect(rig.center.pendingIdentifiers.contains(request))

    rig.clock.jump(to: asr.time.addingTimeInterval(1))
    rig.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    #expect(await eventually { rig.player.plays.count == 1 })
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners == [request])

    rig.clock.jump(to: asr.time.addingTimeInterval(-20 * 60))
    rig.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    await rig.coordinator.waitForApply()
    #expect(
      rig.coordinator.plan?.alerts.contains {
        $0.event == asr && $0.kind == .atTime
      } == false)
    #expect(!rig.center.pendingIdentifiers.contains(request))

    rig.clock.advance(to: asr.time.addingTimeInterval(1))
    #expect(rig.player.plays.count == 1)
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners == [request])
  }

  @Test("an alert reported early keeps its pending request during a replan")
  func earlyReportKeepsThePendingRequest() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)

    rig.clock.jump(to: asr.time.addingTimeInterval(-1))
    rig.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    await rig.coordinator.waitForApply()
    #expect(rig.coordinator.lastDue.map(\.event.kind) == [.asr])
    #expect(rig.player.plays.count == 1)
    #expect(rig.coordinator.plan?.alerts.contains { Self.identifier($0) == request } == true)
    #expect(rig.center.pendingIdentifiers.contains(request))
    #expect(rig.center.banners.isEmpty)

    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    #expect(rig.center.pendingIdentifiers.contains(request))
    #expect(rig.player.plays.count == 1)

    rig.clock.advance(to: asr.time.addingTimeInterval(1))
    await rig.coordinator.waitForDelivery()
    #expect(rig.center.banners == [request])
    #expect(rig.player.plays.count == 1)
  }

  @Test("an early-reported alert isn't re-requested after delivery and a half-second rollback")
  func deliveredEarlyReportDoesNotReturnToThePendingPlan() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)

    // T - 1: the engine reports early, while the system still holds its future request.
    rig.clock.jump(to: asr.time.addingTimeInterval(-1))
    rig.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    await rig.coordinator.waitForApply()
    #expect(rig.player.plays.count == 1)
    #expect(rig.center.pendingIdentifiers.contains(request))

    // T: the system shows the alert, and its request isn't pending any more.
    rig.clock.jump(to: asr.time)
    #expect(rig.center.banners == [request])
    #expect(!rig.center.pendingIdentifiers.contains(request))

    // T - 0.5 is still after the early report, so comparing only with handledAt repeats it.
    rig.clock.jump(to: asr.time.addingTimeInterval(-0.5))
    rig.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    await rig.coordinator.waitForApply()
    #expect(rig.coordinator.plan?.alerts.contains { Self.identifier($0) == request } == false)
    #expect(!rig.center.pendingIdentifiers.contains(request))
    #expect(rig.center.banners == [request])
    #expect(rig.player.plays.count == 1)

    // The exclusion must survive the next settings/periodic replan and an ordinary wake.
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    #expect(!rig.center.pendingIdentifiers.contains(request))
    rig.workspaceCenter.post(name: SystemEventObserver.didWake, object: nil)
    await rig.coordinator.waitForApply()
    #expect(!rig.center.pendingIdentifiers.contains(request))
  }

  @Test(
    "a wake or time zone change preserves an early-reported alert's pending request",
    arguments: [SystemEvent.wake, .timeZoneChange])
  func ordinarySystemEventsKeepAnEarlyPendingRequest(_ event: SystemEvent) async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    rig.clock.jump(to: asr.time.addingTimeInterval(-1))
    rig.systemCenter.post(name: .NSSystemClockDidChange, object: nil)
    await rig.coordinator.waitForApply()
    #expect(rig.player.plays.count == 1)
    #expect(rig.center.pendingIdentifiers.contains(request))

    if event == .wake {
      rig.workspaceCenter.post(name: SystemEventObserver.didWake, object: nil)
    } else {
      rig.systemCenter.post(name: .NSSystemTimeZoneDidChange, object: nil)
    }
    await rig.coordinator.waitForApply()
    #expect(rig.coordinator.plan?.alerts.contains { Self.identifier($0) == request } == true)
    #expect(rig.center.pendingIdentifiers.contains(request))
    #expect(rig.center.banners.isEmpty)
    #expect(rig.player.plays.count == 1)
  }

  @Test("the center in memory lists an alert nowhere for half a second, as macOS does")
  func theMemoryCenterHasMacOSsGap() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    let steps: [(TimeInterval, pending: Bool, banners: Int, listed: Bool)] = [
      (-0.001, true, 0, false), (0, false, 1, false), (0.499, false, 1, false),
      (0.5, false, 1, true),
    ]
    for (moment, pending, banners, listed) in steps {
      rig.clock.jump(to: asr.time.addingTimeInterval(moment))
      let requests = try await rig.center.pendingNotificationRequests()
      let records = await rig.center.deliveredNotificationRecords()
      #expect(requests.contains { $0.identifier == request } == pending, "\(moment) s")
      #expect(rig.center.banners == Array(repeating: request, count: banners), "\(moment) s")
      #expect(
        records == (listed ? [.init(identifier: request, date: asr.time)] : []), "\(moment) s")
    }
  }

  @Test(
    "a request that the center in memory gets while an alert comes out costs the alert, as on macOS",
    arguments: [false, true])
  func aRequestDuringADelivery(isForLater: Bool) async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    let request = try Self.asrAlert(rig)
    rig.clock.jump(to: asr.time.addingTimeInterval(0.1))
    let calendar = Calendar(identifier: .gregorian)
    var later = calendar.dateComponents(
      [.year, .month, .day, .hour, .minute, .second], from: asr.time.addingTimeInterval(300))
    later.calendar = calendar
    try await rig.center.add(
      UNNotificationRequest(
        identifier: request, content: UNMutableNotificationContent(),
        trigger: isForLater
          ? UNCalendarNotificationTrigger(dateMatching: later, repeats: false) : nil))
    rig.clock.jump(to: asr.time.addingTimeInterval(299))
    #expect(rig.center.banners.isEmpty)
    rig.clock.jump(to: asr.time.addingTimeInterval(301))
    #expect(rig.center.banners == (isForLater ? [request] : []))
  }

  @Test("the center in memory shows what it was behind with as soon as it catches up")
  func theMemoryCenterCatchesUpAtOnce() async throws {
    let asr = try Fixture.event(.asr)
    let rig = Rig(at: asr.time.addingTimeInterval(-60), settings: Self.settings(reminder: nil))
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    rig.center.isBehind = true
    rig.clock.jump(to: asr.time.addingTimeInterval(60))
    #expect(rig.center.banners.isEmpty)
    rig.center.isBehind = false
    // The clock is set back before anybody asks the center again.
    rig.clock.jump(to: asr.time.addingTimeInterval(-30))
    #expect(rig.center.banners == [try Self.asrAlert(rig)])
  }

  @Test("the observer listens for NSWorkspace's wake notification by its real name")
  func wakeName() {
    #expect(SystemEventObserver.didWake == NSWorkspace.didWakeNotification)
  }

  @Test("a wake posted to another center does nothing")
  func otherCenters() async throws {
    let rig = Rig(at: try Fixture.event(.asr).time, settings: Self.settings())
    rig.coordinator.replan()
    rig.systemCenter.post(name: SystemEventObserver.didWake, object: nil)
    rig.workspaceCenter.post(name: .NSSystemClockDidChange, object: nil)
    try await Task.sleep(for: .milliseconds(100))
    #expect(rig.coordinator.replanCount == 1)
    rig.observer.cancel()
    rig.workspaceCenter.post(name: SystemEventObserver.didWake, object: nil)
    try await Task.sleep(for: .milliseconds(100))
    #expect(rig.coordinator.replanCount == 1)
  }

  @Test("turning alerts off empties the engine and removes the app's requests")
  func alertsOff() async throws {
    // An hour before Asr: an alert due at the planning instant itself isn't installed, because
    // the scheduler adds only alerts after its batch starts.
    let rig = Rig(
      at: try Fixture.event(.asr).time.addingTimeInterval(-3_600), settings: Self.settings())
    rig.coordinator.replan()
    await rig.coordinator.waitForApply()
    #expect(rig.center.pendingIdentifiers.count == 60)
    rig.coordinator.update(settings: Fixture.makkah)
    await rig.coordinator.waitForApply()
    #expect(rig.center.pendingIdentifiers.isEmpty)
    #expect(rig.coordinator.engineSchedule == nil)
    #expect(rig.coordinator.plan?.alerts.isEmpty == true)
  }

  @Test("the app replans every twelve hours")
  func periodicReplan() async throws {
    let now = try Fixture.event(.asr).time
    let rig = Rig(at: now, settings: Self.settings())
    rig.coordinator.replan()
    #expect(rig.replanClock.wakeDate == now.addingTimeInterval(12 * 3_600))
    rig.replanClock.fire()
    #expect(rig.coordinator.replanCount == 2)
  }

  @Test("notifications carry no sound for the app's tone, and the system's otherwise")
  func content() throws {
    let asr = try Fixture.event(.asr)
    let identity = NotificationIdentity(
      namespace: "prayers", scheduleDay: asr.scheduleDay, prayer: .asr, kind: .atTime)
    let tone = PlannedAlert(
      id: identity, event: asr, fireDate: asr.time, sound: .named(MenuBarTone.soundName))
    let english = AlertContent(strings: MenuBarStrings(language: .english))
    let toneContent = english.make(tone)
    #expect(toneContent.title == "Asr")
    #expect(toneContent.body == "It's time for Asr.")
    #expect(toneContent.sound == nil)

    var system = tone
    system.sound = .system
    #expect(english.make(system).sound == .default)

    let reminder = PlannedAlert(
      id: NotificationIdentity(
        namespace: "prayers", scheduleDay: asr.scheduleDay, prayer: .asr, kind: .before),
      event: asr, fireDate: asr.time.addingTimeInterval(-600), sound: .system)
    #expect(english.make(reminder).body == "Asr in 10 minutes.")

    let arabic = AlertContent(strings: MenuBarStrings(language: .arabic)).make(tone)
    #expect(arabic.title == "العصر")
  }
}
