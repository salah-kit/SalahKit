import Foundation
import Observation
import SalahAlerts
import SalahCore
import UserNotifications
import os

/// The app's alerts, wired the way SalahAlerts' article "Alerts within the 64-notification
/// limit" describes for apps that keep running:
///
/// - ``InProcessAlertEngine`` gets the whole `AlertSchedule`, uncapped, from five minutes ago
///   (its catch-up) to two days ahead, so every alert comes due while the app runs, reminders
///   the notification plan leaves out included.
/// - ``NotificationScheduler`` gets the budgeted `NotificationPlan` of the next two weeks, so
///   alerts still arrive when the app isn't running.
/// - When alerts come due, the engine's report goes to `deliver` (a banner for each alert the
///   system doesn't show by itself) and the tone plays for the one alert that
///   `InProcessAlertEngine.preferredAlert(among:)`, the engine's default precedence, picks.
///
/// The app keeps one scheduler while it runs, which remembers the alerts the system has. So an
/// alert gets one banner whichever comes first, its time, the engine's report or a replan.
///
/// The app replans when it starts, when the settings change, after the Mac wakes, when the
/// clock changes (``handle(_:)``), and every twelve hours.
@MainActor
@Observable
final class AlertCoordinator {
  /// The namespace the app's requests live in.
  static let namespace = "prayers"
  /// The prefix of the app's request identifiers.
  static let identifierPrefix = "com.omarkhaled.salah.examples.MenuBar."
  /// How often the app replans while nothing else makes it.
  static let replanInterval: TimeInterval = 12 * 3_600

  /// The latest schedule the engine follows; `nil` with alerts off.
  private(set) var engineSchedule: AlertSchedule?
  /// The latest plan given to the scheduler.
  private(set) var plan: NotificationPlan?
  /// What the scheduler confirmed of the latest plan.
  private(set) var report: NotificationApplyReport?
  /// The alerts the engine reported last.
  private(set) var lastDue: [PlannedAlert] = []
  /// Why the last replan failed, if it did.
  private(set) var planningError: String?
  /// How many times the app replanned, for tests.
  private(set) var replanCount = 0

  @ObservationIgnored private var settings: MenuBarSettings
  @ObservationIgnored private let live: LiveState
  @ObservationIgnored private let scheduler: NotificationScheduler
  @ObservationIgnored private let clock: any AlertClock
  @ObservationIgnored private let replanClock: any AlertClock
  @ObservationIgnored private var engine: InProcessAlertEngine?
  @ObservationIgnored private var applyTask: Task<Void, Never>?
  @ObservationIgnored private var deliverTask: Task<Void, Never>?
  @ObservationIgnored private let diagnostics: Diagnostics?
  @ObservationIgnored private let budget: AlertBudget
  @ObservationIgnored private let logger = Logger(
    subsystem: MenuBarID.logSubsystem, category: "Alerts")

  /// Creates the coordinator. Call ``replan()`` to start.
  ///
  /// - Parameters:
  ///   - settings: The schedule's inputs and the alert preferences.
  ///   - live: Plays the tone.
  ///   - center: The notification center: the system's, or an in-memory one for tests.
  ///   - clock: The engine's clock.
  ///   - replanClock: A second clock for the twelve-hour replan; each clock holds one wake-up.
  ///   - schedulerNow: The scheduler's clock.
  ///   - budget: The notification plan's budget: 60 requests by default, which leaves four of
  ///     the system's 64 for anything else the app schedules.
  ///   - diagnostics: Where to record each replan, for the stop harness.
  init(
    settings: MenuBarSettings, live: LiveState, center: any AlertNotificationCenter,
    clock: any AlertClock, replanClock: any AlertClock,
    schedulerNow: @escaping @Sendable () -> Date, budget: AlertBudget = AlertBudget(),
    diagnostics: Diagnostics? = nil
  ) {
    self.settings = settings
    self.live = live
    self.clock = clock
    self.replanClock = replanClock
    self.budget = budget
    self.diagnostics = diagnostics
    scheduler = NotificationScheduler(
      identifierPrefix: Self.identifierPrefix, namespace: Self.namespace,
      threadIdentifier: "prayers", center: center, now: schedulerNow)
    engine = InProcessAlertEngine(clock: clock) { [weak self] due in self?.alertsCameDue(due) }
  }

  /// Uses new settings and replans.
  func update(settings: MenuBarSettings) {
    self.settings = settings
    replan()
  }

