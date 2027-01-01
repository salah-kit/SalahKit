#if canImport(UserNotifications) && !os(tvOS)
  import Foundation
  import SalahCore
  // UNNotificationRequest and UNNotificationContent aren't marked Sendable, but they are
  // immutable once created: a request copies the content it's given, and the scheduler never
  // mutates a content after building its request. Passing them between the scheduler's actor and
  // the center can't race, so the import doesn't ask for Sendable conformances.
  // UNUserNotificationCenter isn't marked Sendable either; Apple documents it as safe to use
  // from any thread, which is what AlertNotificationCenter's Sendable conformance relies on.
  @preconcurrency import UserNotifications

  /// What ``NotificationScheduler`` reads from a delivered notification: its identifier and
  /// when it was delivered.
  nonisolated public struct DeliveredNotificationRecord: Hashable, Sendable {
    /// The request's identifier.
    public var identifier: String
    /// When the notification was delivered.
    public var date: Date

    /// Creates a record.
    public init(identifier: String, date: Date) {
      self.identifier = identifier
      self.date = date
    }
  }

  /// The part of `UNUserNotificationCenter` that ``NotificationScheduler`` uses.
  ///
  /// `UNUserNotificationCenter` conforms. Tests conform a fake to inject failed adds, stale
  /// read-backs and denied authorization. Nothing here requests authorization: that stays with
  /// the app.
  nonisolated public protocol AlertNotificationCenter: AnyObject, Sendable {
    /// The app's notification authorization.
    func authorizationStatus() async -> UNAuthorizationStatus
    /// The pending requests. `UNUserNotificationCenter` never throws; a fake can.
    func pendingNotificationRequests() async throws -> [UNNotificationRequest]
    /// Adds a request, replacing a pending one with the same identifier.
    func add(_ request: UNNotificationRequest) async throws
    /// Removes pending requests.
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) async
    /// The delivered notifications' identifiers and dates.
    func deliveredNotificationRecords() async -> [DeliveredNotificationRecord]
    /// Removes delivered notifications.
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) async
  }

  extension UNUserNotificationCenter: AlertNotificationCenter {
    /// The authorization status from the center's notification settings.
    public func authorizationStatus() async -> UNAuthorizationStatus {
      await notificationSettings().authorizationStatus
    }

    /// The delivered notifications' identifiers and dates.
    public func deliveredNotificationRecords() async -> [DeliveredNotificationRecord] {
      await deliveredNotifications().map {
        DeliveredNotificationRecord(identifier: $0.request.identifier, date: $0.date)
      }
    }
  }

  /// Why one alert of a plan isn't confirmed.
  nonisolated public enum NotificationApplyFailure: Hashable, Sendable {
    /// Authorization doesn't allow alerts, so nothing was added.
    case notAuthorized
    /// The center rejected the request, with the error's description.
    case addFailed(String)
    /// The read-back found no matching request: it is missing, an older request with the same
    /// identifier is still there, or the read-back failed.
    case unconfirmed
  }

  /// What a ``NotificationScheduler/apply(_:content:)`` call confirmed.
  ///
  /// It claims nothing that the read-back didn't show, except that it counts on the center for
  /// an alert left to it. Neither field proves that a notification was presented or heard.
  nonisolated public struct NotificationApplyReport: Hashable, Sendable {
    /// When the scheduler read the pending requests back, or stopped.
    public var verifiedAt: Date
    /// The plan's alerts after ``verifiedAt`` whose matching requests the read-back found, in
    /// plan order.
    public var confirmed: [AlertOccurrenceID]
    /// Why other alerts aren't confirmed. An alert that was left to the center, because it's
    /// about to show it, is in neither list.
    public var failures: [NotificationIdentity: NotificationApplyFailure]
    /// Whether a later plan replaced this one before its batch finished; then nothing is
    /// confirmed.
    public var superseded: Bool
    /// Every alert of the plan from ``verifiedAt`` until this instant has a matching pending
    /// request or was left to the center; `nil` when the read-back couldn't establish it.
    ///
    /// Recomputed from the read-back: a denied authorization, a failed add, an old or missing
    /// request shortens it, and it never exceeds the plan's ``NotificationPlan/coveredUntil``.
    public var confirmedCoveredUntil: Date?

    /// Creates a report.
    public init(
      verifiedAt: Date, confirmed: [AlertOccurrenceID],
      failures: [NotificationIdentity: NotificationApplyFailure], superseded: Bool,
      confirmedCoveredUntil: Date?
    ) {
      self.verifiedAt = verifiedAt
      self.confirmed = confirmed
      self.failures = failures
      self.superseded = superseded
      self.confirmedCoveredUntil = confirmedCoveredUntil
    }
  }

  /// What a ``NotificationScheduler/deliver(_:content:)`` call did with each alert.
  nonisolated public struct NotificationDeliveryReport: Hashable, Sendable {
    /// Alerts posted at once, by fire date and identity.
    public var posted: [AlertOccurrenceID]
    /// Alerts left to the center, which has their request pending, is showing them or has shown
    /// them, alerts that an earlier call is still looking for, and alerts for which it was too
    /// late once the call had looked for them.
    public var skipped: [AlertOccurrenceID]
    /// Alerts that couldn't be posted.
    public var failures: [NotificationIdentity: NotificationApplyFailure]

    /// Creates a report.
    public init(
      posted: [AlertOccurrenceID], skipped: [AlertOccurrenceID],
      failures: [NotificationIdentity: NotificationApplyFailure]
    ) {
      self.posted = posted
      self.skipped = skipped
      self.failures = failures
    }
  }

  /// Why a scheduler refused a plan or alerts, before touching the center.
  nonisolated public enum NotificationSchedulerError: Error, Hashable, Sendable {
    /// The plan or an alert belongs to another namespace.
    case namespaceMismatch(expected: String, found: String)
    /// An identity appears twice; one identifier holds one request.
    case duplicateIdentity(NotificationIdentity)
  }

  /// Installs notification plans as pending requests under stable identifiers, and reports what
  /// it confirmed.
  ///
  /// Each request's identifier is its alert's ``NotificationIdentity`` under
  /// ``identifierPrefix``, so a changed time or text replaces the request by adding it again,
  /// and only requests of this prefix and ``namespace`` are ever removed. Triggers are
  /// non-repeating calendar dates in UTC, so a change of the device's time zone doesn't move
  /// them.
  ///
  /// The scheduler is an update pump: calls run one batch at a time, and each `apply` makes
  /// its plan the latest. A batch stops before its next call to the center when a later plan
  /// has arrived, after finishing the call in flight, so the center always reconciles toward
  /// the latest plan. Nothing is atomic: a failed add or another writer leaves the center as
  /// it is until the next `apply`. Designate one scheduling process and one scheduler per
  /// namespace; extensions ask that owner to replan.
  ///
  /// The scheduler remembers which alerts the center has accepted, because the center's lists
  /// don't always say. While macOS delivers an alert, which can take seconds, it's neither
  /// pending nor delivered yet, and the person can clear it right after that. An app that posts
  /// an alert at that very moment loses both, its own and the system's. So the scheduler looks
  /// for an alert that the center may be delivering before it posts it. Keep one scheduler for as
  /// long as the app runs: a new one learns the center's alerts from its first call.
  ///
  /// RFC 0003 §4.5 defines the batch, the center's alerts and the reports.
  public actor NotificationScheduler {
    /// The prefix of every request identifier the scheduler writes.
    public nonisolated let identifierPrefix: String
    /// The namespace the scheduler owns.
    public nonisolated let namespace: String
    private let threadIdentifier: String?
    private let center: any AlertNotificationCenter
    private let deliveredRetention: Duration?
    private let now: @Sendable () -> Date
    private let pause: @Sendable () async -> Void

    private var generation = 0
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The alerts the center accepted and the scheduler hasn't withdrawn.
    private var held: Set<CenterAlert> = []
    /// What batches have added since the last pending read: the next one has to confirm it.
    private var toConfirm: Set<CenterAlert> = []
    /// The earliest clock after a pending read that didn't throw.
    private var earliestRead: Date?
    /// Whether the first such read listed requests of an earlier run of the app; `nil` until a
    /// read or an add of this scheduler tells.
    private var followsAnEarlierRun: Bool?
    /// The identifiers of the alerts that a `deliver` is still looking for.
    private var awaited: Set<String> = []

    /// How often `deliver` looks for an alert that may be on its way, and the pause before each
    /// look: 30 seconds in all. After half of them it withdraws the requests that the center
    /// hasn't begun with. What the center began just before then has the other half to come out.
    private static let looks = 60
    private static let looksBeforeWithdrawing = 30
    private static let pauseBeforeALook: Duration = .milliseconds(500)
    /// How long after its last look `deliver` gives up the alerts it looks for. When the Mac sleeps
    /// during a pause, or the system suspends the app, the next look comes only after that.
    private static let tooLate: TimeInterval = 5 * 60

    /// Creates a scheduler.
    ///
    /// - Parameters:
    ///   - identifierPrefix: The prefix of every request identifier, such as the app's bundle
    ///     identifier and a dot.
    ///   - namespace: The namespace it owns; plans and alerts of another are refused. Use a
    ///     valid namespace (``NotificationIdentity/isValidNamespace(_:)``): the scheduler
    ///     recognizes its own requests by parsing their identifiers, so with any other it never
    ///     removes a request and adds every request again on each `apply`.
    ///   - threadIdentifier: A thread the scheduler sets on every request, or `nil` to keep
    ///     the content's own.
    ///   - center: The notification center; the app's by default.
    ///   - deliveredRetention: How long delivered notifications of the namespace stay before
    ///     an `apply` removes them, or `nil` to leave them all. Two days by default; a negative
    ///     retention counts as zero.
    ///   - now: The scheduler's clock.
    public init(
      identifierPrefix: String, namespace: String, threadIdentifier: String? = nil,
      center: any AlertNotificationCenter = UNUserNotificationCenter.current(),
      deliveredRetention: Duration? = .seconds(2 * 86_400),
      now: @escaping @Sendable () -> Date = { Date() }
    ) {
      self.identifierPrefix = identifierPrefix
      self.namespace = namespace
      self.threadIdentifier = threadIdentifier
      self.center = center
      self.deliveredRetention = deliveredRetention
      self.now = now
      // In a task of its own: cancelling the one that called `deliver` mustn't cut the pause short.
      pause = { _ = await Task { try? await Task.sleep(for: Self.pauseBeforeALook) }.value }
    }

    /// Creates a scheduler for tests, which decide what the pause before a look is.
    package init(
      identifierPrefix: String, namespace: String, threadIdentifier: String? = nil,
      center: any AlertNotificationCenter,
      deliveredRetention: Duration? = .seconds(2 * 86_400),
      now: @escaping @Sendable () -> Date, pause: @escaping @Sendable () async -> Void
    ) {
      self.identifierPrefix = identifierPrefix
      self.namespace = namespace
      self.threadIdentifier = threadIdentifier
      self.center = center
      self.deliveredRetention = deliveredRetention
      self.now = now
      self.pause = pause
    }

    /// How many plans `apply` has accepted, for tests that interleave calls.
    package var submittedApplies: Int { generation }

    /// How many calls wait for the pump, for tests that interleave calls.
    package var waitingCalls: Int { waiting.count }

    /// Installs `plan` and reads it back.
    ///
    /// The batch reads authorization, the pending requests and, with a retention, the
    /// delivered notifications; removes the owned requests the plan no longer wants (all of
    /// them when alerts aren't allowed) and the owned delivered notifications older than the
    /// retention; adds every alert after the batch's start whose request doesn't already
    /// match; and reads the pending requests back. A request matches when it has the same
    /// identifier, a calendar trigger for the same instant, and the same content.
    ///
    /// From 2.5 seconds before its time, an alert that the center has is left to it, because the
    /// center may be delivering it by then. A plan without the alert doesn't remove its request,
    /// and a plan that changes its content doesn't add it again: then the alert is neither
    /// confirmed nor a failure. A plan that moves the alert still replaces its request, and the
    /// system then shows the alert at its new time only.
    ///
    /// - Parameters:
    ///   - plan: The plan, of this scheduler's namespace.
    ///   - content: The content of an alert's notification. The scheduler only sets the thread.
    ///     It runs on the scheduler's actor, so build it from values the closure captured. Ask
    ///     only for what the system keeps: macOS keeps no relevance score and no target content
    ///     identifier, so there an alert with either is never confirmed, and every `apply` adds
    ///     it again (<doc:AlertsWithinTheNotificationLimit>).
    /// - Returns: What the read-back confirmed.
    /// - Throws: ``NotificationSchedulerError``, before any call to the center, for a plan or
    ///   alert of another namespace or a repeated identity, including an empty plan of another
    ///   namespace.
    public func apply(
      _ plan: NotificationPlan,
      content: @Sendable (PlannedAlert) -> UNMutableNotificationContent
    ) async throws(NotificationSchedulerError) -> NotificationApplyReport {
      try validate(namespace: plan.namespace, alerts: plan.alerts)
      generation += 1
      let mine = generation
      await acquire()
      defer { release() }
      return await run(plan, generation: mine, content: content)
    }

    /// Posts alerts at once, unless the system shows them by itself or already has.
    ///
    /// For apps that also run ``InProcessAlertEngine``: an alert the plan left out still gets a
    /// notification when it comes due. An alert is skipped when its request is still pending,
    /// when the center accepted it and the scheduler hasn't withdrawn it, whether or not the
    /// center lists it, and when a delivered notification has its identifier and a date no
    /// earlier than 1.5 seconds before its fire date. A pending request for a later time, such as
    /// one from before the alert moved, doesn't count unless it comes due within 2.5 seconds, and
    /// posting the alert replaces it. Each posted request has the alert's identifier and the
    /// scheduler's thread, as an `apply`'s does, and no trigger.
    ///
    /// It doesn't check that an alert is due: pass the alerts the engine reports. It can run
    /// before or after an `apply` of a new plan, as long as both come from the same schedule. It
    /// waits for the calls that arrived before it, never supersedes an `apply`, and is never
    /// superseded.
    ///
    /// Sometimes an alert may be on its way and no list can say so: when its request is still
    /// pending after its time, because the system is behind after a sleep or a clock change, when
    /// the app was started again after the alert's time, or when the alert has moved and the
    /// system doesn't list the notification for its other time. Then `deliver` posts the other
    /// alerts first and looks for this one for about 30 seconds, while other calls run. It skips
    /// the alert as soon as the system has it, and posts it otherwise. After half that time it
    /// withdraws a request that the system still hasn't begun with, so that the two can't meet.
    ///
    /// Cancelling the task doesn't end the wait, or the alert could get lost. But when the Mac
    /// sleeps for five minutes or more meanwhile, or the system suspends the app that long, it's
    /// too late, and `deliver` skips the alert.
    ///
    /// - Throws: ``NotificationSchedulerError`` for an alert of another namespace or a repeated
    ///   identity, before any call to the center.
    public func deliver(
      _ alerts: [PlannedAlert],
      content: @Sendable (PlannedAlert) -> UNMutableNotificationContent
    ) async throws(NotificationSchedulerError) -> NotificationDeliveryReport {
      try validate(namespace: namespace, alerts: alerts)
      await acquire()
      defer { release() }

      let ordered = alerts.sorted(by: PlannedAlert.precedes)
      var failures: [NotificationIdentity: NotificationApplyFailure] = [:]
      guard Self.allowsAlerts(await center.authorizationStatus()) else {
        for alert in ordered { failures[alert.id] = .notAuthorized }
        return NotificationDeliveryReport(posted: [], skipped: [], failures: failures)
      }
      var posted: Set<NotificationIdentity> = []
      var read = await readPending()
      let delivered = await center.deliveredNotificationRecords()
      // The alerts that may be on their way, and the requests the center is late with.
      var waiting: [DueAlert] = []
      var overdue: [CenterAlert] = []
      for alert in ordered {
        let due = DueAlert(alert, prefix: identifierPrefix)
        // The call that is still looking for it decides.
        if awaited.contains(due.identifier) { continue }
        let request = read.requests?[due.identifier]
        if let pending = request.flatMap(CenterAlert.init) {
          // The center can begin with an overdue request at any moment, whichever time it has.
          if pending.time <= read.date {
            waiting.append(due)
            overdue.append(pending)
            continue
          }
          if pending == due.requested || pending.isDue(at: read.date) { continue }
        }
        if hasShown(due, at: read.date, delivered: delivered) { continue }
        // While a request is pending under the identifier, the center delivers nothing under it.
        if request == nil, mayBeDelivering(due, at: read.date, delivered: delivered) {
          waiting.append(due)
          continue
        }
        // This replaces a pending request for a later time, which isn't this alert's.
        failures[alert.id] = await post(due, at: read.date, content: content)
        if failures[alert.id] == nil { posted.insert(alert.id) }
      }

      // Other calls leave these alerts to this one until it's done with them.
      awaited.formUnion(waiting.map(\.identifier))
      for look in 1...Self.looks where !waiting.isEmpty {
        let last = read.date
        await pauseForOtherCalls()
        read = await readPending()
        if read.date.timeIntervalSince(last) >= Self.tooLate {
          awaited.subtract(waiting.map(\.identifier))
          waiting = []
          break
        }
        guard let requests = read.requests else { continue }
        let delivered = await center.deliveredNotificationRecords()
        overdue = []
        let found = waiting.filter { due in
          let request = requests[due.identifier]
          guard let pending = request.flatMap(CenterAlert.init) else {
            return request == nil && hasShown(due, at: read.date, delivered: delivered)
          }
          // A time ahead: the clock was set back, or a new plan moved the alert.
          guard pending.time <= read.date else { return true }
          overdue.append(pending)
          return false
        }.map(\.identifier)
        awaited.subtract(found)
        waiting.removeAll { found.contains($0.identifier) }
        if look >= Self.looksBeforeWithdrawing, look < Self.looks, !overdue.isEmpty {
          await center.removePendingNotificationRequests(
            withIdentifiers: overdue.map(\.identifier).sorted())
          held.subtract(overdue)
          overdue = []
        }
      }
      awaited.subtract(waiting.map(\.identifier))
      // The pump hasn't been released since the last look. What is pending stays the center's.
      let stuck = Set(overdue.map(\.identifier))
      for due in waiting where !stuck.contains(due.identifier) {
        failures[due.alert.id] = await post(due, at: read.date, content: content)
        if failures[due.alert.id] == nil { posted.insert(due.alert.id) }
      }
      return NotificationDeliveryReport(
        posted: ordered.filter { posted.contains($0.id) }.map(\.occurrenceID),
        skipped: ordered.filter { !posted.contains($0.id) && failures[$0.id] == nil }
          .map(\.occurrenceID),
        failures: failures)
    }

    /// Posts one alert at once, and returns why it couldn't.
    private func post(
      _ due: DueAlert, at date: Date,
      content: @Sendable (PlannedAlert) -> UNMutableNotificationContent
    ) async -> NotificationApplyFailure? {
      do {
        try await center.add(
          UNNotificationRequest(
            identifier: due.identifier, content: makeContent(due.alert, content), trigger: nil))
      } catch {
        return .addFailed(error.localizedDescription)
      }
      hold(due.requested, at: date)
      return nil
    }

    // MARK: The batch

    private func run(
      _ plan: NotificationPlan, generation mine: Int,
      content: @Sendable (PlannedAlert) -> UNMutableNotificationContent
    ) async -> NotificationApplyReport {
      var failures: [NotificationIdentity: NotificationApplyFailure] = [:]
      func superseded() -> NotificationApplyReport {
        NotificationApplyReport(
          verifiedAt: now(), confirmed: [], failures: failures, superseded: true,
          confirmedCoveredUntil: nil)
      }
      // A plan replaced while it waited makes no call; a batch stops before its next call.
      var isLatest: Bool { mine == generation }

      let start = now()
      let desired = plan.alerts.filter { $0.fireDate > start }
      let identifiers = desired.map { $0.id.requestIdentifier(prefix: identifierPrefix) }
      let requests = zip(desired, identifiers).map { alert, identifier in
        makeRequest(alert, identifier: identifier, content: content)
      }

      guard isLatest else { return superseded() }
      let allowed = Self.allowsAlerts(await center.authorizationStatus())
      guard isLatest else { return superseded() }
      // A read that fails leaves nothing known to be owned or matching.
      let owned = (await readPending().requests ?? [:]).filter { owns($0.key) }
      var delivered: [DeliveredNotificationRecord] = []
      if deliveredRetention != nil {
        guard isLatest else { return superseded() }
        delivered = await center.deliveredNotificationRecords()
      }

      // A due request stays: the center shows it at any moment, so a removal can come too late.
      let wanted = Set(identifiers)
      let removal = now()
      let obsolete = owned.filter { identifier, request in
        !allowed
          || (!wanted.contains(identifier) && CenterAlert(request)?.isDue(at: removal) != true)
      }
      if !obsolete.isEmpty {
        guard isLatest else { return superseded() }
        await center.removePendingNotificationRequests(withIdentifiers: obsolete.keys.sorted())
        held.subtract(obsolete.values.compactMap(CenterAlert.init))
      }
      if let retention = deliveredRetention {
        // A negative retention counts as zero.
        let cutoff = start.addingTimeInterval(-max(0, retention.timeInterval))
        let expired = delivered.filter { owns($0.identifier) && $0.date < cutoff }
          .map(\.identifier).sorted()
        if !expired.isEmpty {
          guard isLatest else { return superseded() }
          await center.removeDeliveredNotifications(withIdentifiers: expired)
        }
      }

      var left: Set<NotificationIdentity> = []
      if allowed {
        for (alert, request) in zip(desired, requests) {
          if let existing = owned[request.identifier], Self.matches(existing, request) { continue }
          // A second request would show an alert again that the center is delivering, or cost
          // both.
          let planned = CenterAlert(request)
          let addition = now()
          if has(planned, dueAt: addition)
            || (owned[request.identifier] == nil && mayComeFromAnEarlierRun(planned)
              && planned.map { $0.time <= addition } == true)
          {
            left.insert(alert.id)
            continue
          }
          guard isLatest else { return superseded() }
          do {
            try await center.add(request)
            hold(planned, at: addition)
            if let planned { toConfirm.insert(planned) }
          } catch {
            failures[alert.id] = .addFailed(error.localizedDescription)
          }
        }
      } else {
        for alert in desired { failures[alert.id] = .notAuthorized }
      }

      guard isLatest else { return superseded() }
      let (readBack, verifiedAt) = await readPending()
      let found = readBack ?? [:]
      var confirmed: [AlertOccurrenceID] = []
      var firstUnconfirmed: Date?
      for (alert, request) in zip(desired, requests) where alert.fireDate > verifiedAt {
        if allowed, let pending = found[request.identifier], Self.matches(pending, request) {
          confirmed.append(alert.occurrenceID)
          failures[alert.id] = nil
          continue
        }
        // Nothing failed: the center has it and shows it in a moment.
        if left.contains(alert.id) { continue }
        if failures[alert.id] == nil { failures[alert.id] = .unconfirmed }
        // The earliest, since a hand-made plan need not be sorted.
        firstUnconfirmed = min(firstUnconfirmed ?? alert.fireDate, alert.fireDate)
      }
      let covered = min(plan.coveredUntil, firstUnconfirmed ?? plan.coveredUntil)
      return NotificationApplyReport(
        verifiedAt: verifiedAt, confirmed: confirmed, failures: failures, superseded: false,
        confirmedCoveredUntil: readBack == nil ? nil : max(verifiedAt, covered))
    }

    // MARK: The center's alerts

    /// Reads the pending requests: the first under each identifier, or `nil` when the read
    /// fails, and the clock after it. The center has what it lists, and may be showing the due
    /// alerts it doesn't list any more. But it has an alert that a batch has just added only if
    /// this read lists it, or if its time has come.
    private func readPending() async -> (requests: [String: UNNotificationRequest]?, date: Date) {
      let listed = try? await center.pendingNotificationRequests()
      let date = now()
      held.subtract(toConfirm.filter { $0.time > date })
      toConfirm = []
      guard let listed else { return (nil, date) }
      let requests = Dictionary(listed.map { ($0.identifier, $0) }) { first, _ in first }
      earliestRead = min(earliestRead ?? date, date)
      if followsAnEarlierRun == nil {
        followsAnEarlierRun = requests.keys.contains { owns($0) }
      }
      held = held.filter { $0.isDue(at: date) }
      held.formUnion(requests.values.filter { owns($0.identifier) }.compactMap(CenterAlert.init))
      return (requests, date)
    }

    /// Whether the center has the alert and it's due: the center is showing it, will in a moment,
    /// or has shown it.
    private func has(_ alert: CenterAlert?, dueAt date: Date) -> Bool {
      guard let alert else { return false }
      return held.contains(alert) && alert.isDue(at: date)
    }

    /// Whether the center is showing the alert or has shown it, as far as the scheduler knows: it
    /// has the alert and it's due, or a delivered notification is this occurrence.
    private func hasShown(
      _ due: DueAlert, at date: Date, delivered: [DeliveredNotificationRecord]
    ) -> Bool {
      has(due.requested, dueAt: date)
        || Self.lists(
          delivered, due.identifier,
          from: due.alert.fireDate.addingTimeInterval(-CatchUpPolicy.earlyLeeway))
    }

    /// Whether the center may be delivering an alert under the identifier that no list has: this
    /// one for another time, or one that an earlier run of the app scheduled.
    private func mayBeDelivering(
      _ due: DueAlert, at date: Date, delivered: [DeliveredNotificationRecord]
    ) -> Bool {
      mayComeFromAnEarlierRun(due.requested)
        || held.contains {
          $0.identifier == due.identifier && $0.isDue(at: date)
            && !Self.lists(
              delivered, $0.identifier, from: $0.time.addingTimeInterval(-CenterAlert.lead))
        }
    }

    /// Whether an earlier run of the app may have given the alert to the center, or posted it: it
    /// had scheduled alerts, and this scheduler hasn't read the pending requests before the alert
    /// was due.
    private func mayComeFromAnEarlierRun(_ alert: CenterAlert?) -> Bool {
      guard let alert, let earliestRead, followsAnEarlierRun == true else { return false }
      return earliestRead.timeIntervalSince(alert.time) >= -CenterAlert.lead
    }

    private static func lists(
      _ delivered: [DeliveredNotificationRecord], _ identifier: String, from date: Date
    ) -> Bool {
      delivered.contains { $0.identifier == identifier && $0.date >= date }
    }

    /// The center accepted the alert's request. It replaced the one pending under the identifier,
    /// unless that one's time had come.
    private func hold(_ alert: CenterAlert?, at date: Date) {
      if followsAnEarlierRun == nil { followsAnEarlierRun = false }
      guard let alert else { return }
      held = held.filter { $0.identifier != alert.identifier || $0.time <= date }
      held.insert(alert)
    }

    // MARK: Requests

    private func owns(_ identifier: String) -> Bool {
      NotificationIdentity(requestIdentifier: identifier, prefix: identifierPrefix)?.namespace
        == namespace
    }

    private func makeContent(
      _ alert: PlannedAlert, _ content: @Sendable (PlannedAlert) -> UNMutableNotificationContent
    ) -> UNMutableNotificationContent {
      let body = content(alert)
      if let threadIdentifier { body.threadIdentifier = threadIdentifier }
      return body
    }

    private func makeRequest(
      _ alert: PlannedAlert, identifier: String,
      content: @Sendable (PlannedAlert) -> UNMutableNotificationContent
    ) -> UNNotificationRequest {
      UNNotificationRequest(
        identifier: identifier, content: makeContent(alert, content),
        trigger: Self.trigger(at: alert.fireDate))
    }

    private static let utc = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0) ?? .gmt

    /// A non-repeating Gregorian calendar trigger in UTC at `date`, rounded up to a whole
    /// second: `(s − 0.001).rounded(.up)` in double arithmetic, with `s` the date's
    /// `timeIntervalSinceReferenceDate` (RFC 0003 §4.5 Requests). Up to about a millisecond
    /// past a whole second counts as on it, so arithmetic noise doesn't add a second.
    static func trigger(at date: Date) -> UNCalendarNotificationTrigger {
      let seconds = (date.timeIntervalSinceReferenceDate - 0.001).rounded(.up)
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = utc
      var components = calendar.dateComponents(
        [.year, .month, .day, .hour, .minute, .second],
        from: Date(timeIntervalSinceReferenceDate: seconds))
      components.calendar = calendar
      components.timeZone = utc
      return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    }

    /// The instant a calendar trigger names, read with its components' calendar in their time
    /// zone, or `nil` when they lack either: the scheduler doesn't guess when the system fires
    /// such a trigger, so it never matches and the scheduler replaces it.
    static func instant(of trigger: UNCalendarNotificationTrigger) -> Date? {
      var components = trigger.dateComponents
      guard var calendar = components.calendar, let zone = components.timeZone else { return nil }
      calendar.timeZone = zone
      components.calendar = nil
      components.timeZone = nil
      return calendar.date(from: components)
    }

    /// Whether a pending request matches the desired one: the same identifier, a non-repeating
    /// calendar trigger for the same instant, and the same content. Attachments aren't
    /// compared, because the system moves their files.
    static func matches(_ pending: UNNotificationRequest, _ desired: UNNotificationRequest) -> Bool
    {
      guard pending.identifier == desired.identifier,
        let found = pending.trigger as? UNCalendarNotificationTrigger, !found.repeats,
        let wanted = desired.trigger as? UNCalendarNotificationTrigger,
        let foundDate = instant(of: found), foundDate == instant(of: wanted)
      else { return false }
      let a = pending.content
      let b = desired.content
      return a.title == b.title && a.subtitle == b.subtitle && a.body == b.body
        && a.sound == b.sound && a.badge == b.badge && a.threadIdentifier == b.threadIdentifier
        && a.categoryIdentifier == b.categoryIdentifier
        && NSDictionary(dictionary: a.userInfo).isEqual(to: b.userInfo)
        && a.interruptionLevel == b.interruptionLevel && a.relevanceScore == b.relevanceScore
        && a.targetContentIdentifier == b.targetContentIdentifier
        && a.filterCriteria == b.filterCriteria
    }

    /// Whether authorization lets the app schedule alerts.
    static func allowsAlerts(_ status: UNAuthorizationStatus) -> Bool {
      switch status {
      case .authorized, .provisional: return true
      case .denied, .notDetermined: return false
      default:
        #if os(iOS) || os(visionOS)
          return status == .ephemeral
        #else
          return false
        #endif
      }
    }

    // MARK: Validation and the pump

    private func validate(
      namespace found: String, alerts: [PlannedAlert]
    ) throws(NotificationSchedulerError) {
      guard found == namespace else {
        throw .namespaceMismatch(expected: namespace, found: found)
      }
      for alert in alerts where alert.id.namespace != namespace {
        throw .namespaceMismatch(expected: namespace, found: alert.id.namespace)
      }
      var seen = Set<NotificationIdentity>()
      for alert in alerts where !seen.insert(alert.id).inserted {
        throw .duplicateIdentity(alert.id)
      }
    }

    /// Waits for the batch in progress; batches run one at a time, in the order they arrive.
    private func acquire() async {
      guard busy else {
        busy = true
        return
      }
      await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the pump to the next waiting call, or frees it.
    private func release() {
      if waiting.isEmpty {
        busy = false
      } else {
        waiting.removeFirst().resume()
      }
    }

    /// Pauses before a look, while other calls take their turn, and then waits for the pump again.
    private func pauseForOtherCalls() async {
      release()
      await pause()
      await acquire()
    }
  }

  /// An alert the center has (RFC 0003 §4.5): its request's identifier, and its time, which is
  /// the instant its request's trigger names.
  nonisolated private struct CenterAlert: Hashable {
    var identifier: String
    var time: Date

    /// The alert of a pending request, or `nil` when its trigger names no instant.
    init?(_ request: UNNotificationRequest) {
      guard let trigger = request.trigger as? UNCalendarNotificationTrigger, !trigger.repeats,
        let time = NotificationScheduler.instant(of: trigger)
      else { return nil }
      identifier = request.identifier
      self.time = time
    }

    /// An alert at the time its request has, or would have.
    init?(identifier: String, fireDate: Date) {
      let trigger = NotificationScheduler.trigger(at: fireDate)
      guard let time = NotificationScheduler.instant(of: trigger) else { return nil }
      self.identifier = identifier
      self.time = time
    }

    /// How long before its time an alert is due: the engine reports one up to 1.5 seconds before
    /// its fire date, and a trigger rounds up by at most one.
    static let lead = CatchUpPolicy.earlyLeeway + 1

    /// From 2.5 seconds before the alert's time until a day after it.
    func isDue(at date: Date) -> Bool {
      let late = date.timeIntervalSince(time)
      return late >= -Self.lead && late < 86_400
    }
  }

  /// An alert passed to `deliver`, with its request's identifier and the alert the center has if
  /// an `apply` gave it that request.
  nonisolated private struct DueAlert {
    let alert: PlannedAlert
    let identifier: String
    let requested: CenterAlert?

    init(_ alert: PlannedAlert, prefix: String) {
      self.alert = alert
      identifier = alert.id.requestIdentifier(prefix: prefix)
      requested = CenterAlert(identifier: identifier, fireDate: alert.fireDate)
    }
  }

  nonisolated extension AlertSound {
    /// The notification sound for this alert sound: none, the default, or the named file. On
    /// watchOS, where named notification sounds aren't available, a named sound plays the
    /// default.
    public var notificationSound: UNNotificationSound? {
      switch self {
      case .none: return nil
      case .system: return .default
      case .named(let name):
        #if os(watchOS)
          return .default
        #else
          return UNNotificationSound(named: UNNotificationSoundName(name))
        #endif
      }
    }
  }
#endif
