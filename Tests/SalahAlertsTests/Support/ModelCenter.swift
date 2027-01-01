#if canImport(UserNotifications) && !os(tvOS)
  import Foundation
  import SalahAlerts
  import UserNotifications

  /// A clock that tests set by hand, shared by a scheduler and a modelled center.
  nonisolated final class TestClock: @unchecked Sendable {
    // @unchecked: every access to `value` holds `lock`.
    private let lock = NSLock()
    private var value: Date

    init(_ date: Date) {
      value = date
    }

    var now: Date {
      lock.withLock { value }
    }

    func set(_ date: Date) {
      lock.withLock { value = date }
    }

    func advance(by interval: TimeInterval) {
      lock.withLock { value += interval }
    }
  }

  /// The modelled notification center of `Vectors/README.md` (Reconciliation vectors).
  ///
  /// It keeps pending requests by identifier, replaces one on an add with the same identifier,
  /// and logs every call. It delivers an alert as macOS does, by its clock and without a test
  /// asking for it: at its time the request leaves the pending requests, and the alert comes
  /// out and is listed as delivered only half a second later. In between no read lists it, and a
  /// request added under its identifier costs the alert, and itself unless its time is still
  /// ahead. Adds can fail, be ignored or be dropped; reads can fail; one call can be held until
  /// the test releases it; and the center can be late, as after a sleep.
  ///
  /// A class with a lock rather than an actor: `UNNotificationRequest` isn't `Sendable`, so an
  /// actor's methods couldn't take or return it across the protocol's nonisolated requirements.
  nonisolated final class ModelCenter: AlertNotificationCenter, @unchecked Sendable {
    // @unchecked: every stored property is read and written while holding `lock`, and the
    // requests it holds are immutable once created.
    struct AddFailure: Error, CustomStringConvertible {
      var identifier: String
      var description: String { "The model center rejected \(identifier)." }
    }

    struct ReadFailure: Error {}

    /// How long the center takes for what it does. The defaults are the README's model.
    struct Timing: Sendable {
      /// From an alert's time until its request leaves the pending requests; `nil` for a center
      /// that never gets to it.
      var takes: TimeInterval? = 0
      /// From then, or from an immediate request's add, until the alert comes out.
      var delivers: TimeInterval = 0.5
      /// Whether the delivered notifications list an alert that has come out. An app has to
      /// expect that they don't when Notification Center is off for it.
      var lists = true
      /// Whether a request added under the identifier of an alert that is being delivered ends
      /// that delivery. Quiet notifications skip the steps in which macOS does that.
      var cancels = true
      /// One call: half of it passes before the call does its work, and half after.
      var call: TimeInterval = 0
    }

    private struct Scheduled {
      var request: UNNotificationRequest
      var fireDate: Date?
      var added: Date
    }

    /// An alert that the center is delivering, and when it comes out.
    private struct Delivery {
      var record: DeliveredNotificationRecord
      var ends: Date
    }

    private let lock = NSLock()
    private let clock: TestClock
    private let timing: Timing
    private var authorization: UNAuthorizationStatus
    private var scheduled: [String: Scheduled] = [:]
    private var deliveries: [Delivery] = []
    private var deliveredRecords: [DeliveredNotificationRecord] = []
    private var shownIdentifiers: [String] = []
    private var awake = Date.distantPast
    private var readsUntilAwake: Int?
    private var postedRequests: [UNNotificationRequest] = []
    private var failAdds: Set<String> = []
    private var ignoreAdds: Set<String> = []
    private var dropAdds: Set<String> = []
    private var failReads: Set<Int> = []
    private var log: [JSON] = []
    private var reads = 0
    private var readTimes: [ContinuousClock.Instant] = []
    private var stepReads = 0
    private var stepCalls = 0
    private var readBackAt: Date?
    private var suspendAtCall: Int?
    private var suspension: CheckedContinuation<Void, Never>?
    private var suspended = false

    init(
      clock: TestClock, authorization: UNAuthorizationStatus = .authorized,
      pending: [UNNotificationRequest] = [], delivered: [DeliveredNotificationRecord] = [],
      timing: Timing = Timing()
    ) {
      self.clock = clock
      self.authorization = authorization
      self.timing = timing
      for request in pending {
        scheduled[request.identifier] = Scheduled(
          request: request, fireDate: Self.fireDate(of: request), added: .distantPast)
      }
      deliveredRecords = delivered
    }

    var pending: [String: UNNotificationRequest] {
      lock.withLock {
        passTime()
        return scheduled.mapValues(\.request)
      }
    }
    /// The delivered notifications, once what the center is delivering now has come out.
    var delivered: [DeliveredNotificationRecord] {
      lock.withLock {
        passTime()
        guard timing.lists else { return deliveredRecords }
        return deliveries.reduce(into: deliveredRecords) { Self.list($1.record, in: &$0) }
      }
    }
    /// One identifier for each banner, in the order the center showed them, once what it's
    /// delivering now has come out.
    var shown: [String] {
      lock.withLock {
        passTime()
        return shownIdentifiers + deliveries.map(\.record.identifier)
      }
    }
    /// The immediate requests the center accepted, in order.
    var posted: [UNNotificationRequest] { lock.withLock { postedRequests } }
    var calls: [JSON] { lock.withLock { log } }
    /// When the pending requests were read, in real time.
    var pendingReadTimes: [ContinuousClock.Instant] { lock.withLock { readTimes } }
    var isSuspended: Bool { lock.withLock { suspended } }

    func configure(
      failAdds: Set<String>, ignoreAdds: Set<String>, dropAdds: Set<String>, failReads: Set<Int>
    ) {
      lock.withLock {
        self.failAdds = failAdds
        self.ignoreAdds = ignoreAdds
        self.dropAdds = dropAdds
        self.failReads = failReads
      }
    }

    func setAuthorization(_ status: UNAuthorizationStatus) {
      lock.withLock { authorization = status }
    }

    /// Starts a step: the read-back (the step's second pending read) moves the clock to
    /// `readBackAt`, and the step's `suspendAtCall`-th call waits for `release()`. A center
    /// that's `late` begins with nothing until it has answered that many pending reads, or until
    /// `endStep()`.
    func beginStep(readBackAt: Date?, suspendAtCall: Int? = nil, late: Int? = nil) {
      lock.withLock {
        self.readBackAt = readBackAt
        self.suspendAtCall = suspendAtCall
        stepReads = 0
        stepCalls = 0
        if let late {
          awake = .distantFuture
          readsUntilAwake = late
        }
      }
    }

    /// Ends a step: a center that's still late gets to the alerts that came due.
    func endStep() {
      lock.withLock {
        guard readsUntilAwake != nil else { return }
        readsUntilAwake = nil
        awake = clock.now
        // Now, since the clock may be set back before the next call.
        passTime()
      }
    }

    /// The center sleeps with the Mac: it begins with nothing until `wake(after:)`.
    func sleep() {
      lock.withLock {
        passTime()
        awake = .distantFuture
      }
    }

    /// The center gets to the alerts it slept through `delay` seconds from now.
    func wake(after delay: TimeInterval = 0) {
      lock.withLock { awake = clock.now + delay }
    }

    /// Pending requests are gone, and not through the scheduler, as when another writer removes
    /// them.
    func lose(_ identifiers: [String]) {
      lock.withLock {
        passTime()
        for identifier in identifiers { scheduled[identifier] = nil }
      }
    }

    /// The person clears Notification Center.
    func clearDelivered() {
      lock.withLock {
        passTime()
        deliveredRecords = []
      }
    }

    func release() {
      let continuation = lock.withLock {
        suspended = false
        defer { suspension = nil }
        return suspension
      }
      continuation?.resume()
    }

    /// Counts a call, and holds it when it's the step's `suspendAtCall`-th. Half of the call's
    /// time passes here, before its work; `leave()` lets the other half pass.
    private func enter() async {
      clock.advance(by: timing.call / 2)
      let hold = lock.withLock {
        stepCalls += 1
        return stepCalls == suspendAtCall
      }
      guard hold else { return }
      await withCheckedContinuation { continuation in
        lock.withLock {
          suspension = continuation
          suspended = true
        }
      }
    }

    private func leave() {
      clock.advance(by: timing.call / 2)
    }

    // MARK: AlertNotificationCenter

    func authorizationStatus() async -> UNAuthorizationStatus {
      await enter()
      defer { leave() }
      return lock.withLock {
        log.append("authorizationStatus")
        return authorization
      }
    }

    func pendingNotificationRequests() async throws -> [UNNotificationRequest] {
      await enter()
      defer { leave() }
      let (requests, fails) = lock.withLock {
        log.append("pendingRequests")
        reads += 1
        readTimes.append(.now)
        stepReads += 1
        if stepReads == 2, let readBackAt { clock.set(readBackAt) }
        passTime()
        defer {
          if let left = readsUntilAwake {
            readsUntilAwake = left > 1 ? left - 1 : nil
            if left == 1 {
              awake = clock.now
              passTime()
            }
          }
        }
        return (
          scheduled.values.map(\.request).sorted { $0.identifier < $1.identifier },
          failReads.contains(reads)
        )
      }
      if fails { throw ReadFailure() }
      return requests
    }

    func add(_ request: UNNotificationRequest) async throws {
      await enter()
      defer { leave() }
      let failed = lock.withLock { () -> Bool in
        passTime()
        let fireDate = Self.fireDate(of: request)
        if let fireDate {
          log.append(
            .object([
              "add": .string(request.identifier), "fireDate": .string(Instant.text(fireDate)),
            ]))
        } else {
          log.append(.object(["addImmediate": .string(request.identifier)]))
        }
        if failAdds.contains(request.identifier) { return true }
        if ignoreAdds.contains(request.identifier) { return false }
        scheduled[request.identifier] = nil
        if request.trigger == nil { postedRequests.append(request) }
        // The new request ends a delivery under its identifier, and is lost with it if the center
        // would begin with it now.
        let meetsDelivery =
          timing.cancels && deliveries.contains { $0.record.identifier == request.identifier }
        if meetsDelivery {
          deliveries.removeAll { $0.record.identifier == request.identifier }
        }
        if dropAdds.contains(request.identifier) { return false }
        let now = clock.now
        if request.trigger == nil {
          if !meetsDelivery { begin(request.identifier, dated: now, at: now) }
        } else if !meetsDelivery || fireDate.map({ $0 > now }) == true {
          scheduled[request.identifier] = Scheduled(
            request: request, fireDate: fireDate, added: now)
        }
        return false
      }
      if failed { throw AddFailure(identifier: request.identifier) }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) async {
      await enter()
      defer { leave() }
      lock.withLock {
        passTime()
        log.append(.object(["removePending": .array(identifiers.map(JSON.string))]))
        // A delivery that has begun goes on.
        for identifier in identifiers { scheduled[identifier] = nil }
      }
    }

    func deliveredNotificationRecords() async -> [DeliveredNotificationRecord] {
      await enter()
      defer { leave() }
      return lock.withLock {
        passTime()
        log.append("deliveredNotifications")
        return deliveredRecords
      }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) async {
      await enter()
      defer { leave() }
      lock.withLock {
        passTime()
        log.append(.object(["removeDelivered": .array(identifiers.map(JSON.string))]))
        let removed = Set(identifiers)
        deliveredRecords.removeAll { removed.contains($0.identifier) }
      }
    }

    // MARK: Model (called while holding the lock)

    /// Does what the center did by now: begins with every request whose time has come, by fire
    /// date and identifier, and shows the alerts whose delivery has ended. A request counts from
    /// its fire date, or from when it was added or the center woke, if that's later; then its
    /// notification is dated when the center began with it.
    private func passTime() {
      let now = clock.now
      if let takes = timing.takes {
        let due = scheduled.compactMap { identifier, scheduled -> (Date, Date, String, Date)? in
          guard let fireDate = scheduled.fireDate else { return nil }
          let counts = max(fireDate, scheduled.added, awake)
          let begins = counts + takes
          guard counts < .distantFuture, begins <= now else { return nil }
          return (begins, fireDate, identifier, counts == fireDate ? fireDate : begins)
        }
        for (begins, _, identifier, date) in due.sorted(by: {
          ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2)
        }) {
          scheduled[identifier] = nil
          begin(identifier, dated: date, at: begins)
        }
        // It has caught up, so the wake says nothing about what comes due later.
        if awake < .distantFuture, awake + takes <= now { awake = .distantPast }
      }
      for delivery in deliveries where delivery.ends <= now {
        shownIdentifiers.append(delivery.record.identifier)
        if timing.lists { Self.list(delivery.record, in: &deliveredRecords) }
      }
      deliveries.removeAll { $0.ends <= now }
    }

    private func begin(_ identifier: String, dated date: Date, at begins: Date) {
      deliveries.append(
        Delivery(
          record: DeliveredNotificationRecord(identifier: identifier, date: date),
          ends: begins + timing.delivers))
    }

    /// A delivered notification replaces an older one with the same identifier.
    private static func list(
      _ record: DeliveredNotificationRecord, in records: inout [DeliveredNotificationRecord]
    ) {
      records.removeAll { $0.identifier == record.identifier }
      records.append(record)
    }

    /// When the modelled center fires a calendar trigger: in its components' time zone, else its
    /// calendar's, else the device's. (The scheduler itself reads only triggers that carry both
    /// a calendar and a zone; RFC 0003 §4.5 Matching.)
    static func fireDate(of request: UNNotificationRequest) -> Date? {
      guard let trigger = request.trigger as? UNCalendarNotificationTrigger else { return nil }
      var components = trigger.dateComponents
      var calendar = components.calendar ?? Calendar(identifier: .gregorian)
      calendar.timeZone = components.timeZone ?? components.calendar?.timeZone ?? .current
      components.calendar = nil
      components.timeZone = nil
      return calendar.date(from: components)
    }

    /// A request like the scheduler's: a non-repeating UTC calendar trigger and plain content.
    static func request(
      _ identifier: String, fireDate: Date, title: String, body: String, thread: String
    ) -> UNNotificationRequest {
      var calendar = Calendar(identifier: .gregorian)
      let utc = TimeZone(identifier: "UTC") ?? .current
      calendar.timeZone = utc
      var components = calendar.dateComponents(
        [.year, .month, .day, .hour, .minute, .second], from: fireDate)
      components.calendar = calendar
      components.timeZone = utc
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.threadIdentifier = thread
      return UNNotificationRequest(
        identifier: identifier, content: content,
        trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false))
    }
  }

  extension JSON: ExpressibleByStringLiteral {
    init(stringLiteral value: String) {
      self = .string(value)
    }
  }
#endif