  /// Reacts to the Mac waking or the clock changing: the engine catches up on what came due
  /// meanwhile, then the app replans from the new moment.
  func handle(_ event: SystemEvent) {
    logger.log("System event: \(String(describing: event), privacy: .public)")
    // A previously early-reported alert may have delivered before a small rollback. The
    // engine retains this mark across every later replan; new early reports stay eligible.
    if event == .clockChange { engine?.excludeHandledOccurrencesFromNotifications() }
    engine?.resync()
    replan()
  }

  /// Plans the engine's schedule and the notification plan from the clock's moment, and applies
  /// the plan. Every replan uses the engine's retained notification exclusions. With alerts off,
  /// both are empty, which removes the app's pending requests.
  func replan() {
    let now = clock.now
    replanCount += 1
    let planner = AlertPlanner()
    let schedule = settings.schedule
    let preferences = settings.alerts
    do {
      // The engine: every alert from its catch-up interval to two days ahead, uncapped.
      let engineSchedule = try planner.schedule(
        schedule, namespace: Self.namespace, from: now.addingTimeInterval(-5 * 60),
        to: now.addingTimeInterval(2 * 86_400), settings: preferences.settings(for:))
      engine?.update(engineSchedule)
      self.engineSchedule = preferences.enabled ? engineSchedule : nil
      // The system: two weeks of alerts, as many as the budget holds.
      let longSchedule = try planner.schedule(
        schedule, namespace: Self.namespace, from: now, to: now.addingTimeInterval(14 * 86_400),
        settings: preferences.settings(for:))
      let plan = planner.notificationPlan(
        longSchedule, from: now, budget: budget,
        excluding: engine?.notificationExclusions(at: now) ?? [])
      self.plan = plan
      planningError = nil
      diagnostics?.record(
        .replanned,
        detail:
          "at=\(now.formatted(.iso8601)) engine=\(engineSchedule.alerts.count) plan=\(plan.alerts.count)"
      )
      apply(plan)
    } catch {
      planningError = String(describing: error)
      logger.error("Planning failed: \(String(describing: error), privacy: .public)")
    }
    replanClock.wake(at: now.addingTimeInterval(Self.replanInterval)) { [weak self] in
      self?.replan()
    }
  }

  /// Waits for the latest plan's application to finish, for tests.
  func waitForApply() async {
    await applyTask?.value
  }

  /// Waits until the scheduler has dealt with every alert that came due so far, for tests.
  func waitForDelivery() async {
    await deliverTask?.value
  }

  private func apply(_ plan: NotificationPlan) {
    let content = AlertContent(strings: MenuBarStrings(language: settings.language))
    let previous = applyTask
    applyTask = Task { [weak self, scheduler] in
      // The scheduler serializes its batches; waiting for the previous task only keeps the
      // reports in order.
      await previous?.value
      do {
        let report = try await scheduler.apply(plan, content: content.make)
        self?.report = report
      } catch {
        self?.planningError = String(describing: error)
      }
    }
  }

  private func alertsCameDue(_ due: [PlannedAlert]) {
    lastDue = due
    deliver(due)
    // The tone plays for the alerts whose sound is the app's own, by the engine's precedence.
    let toneAlerts = due.filter { $0.sound == .named(MenuBarTone.soundName) }
    if let alert = InProcessAlertEngine.preferredAlert(among: toneAlerts) {
      live.play(
        NowPlaying.Alert(
          prayer: alert.event.kind, observance: alert.event.observance, kind: alert.kind))
    }
  }

  /// Gives `due` to the scheduler, which posts a banner for each alert the system doesn't show by
  /// itself, and logs what became of each.
  private func deliver(_ due: [PlannedAlert]) {
    let content = AlertContent(strings: MenuBarStrings(language: settings.language))
    let previous = deliverTask
    deliverTask = Task { [logger, scheduler] in
      do {
        let report = try await scheduler.deliver(due, content: content.make)
        for alert in due {
          let identifier = alert.id.requestIdentifier(prefix: Self.identifierPrefix)
          let outcome = Self.outcome(of: alert, in: report)
          logger.log("\(identifier, privacy: .public) \(outcome, privacy: .public)")
        }
      } catch {
        logger.error("Delivering failed: \(String(describing: error), privacy: .public)")
      }
      // An earlier report may still wait for a system that's behind, and this one mustn't wait for
      // it. Ending after it lets `waitForDelivery()` wait for them all.
      await previous?.value
    }
  }

  /// What `deliver` did with an alert, for the log.
  private static func outcome(
    of alert: PlannedAlert, in report: NotificationDeliveryReport
  ) -> String {
    if let failure = report.failures[alert.id] { return "failed: \(failure)" }
    if report.posted.contains(alert.occurrenceID) { return "posted" }
    return "skipped: the system has it, an earlier report is still being dealt with, "
      + "or it was too late after a sleep"
  }
}

/// The notifications' wording, in the chosen language.
nonisolated struct AlertContent: Sendable {
  let strings: MenuBarStrings

  /// The content of one alert's notification.
  func make(_ alert: PlannedAlert) -> UNMutableNotificationContent {
    let content = UNMutableNotificationContent()
    let name = strings.names.name(of: alert.event)
    content.title = name
    switch alert.kind {
    case .atTime:
      content.body = strings("It's time for \(name).")
    case .before:
      let lead = strings.spoken(alert.event.time.timeIntervalSince(alert.fireDate))
      content.body = strings("\(name) in \(lead).")
    case .after:
      let lag = strings.spoken(alert.fireDate.timeIntervalSince(alert.event.time))
      content.body = strings("\(name) began \(lag) ago.")
    }
    // The running app plays its tone for these alerts; their notifications carry no sound, or
    // the system would play its own beside it. Other alerts use the system's sound.
    content.sound =
      alert.sound == .named(MenuBarTone.soundName) ? nil : alert.sound.notificationSound
    return content
  }
}

/// The system events the app reacts to.
enum SystemEvent: Equatable, Sendable {
  /// The Mac woke from sleep.
  case wake
  /// The system clock was set.
  case clockChange
  /// The system time zone changed.
  case timeZoneChange
}

/// Observes the system events in the given notification centers.
///
/// The app passes NSWorkspace's center (which posts `didWakeNotification`) and the default
/// center (which posts `NSSystemClockDidChange` and `NSSystemTimeZoneDidChange`); tests pass
/// their own centers and post the same names.
@MainActor
final class SystemEventObserver {
  private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []

  /// Starts observing; the handler runs on the main actor for each event.
  init(
    workspaceCenter: NotificationCenter, center: NotificationCenter,
    handler: @escaping @MainActor (SystemEvent) -> Void
  ) {
    func observe(_ name: Notification.Name, in center: NotificationCenter, as event: SystemEvent) {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
        // The main queue's blocks run on the main thread.
        MainActor.assumeIsolated { handler(event) }
      }
      tokens.append((center, token))
    }
    observe(Self.didWake, in: workspaceCenter, as: .wake)
    observe(.NSSystemClockDidChange, in: center, as: .clockChange)
    observe(.NSSystemTimeZoneDidChange, in: center, as: .timeZoneChange)
  }

  /// `NSWorkspace.didWakeNotification`, by name, so this file needs no AppKit.
  static let didWake = Notification.Name("NSWorkspaceDidWakeNotification")

  /// Stops observing. The app observes for as long as it runs; tests stop.
  func cancel() {
    for (center, token) in tokens {
      center.removeObserver(token)
    }
    tokens = []
  }
}

/// The app's clock as an `AlertClock`: its moment, and wake-ups at its dates, which a clock
/// started with `-now` translates to real time.
@MainActor
final class AppAlertClock: AlertClock {
  private let appClock: AppClock
  private let system = SystemAlertClock()

  init(appClock: AppClock) {
    self.appClock = appClock
  }

  var now: Date { appClock.now() }

  func wake(at date: Date?, perform action: @escaping @MainActor @Sendable () -> Void) {
    system.wake(at: date.map { appClock.real(at: $0) }, perform: action)
  }
}

/// A notification center in memory: it allows alerts, keeps pending requests and delivered
/// records, and shows nothing. For test runs (`-notifications memory`) and unit tests.
///
/// An alert's time passes as it does on macOS, by the clock alone: the request leaves the pending
/// requests, and half a second later the alert comes out and is listed as delivered. In between
/// neither list has it, and a request added under its identifier costs the alert, and itself
/// unless its time is still ahead.
///
/// `@unchecked Sendable`: every stored property is read and written only while `lock` is held.
nonisolated final class MemoryNotificationCenter: AlertNotificationCenter, @unchecked Sendable {
  /// How long it takes to deliver an alert.
  private static let delivery: TimeInterval = 0.5

  private let lock = NSLock()
  /// The pending requests, in the order they were first added, and when the center got each.
  private var pending: [(request: UNNotificationRequest, added: Date)] = []
  private var delivered: [DeliveredNotificationRecord] = []
  /// The alerts whose delivery has begun and not ended.
  private var delivering: [DeliveredNotificationRecord] = []
  private var shown: [String] = []
  private var behind = false
  private let now: @Sendable () -> Date

  init(now: @escaping @Sendable () -> Date = { Date() }) {
    self.now = now
  }

  /// The pending requests' identifiers, in the order they were first added.
  var pendingIdentifiers: [String] {
    withTimePassed { pending.map(\.request.identifier) }
  }

  /// The identifiers the delivered notifications list now, in order.
  var deliveredIdentifiers: [String] {
    withTimePassed { delivered.map(\.identifier) }
  }

  /// The identifier of each alert's banner, in the order macOS would have shown them, including
  /// those that are coming out now: an alert shown twice is there twice.
  var banners: [String] {
    withTimePassed { shown + delivering.map(\.identifier) }
  }

  /// Whether the center hasn't got to the alerts that came due, as macOS may not have right after
  /// a sleep. Their requests stay pending until it has.
  var isBehind: Bool {
    get { lock.withLock { behind } }
    set {
      withTimePassed {
        let catchesUp = behind && !newValue
        behind = newValue
        // At once, since the clock may be set back before the next call.
        if catchesUp { passTime(caughtUp: now()) }
      }
    }
  }

  func authorizationStatus() async -> UNAuthorizationStatus { .authorized }

  func pendingNotificationRequests() async throws -> [UNNotificationRequest] {
    withTimePassed { pending.map(\.request) }
  }

  func add(_ request: UNNotificationRequest) async throws {
    withTimePassed {
      let date = now()
      let index = pending.firstIndex { $0.request.identifier == request.identifier }
      // The new request ends a delivery under its identifier, and is lost with it if the center
      // would begin with it now.
      let meetsDelivery = delivering.contains { $0.identifier == request.identifier }
      delivering.removeAll { $0.identifier == request.identifier }
      let isAhead = Self.fireDate(of: request).map { $0 > date } ?? false
      if request.trigger != nil, isAhead || !meetsDelivery {
        if let index { pending[index] = (request, date) } else { pending.append((request, date)) }
        return
      }
      if let index { pending.remove(at: index) }
      if !meetsDelivery { begin(request.identifier, at: date) }
    }
  }

  func removePendingNotificationRequests(withIdentifiers identifiers: [String]) async {
    withTimePassed { pending.removeAll { identifiers.contains($0.request.identifier) } }
  }

  func deliveredNotificationRecords() async -> [DeliveredNotificationRecord] {
    withTimePassed { delivered }
  }

  func removeDeliveredNotifications(withIdentifiers identifiers: [String]) async {
    withTimePassed { delivered.removeAll { identifiers.contains($0.identifier) } }
  }

  /// Runs `body` on the center as it is now.
  private func withTimePassed<Result>(_ body: () -> Result) -> Result {
    lock.withLock {
      passTime()
      return body()
    }
  }

  private func passTime(caughtUp: Date = .distantPast) {
    let date = now()
    if !behind {
      // A delivery begins at the alert's time, or when the center got its request or caught up
      // after it.
      let due = pending.compactMap { request, added in
        Self.fireDate(of: request).map { (request.identifier, max($0, added, caughtUp)) }
      }.filter { $0.1 <= date }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }
      for (identifier, time) in due {
        pending.removeAll { $0.request.identifier == identifier }
        begin(identifier, at: time)
      }
    }
    let ended = delivering.filter { $0.date.addingTimeInterval(Self.delivery) <= date }
    delivering.removeAll { ended.contains($0) }
    for record in ended {
      shown.append(record.identifier)
      delivered.removeAll { $0.identifier == record.identifier }
      delivered.append(record)
    }
  }

  private func begin(_ identifier: String, at date: Date) {
    delivering.append(DeliveredNotificationRecord(identifier: identifier, date: date))
  }

  private static func fireDate(of request: UNNotificationRequest) -> Date? {
    guard let trigger = request.trigger as? UNCalendarNotificationTrigger else { return nil }
    return trigger.dateComponents.calendar?.date(from: trigger.dateComponents)
  }
}
