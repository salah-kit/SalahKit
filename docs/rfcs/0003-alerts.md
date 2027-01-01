# RFC 0003: SalahAlerts

- **Status:** Draft, shipped in 0.2.0. `CalculatedPhone` schedules alerts through it, and `MenuBar` (0.3.0) runs the in-process engine beside the scheduler; the retained-exclusion amendment ships in 0.4.0, used by MenuBar and Salah 1.1.0. Open until shipped apps report (STANDARD.md, Releases).
- **Products:** SalahAlerts.
- **Discussion:** [salah-kit/SalahKit#8](https://github.com/salah-kit/SalahKit/discussions/8).
- **Started:** 2026-10-14.
- **Depends on:** RFC 0001 (SalahCore: owning days, coverage gaps and their kinds).

SalahAlerts turns a prayer schedule into alerts: the complete alert schedule an always-running app can follow, and the smaller set of requests an operating system can keep. This RFC fixes its API and behavior. The JSON vectors in `Vectors/alerts/` and `Vectors/reconciliation/` encode them.

"Core §4.6" points to RFC 0001.

---

## 1. Summary

An app chooses, per prayer, whether it wants an alert at the prayer's time, a reminder before it and a reminder after it. `AlertPlanner` turns those settings and a `PrayerSchedule` into an `AlertSchedule`: every enabled alert in a range, with no request cap, and the intervals where alerts can't be known because the source has a gap. From that schedule it plans a `NotificationPlan`: the alerts that fit an app-assigned request budget, chosen so that the next two days are complete, and the instant until which the plan is complete.

`NotificationScheduler` installs a plan through `UNUserNotificationCenter` under stable identifiers, reads the requests back, and reports only what it confirmed. `InProcessAlertEngine` follows the complete schedule inside a running app, catches up after sleep, and reports each due alert once.

Nothing is invented. A missing prayer time never becomes an alert, and it shortens the coverage the planner reports. A failed or unverified request shortens the coverage the scheduler reports.

## 2. Scope

In SalahAlerts 0.2:
- settings and identity (`AlertKind`, `AlertSound`, `AlertSettings`, `AlertSubject`, `NotificationIdentity`, `AlertOccurrenceID`, `PlannedAlert`);
- planning (`AlertPlanner`, `AlertSchedule`, `AlertGap`, `AlertBudget`, `NotificationPlan`, `AlertPlanningError`);
- installing requests (`NotificationScheduler`, `AlertNotificationCenter`, `NotificationApplyReport`, `NotificationDeliveryReport`, `NotificationApplyFailure`, `NotificationSchedulerError`);
- running alerts in process (`InProcessAlertEngine`, `CatchUpPolicy`, `AlertClock`, `SystemAlertClock`).

Not in SalahAlerts, and left to apps: asking for notification authorization, notification wording, sound files and security-scoped custom files, audio playback, which process owns a namespace, and when to replan or refresh in the background. The package ships no sounds and no adhan recordings.

Platforms: the planner, the identities and the engine are plain Swift and build on every platform SalahKit supports, Linux included. `NotificationScheduler` and the `AlertNotificationCenter` protocol need UserNotifications with notification content, so they exist where `UserNotifications` can be imported, except tvOS, where notifications carry no title, body or sound and delivered notifications can't be read.

## 3. Public API

Every value type is `nonisolated` and `Sendable`, as in SalahCore (Core §3). The scheduler is an actor; the engine is `@MainActor`.

```swift
import Foundation
import SalahCore

// MARK: Settings

nonisolated public enum AlertKind: String, Codable, Hashable, CaseIterable, Comparable, Sendable {
  case atTime, before, after            // Comparable in this order
}

/// Codable as "none", "system" or {"named": "file.caf"}.
nonisolated public enum AlertSound: Codable, Hashable, Sendable {
  case none, system
  case named(String)                    // the app supplies the file; platform limits apply
}

/// Codable with offsets in seconds: {"atTime": true, "before": 600, "after": null,
/// "sound": "system", "beforeSound": "none", "afterSound": {"named": "chime.caf"}}.
nonisolated public struct AlertSettings: Codable, Hashable, Sendable {
  public var atTime: Bool
  public var before: Duration?          // a positive offset, at most the planner's maximum
  public var after: Duration?
  public var sound: AlertSound
  public var beforeSound: AlertSound
  public var afterSound: AlertSound
  public init(atTime: Bool = true, before: Duration? = nil, after: Duration? = nil,
              sound: AlertSound = .system, beforeSound: AlertSound = .system,
              afterSound: AlertSound = .system)
}

/// What the settings are asked about: a prayer of an owning day, with its observance.
nonisolated public struct AlertSubject: Hashable, Sendable {
  public var scheduleDay: CivilDay
  public var prayer: PrayerKind
  public var observance: PrayerObservance
  public init(scheduleDay: CivilDay, prayer: PrayerKind, observance: PrayerObservance = .ordinary)
}

// MARK: Identity

/// A logical request: the same when its time, reminder offset or text changes.
nonisolated public struct NotificationIdentity: Codable, Hashable, Comparable, Sendable {
  public var namespace: String
  public var scheduleDay: CivilDay      // the event's owning day, even after midnight
  public var prayer: PrayerKind
  public var kind: AlertKind
  public init(namespace: String, scheduleDay: CivilDay, prayer: PrayerKind, kind: AlertKind)
  /// Not empty, and no "/".
  public static func isValidNamespace(_ namespace: String) -> Bool
  /// "<prefix><namespace>/<scheduleDay>/<prayer>/<kind>", e.g. "salah.prayers/2026-06-02/dhuhr/before".
  public func requestIdentifier(prefix: String) -> String
  public init?(requestIdentifier: String, prefix: String)
}

/// A concrete delivery: the logical request and its fire date.
nonisolated public struct AlertOccurrenceID: Codable, Hashable, Sendable {
  public var notification: NotificationIdentity
  public var fireDate: Date
  public init(notification: NotificationIdentity, fireDate: Date)
}

nonisolated public struct PlannedAlert: Hashable, Identifiable, Sendable {
  public var id: NotificationIdentity
  public var event: PrayerEvent
  public var kind: AlertKind { get }    // id.kind
  public var fireDate: Date
  public var sound: AlertSound
  public var occurrenceID: AlertOccurrenceID { get }
  public init(id: NotificationIdentity, event: PrayerEvent, fireDate: Date, sound: AlertSound)
}

// MARK: Planning

/// Fire dates at which alerts of one kind may be due but can't be known.
nonisolated public struct AlertGap: Hashable, Sendable {
  public var interval: DateInterval     // half-open: [start, end)
  public var kind: AlertKind
  public var day: CivilDay              // the owning day whose events are unknown
  public var prayers: Set<PrayerKind>   // the prayers whose alerts of `kind` may fall in it
  public var reason: ScheduleGapReason
  public init(interval: DateInterval, kind: AlertKind, day: CivilDay,
              prayers: Set<PrayerKind>, reason: ScheduleGapReason)
}

/// Every enabled, known alert in the requested range, without a request cap.
nonisolated public struct AlertSchedule: Hashable, Sendable {
  public var namespace: String          // kept even when there are no alerts
  public var alerts: [PlannedAlert]     // by fire date, then identity
  public var requestedRange: DateInterval   // half-open, after the query limit
  public var gaps: [AlertGap]
  public init(namespace: String, alerts: [PlannedAlert], requestedRange: DateInterval,
              gaps: [AlertGap])
}

nonisolated public struct AlertBudget: Hashable, Sendable {
  public var maxPending: Int            // the app's allowance for this namespace
  public var nearTermWindow: Duration
  public var horizon: Duration
  public init(maxPending: Int = 60, nearTermWindow: Duration = .seconds(2 * 86_400),
              horizon: Duration = .seconds(14 * 86_400))
}

nonisolated public struct NotificationPlan: Hashable, Sendable {
  public var namespace: String
  public var effectiveRange: DateInterval
  public var alerts: [PlannedAlert]     // the selected requests, by fire date, then identity
  /// Every enabled alert before this instant is known and selected or excluded as handled.
  public var coveredUntil: Date
  public var coverageByKind: [AlertKind: Date]
  public init(namespace: String, effectiveRange: DateInterval, alerts: [PlannedAlert],
              coveredUntil: Date, coverageByKind: [AlertKind: Date])
}

nonisolated public enum AlertPlanningError: Error, Hashable, Sendable {
  case invalidNamespace(String)
  case invalidMaximumReminderOffset(Duration)        // negative or above 7 days
  case reminderOffsetOutOfRange(AlertSubject, AlertKind, Duration)
}

nonisolated public struct AlertPlanner: Sendable {
  /// The largest maximumReminderOffset the planner accepts: seven days.
  public static let reminderOffsetLimit: Duration
  public init()
  public func schedule(_ schedule: PrayerSchedule, namespace: String,
                       from start: Date, to end: Date,
                       maximumReminderOffset: Duration = .seconds(2 * 3600),
                       settings: (AlertSubject) -> AlertSettings?)
    throws(AlertPlanningError) -> AlertSchedule
  public func notificationPlan(_ schedule: AlertSchedule, from now: Date,
                               budget: AlertBudget = AlertBudget(),
                               excluding handledOccurrences: Set<AlertOccurrenceID> = [])
    -> NotificationPlan
}

// MARK: In process

nonisolated public struct CatchUpPolicy: Hashable, Sendable {
  public var atTimeGrace: Duration      // default 5 minutes
  public var reminderGrace: Duration    // default 2 minutes
  public init(atTimeGrace: Duration = .seconds(5 * 60), reminderGrace: Duration = .seconds(2 * 60))
}

/// The engine's time: the current instant and one wake-up at a wall-clock date.
@MainActor public protocol AlertClock {
  var now: Date { get }
  /// Calls `action` at `date` or a little after, replacing the wake-up armed before;
  /// nil disarms.
  func wake(at date: Date?, perform action: @escaping @MainActor @Sendable () -> Void)
}

/// The real clock: wakes with a 0.75-second tolerance.
@MainActor public final class SystemAlertClock: AlertClock { public init() }

@MainActor public final class InProcessAlertEngine {
  public init(catchUp: CatchUpPolicy = CatchUpPolicy(), clock: any AlertClock = SystemAlertClock(),
              onDue: @escaping @MainActor ([PlannedAlert]) -> Void)
  public func update(_ schedule: AlertSchedule)
  /// Call on wake, on a clock change and on becoming active. nil uses the engine's clock.
  public func resync(now: Date? = nil)
  /// On a clock change, retain prior handled keys before checking due alerts.
  public func excludeHandledOccurrencesFromNotifications()
  /// Exclusions for every notification plan; nil uses the engine's clock.
  public func notificationExclusions(at now: Date? = nil) -> Set<AlertOccurrenceID>
  /// The default audio precedence: the latest fire date; at one instant at-time, then before,
  /// then after.
  nonisolated public static func preferredAlert(among alerts: some Sequence<PlannedAlert>)
    -> PlannedAlert?
}
```

On Apple platforms with UserNotifications, except tvOS:

```swift
import UserNotifications

/// What the scheduler reads from a delivered notification.
nonisolated public struct DeliveredNotificationRecord: Hashable, Sendable {
  public var identifier: String
  public var date: Date
  public init(identifier: String, date: Date)
}

/// The part of UNUserNotificationCenter the scheduler uses; tests inject failures through it.
nonisolated public protocol AlertNotificationCenter: AnyObject, Sendable {
  func authorizationStatus() async -> UNAuthorizationStatus
  func pendingNotificationRequests() async throws -> [UNNotificationRequest]
  func add(_ request: UNNotificationRequest) async throws
  func removePendingNotificationRequests(withIdentifiers identifiers: [String]) async
  func deliveredNotificationRecords() async -> [DeliveredNotificationRecord]
  func removeDeliveredNotifications(withIdentifiers identifiers: [String]) async
}
/// authorizationStatus() and deliveredNotificationRecords() adapt notificationSettings() and
/// deliveredNotifications(); the other requirements are the center's own methods.
extension UNUserNotificationCenter: AlertNotificationCenter

nonisolated public enum NotificationApplyFailure: Hashable, Sendable {
  case notAuthorized          // authorization doesn't allow alerts; nothing was added
  case addFailed(String)      // the center rejected the request (the error's description)
  case unconfirmed            // read-back found no matching request, or failed
}

nonisolated public struct NotificationApplyReport: Hashable, Sendable {
  public var verifiedAt: Date
  public var confirmed: [AlertOccurrenceID]
  public var failures: [NotificationIdentity: NotificationApplyFailure]
  public var superseded: Bool
  /// Recomputed from matching pending requests; nil when read-back can't establish it.
  public var confirmedCoveredUntil: Date?
}

nonisolated public struct NotificationDeliveryReport: Hashable, Sendable {
  public var posted: [AlertOccurrenceID]
  public var skipped: [AlertOccurrenceID]
  public var failures: [NotificationIdentity: NotificationApplyFailure]
}

nonisolated public enum NotificationSchedulerError: Error, Hashable, Sendable {
  case namespaceMismatch(expected: String, found: String)
  case duplicateIdentity(NotificationIdentity)
}

/// One owner per namespace, with a serialized update pump.
public actor NotificationScheduler {
  public init(identifierPrefix: String, namespace: String, threadIdentifier: String? = nil,
              center: any AlertNotificationCenter = UNUserNotificationCenter.current(),
              deliveredRetention: Duration? = .seconds(2 * 86_400),
              now: @escaping @Sendable () -> Date = { Date() })
  public nonisolated let identifierPrefix: String
  public nonisolated let namespace: String
  public func apply(_ plan: NotificationPlan,
                    content: @Sendable (PlannedAlert) -> UNMutableNotificationContent)
    async throws(NotificationSchedulerError) -> NotificationApplyReport
  /// Posts alerts at once unless the system will deliver them or already has.
  public func deliver(_ alerts: [PlannedAlert],
                      content: @Sendable (PlannedAlert) -> UNMutableNotificationContent)
    async throws(NotificationSchedulerError) -> NotificationDeliveryReport
}

nonisolated extension AlertSound {
  /// nil for .none, .default for .system, the named sound for .named (.default on watchOS).
  public var notificationSound: UNNotificationSound? { get }
}
```

## 4. Behavior

### 4.1 Settings and subjects

`AlertSettings` says which alerts a prayer gets: `atTime` at the event's instant, `before` at `time − before`, `after` at `time + after`. Each kind has its own sound. Offsets are elapsed time, unaffected by clock changes, like iqama's `.after` rule (Core §4.5).

The planner asks for settings per `AlertSubject`: the owning day, the prayer (any `PrayerKind`, sunrise included, so an app can offer a sunrise alert) and the observance. `nil` means no alerts for that subject. A subject is what both a known event and a source gap can supply: an event gives its own day, kind and observance; a gap gives its day and each kind it holds. A gap on a Friday's Dhuhr can't say whether the source would have declared Jumu'ah, so the planner asks for both observances (§4.3 Gaps). Settings may depend on the day, which is how an app gives Ramadan or a single date its own alerts, and on the observance, which is how Jumu'ah gets its own.

**JSON.** `AlertSettings` encodes offsets as seconds. Every key is optional when decoding, with the initializer's defaults (`atTime` true, no reminders, `"system"` sounds). An offset must be a finite number; a larger one is clamped to the date limit, as `StatePolicy` does (Core §3). Decoding doesn't check the offset's range: the planner does, against the maximum it's given. `AlertSound` encodes as `"none"`, `"system"` or `{"named": "<file>"}`.

### 4.2 Identity

A `NotificationIdentity` is the namespace, the owning day, the prayer and the alert kind. It excludes the fire date, the calculation settings, the reminder offset and the text, so moving a reminder across midnight, changing a calculation or rewording an alert keeps the same identity. The owning day is the event's `scheduleDay` (Core §4.3): Monday's Isha at 00:15 on Tuesday, and its reminders, belong to Monday; a calculated Fajr at 23:45, and its at-time alert before midnight, belong to the next day.

**Namespaces.** A namespace is a non-empty string with no `/` scalar (U+002F), checked scalar by scalar so a `/` inside a combined character still counts. The planner rejects any other namespace (§4.3), and the scheduler only ever writes and removes requests of its own (§4.5).

**Request identifiers.** `requestIdentifier(prefix:)` is `prefix + namespace + "/" + scheduleDay + "/" + prayer + "/" + kind`, with the day as `YYYY-MM-DD` and the raw values of `PrayerKind` and `AlertKind`: `salah.prayers/2026-06-02/dhuhr/before`. `init?(requestIdentifier:prefix:)` reverses it for every valid namespace, working on Unicode scalars: the identifier must start with the prefix's scalars, and the rest must be exactly four parts separated by the scalar `/`, a valid namespace, a valid `CivilDay`, a `PrayerKind` and an `AlertKind`. Anything else is `nil`, so a request in that form belongs to a scheduler exactly when it parses with the scheduler's prefix and its namespace matches.

**Occurrences.** `AlertOccurrenceID` adds the fire date. When a time changes, the identity stays and the occurrence changes, so the in-process engine can tell a new occurrence from one it has handled.

**Order.** Identities are ordered by namespace, then owning day, then prayer in canonical order (Core §3), then alert kind (`atTime`, `before`, `after`). Alerts are ordered by fire date, then identity. This is the "canonical logical identifier" that breaks equal-time ties everywhere below. At one instant, an owning day's alerts come before the next day's: in Kazan, 19 June's Isha and 20 June's Fajr fall at 23:45, and the Isha alert comes first.

### 4.3 The alert schedule

`schedule(_:namespace:from:to:maximumReminderOffset:settings:)` builds the complete, uncapped schedule of the fire-date range `[start, end)`. An end before the start counts as the start.

**Errors**, checked in this order, the first that applies thrown:
1. `invalidNamespace` when the namespace isn't valid (§4.2);
2. `invalidMaximumReminderOffset` when `maximumReminderOffset` is negative or longer than `AlertPlanner.reminderOffsetLimit` (seven days);
3. `reminderOffsetOutOfRange(subject, kind, offset)` when the settings for a subject give a `before` or `after` offset that isn't positive or is longer than `maximumReminderOffset`. Subjects are asked in this order: the known events of the query in events order (Core §4.6), then the gaps (§4.3 Gaps) in order of their source gaps, by kind in canonical order, `.ordinary` before `.jumuah`. The first bad offset is thrown, `before` before `after`.

**Candidates.** Let `m` be `maximumReminderOffset`. The planner reads `schedule.events(from: start − m, through: end + m)` once. That query covers every event whose alerts can fire in `[start, end)`: after-reminders of earlier prayers and before-reminders of later ones. For each known event, in events order, it asks for the settings of the event's subject and makes:
- an `atTime` alert at `time`, when `atTime` is on, with `sound`;
- a `before` alert at `time − before`, when `before` is set, with `beforeSound`;
- an `after` alert at `time + after`, when `after` is set, with `afterSound`.

It keeps the alerts whose fire date is in `[start, end)` and sorts them by fire date, then identity. The query's own limit (Core §4.10) can end the events before `end + m`; then the requested range ends `m` before the query's end, and `requestedRange` shows the shorter range, as `coverage.requested` does in Core.

**Gaps.** Every gap of the query's coverage (Core §4.6) is an interval `[lo, hi)` in which events of its `kinds`, owned by its `day`, may occur unknown. For each kind `k` in the gap, in canonical order, and each observance the subject can have (`.ordinary`; and `.jumuah` too when `k` is Dhuhr and the day is a Friday), the planner asks for the settings of `AlertSubject(scheduleDay: day, prayer: k, observance:)`. Each enabled alert kind moves the interval by its own offset:
- `atTime`: `[lo, hi)`;
- `before` with offset `b`: `[lo − b, hi − b)`;
- `after` with offset `a`: `[lo + a, hi + a)`.

Each interval is clipped to the requested range; empty ones are dropped. Intervals with the same bounds, kind, day and reason form one `AlertGap`, whose `prayers` are their prayers. Gaps are ordered by start, then day, then kind, then reason in declaration order (Core §4.6), then end. A gap of a prayer whose settings are `nil`, or enable nothing, makes no alert gap: missing data for a prayer the app doesn't alert never shortens its coverage. An unknown Isha makes the Isha before-reminder unknown `b` earlier than the Isha alert itself.

### 4.4 The notification plan

`notificationPlan(_:from: now, budget:excluding:)` selects the requests for an operating system that keeps a limited number, and says how far the selection is complete. Negative budget values count as zero. The optional set excludes every exact occurrence it contains, before selection and coverage; choosing that set is the caller's policy (§10.3).

**Effective range.** `[now, E)` with `E = max(now, min(requestedRange.end, now + horizon))`. Only alerts with a fire date in it can be selected. A requested range that ends at or before `now` gives an empty effective range and an empty plan. The near-term window is `[now, N)` with `N = min(now + nearTermWindow, E)`, so a window longer than the horizon can't extend the plan.

**Selection.**
1. **Near term.** Every alert with a fire date in `[now, N)`, of every kind, is reserved in order. If they number more than `maxPending`, the first `maxPending` are kept and nothing else is selected. Equal fire dates are ordered by identity, so no rule moves an earlier alert out for a later one.
2. **At-time fill.** With the capacity left, the `atTime` alerts with a fire date in `[N, E)` are selected, nearest first. Later reminders are never selected: they stay in the `AlertSchedule` for the in-process engine.

The plan's `alerts` are the selected alerts, by fire date, then identity.

**Coverage.** A kind is in `coverageByKind` when the schedule has an alert or a gap of that kind. For each such kind `K`, its cutoff is the earliest of:
- `E`;
- the fire date of the first alert of kind `K` with a fire date in `[now, E)` that wasn't selected;
- for each gap of kind `K` that meets `[now, E)` (`start < E` and `end > now`), `max(now, start)`. A gap entirely before `now` changes nothing, and a gap that contains `now` gives `now`.

When the requested range starts after `now`, nothing is known before its start, so every cutoff is `now`. `coveredUntil` is the earliest cutoff of any kind, or `E` when no kind is present (and `now` when the range starts after `now`). It is the end of a contiguous interval, from `now`, in which every enabled alert is known and selected or excluded as handled; it is not the last selected alert's fire date. Each kind's cutoff uses its own offsets, so an unknown future prayer that hides a before-reminder doesn't shorten the at-time coverage.

**The arithmetic example.** Five prayers a day, each with an at-time alert, a before-reminder and an after-reminder, no reminder crossing a window edge, `now` at the start of a day, the default budget and a range of 14 days: the two near-term days reserve 30 requests, and the 30 left go to the at-time alerts of the next six days. The plan holds eight days of at-time alerts and two days of reminders; `coveredUntil` is the third day's first before-reminder; `coverageByKind[.atTime]` is the ninth day's first at-time alert.

### 4.5 The notification scheduler

A `NotificationScheduler` owns one namespace under one identifier prefix. The app designates one scheduling process and one scheduler per namespace; extensions ask that owner to replan rather than writing the namespace themselves. Different namespaces still share the app's operating-system capacity, and a process-local actor can't coordinate several processes.

**Validation.** `apply` first checks that the plan's namespace and every alert's identity's namespace equal the scheduler's, and `deliver` checks every alert's; both check that no identity appears twice: one identifier holds one request. Otherwise they throw `namespaceMismatch` or `duplicateIdentity` before any call to the center, including for an empty plan. Namespaces are checked first: `namespaceMismatch` names the plan's namespace when it differs, else the first foreign alert's, in the given order. `duplicateIdentity` names the first identity, in the given order, that repeats an earlier one. A planner's plan never repeats an identity; a hand-made one might.

**The update pump.** `apply` and `deliver` calls run one at a time, in the order they arrive, across suspension points; actor isolation alone would let two batches interleave. Every `apply` makes its plan the latest one. An `apply` batch checks whether a later `apply` has arrived immediately before each of its calls to the center, and at no other point; if one has, it stops, and its report says `superseded`. A call already made always finishes first, and nothing undoes an accepted add. So a batch whose read-back is in flight when a later plan arrives finishes unsuperseded, and the later plan runs next; and a step that makes no call, such as step 6 without authorization, takes effect before the next check. An `apply` that is superseded before its batch starts makes no call at all. So the pump always reconciles toward the latest plan. A `deliver` takes its turn like a batch: it waits for the calls that arrived before it, never supersedes an `apply`, and is never superseded. Before it looks again for an alert that may be on its way (below), it gives up its turn. A call that validation rejects never enters the pump, so it supersedes nothing.

**The center's alerts.** An alert whose request the center accepted is the center's to show. At its time the request leaves the pending requests, but macOS lists the alert as delivered only once it has delivered it. Five real banners on macOS 27.3 took 0.27 to 0.58 seconds, and on a busy Mac it has been more than ten (§8); nothing sets an upper limit. In between the alert is on neither list, so the lists can't tell an alert that the center is delivering from one it never had ([#72](https://github.com/salah-kit/SalahKit/issues/72)). Nor can they once the person has cleared the alert: Apple documents the delivered notifications as those "[still present in Notification Center](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/getdeliverednotifications(completionhandler:))", and people can switch that off for an app. A wrong guess costs the alert: when an app with full permission posts an alert that macOS is delivering at that moment, under the same identifier, macOS drops both, and the person gets neither (§8). So nothing may be posted under an identifier that the center may be delivering.

The scheduler therefore remembers the alerts the center has. It knows each by its request's identifier and its **time**, which is the instant the request's trigger names (Matching). An alert is **due** when `now − time` lies in `[−2.5 s, 86400 s)`, by the scheduler's clock: from 2.5 seconds before its time until a day after it. The engine reports an alert up to 1.5 seconds before its fire date (§4.6), and rounding can put its request up to a second after that date (Requests).
- A pending read adds every owned request it lists whose non-repeating calendar trigger names an instant. It drops every alert it doesn't list, except those that are due: the center may be delivering them. A read that throws adds nothing and drops only what the third rule says.
- An `add(_:)` that doesn't throw adds its request and drops the identifier's other alerts whose time hasn't come, by the clock's last reading, since the new request replaced theirs. An immediate request of `deliver` counts with the time its alert's request would have in an `apply`. (`deliver` can post an alert up to 1.5 seconds before its time. If the alert moves away and back within that moment, the scheduler has forgotten the post, and the alert can come twice.)
- The next pending read after an `apply` batch's add, usually the batch's read-back, has to confirm it. If that read throws or doesn't list the alert, and the alert's time is after the read, the alert is dropped, due or not: the center didn't keep it, or nothing shows that it did.
- Removing pending requests drops their alerts.

The scheduler remembers this for as long as it exists, so an app keeps one scheduler while it runs. A new one learns the center's alerts from its first pending read. But an alert that was due by then may be on its way without being on a list: the center has taken its request, or the earlier run has posted it. Such an alert is **uncertain**: the scheduler has made no pending read more than 2.5 seconds before the alert's time, and its first one listed an owned request before the scheduler had added any, which shows that an earlier run of the app scheduled alerts. A read that throws doesn't count here. When the first read lists no owned request, the scheduler takes it that no earlier run has an alert on its way. That's wrong in one case: the earlier run had nothing else pending, and its last request has just left the list, or it has just posted an alert itself. Then `deliver` can post that alert into its delivery.

A request can also leave the pending requests because another writer removed it or the center dropped it. If the scheduler doesn't read them again before that alert is due, it takes the alert for one the center has shown.

**An `apply` batch.** With `t` the scheduler's `now` when the batch starts, which is when the pump reaches it, not when `apply` was called, the desired alerts are the plan's alerts with a fire date after `t`; an alert at `t` exactly isn't desired. The scheduler reads its clock at these points only: when a batch starts; after each pending read; immediately before the removal of step 4 and each add of step 6, for what is due then; and when a superseded batch stops, which for a batch superseded before it starts is when the pump reaches it. The calls, in this order:
1. `authorizationStatus()`. Alerts are allowed when it is `.authorized`, `.provisional` or `.ephemeral`.
2. `pendingNotificationRequests()`. The owned requests are those whose identifiers parse with the scheduler's prefix and have its namespace (§4.2). If this read throws, nothing is owned and nothing matches. A center that lists more than one request under an identifier (the system's never does) counts the first it lists, here and in the read-back.
3. `deliveredNotificationRecords()`, unless `deliveredRetention` is `nil`.
4. `removePendingNotificationRequests(withIdentifiers:)` with the obsolete owned requests, sorted by identifier as text, if there are any. Obsolete means every owned request when alerts aren't allowed, and otherwise every owned request that isn't due and whose identifier no desired alert has. A due request stays when the plan no longer has its alert: the center shows it at any moment, and a removal can come too late to stop that. A request that keeps its identity is never removed: a moved reminder is replaced, not removed and re-added, and a due one too (step 6).
5. `removeDeliveredNotifications(withIdentifiers:)` with the owned delivered notifications whose date is before `t − deliveredRetention` (a negative retention counts as zero), sorted by identifier as text, if there are any. Other prefixes, other namespaces and newer notifications stay.
6. When alerts are allowed, `add(_:)` for each desired alert, in plan order, unless an owned pending request with its identifier already matches it (below), or the alert is **left to the center**. That's an alert that is due and that the center has, whatever its content: a second request would show it again, or cost the person both. It's also an uncertain alert whose time has come since the batch started and that has no request pending under its identifier. While its time is still ahead, a request for it does no harm: it takes the place of whatever is on its way (§8). When they aren't, no call: every desired alert fails with `notAuthorized` here. Adding under an existing identifier replaces the pending request, as Apple documents ([`UNNotificationRequest.identifier`](https://developer.apple.com/documentation/usernotifications/unnotificationrequest/identifier)). A thrown error becomes `addFailed` with the error's `localizedDescription`.
7. `pendingNotificationRequests()` again: the read-back. `verifiedAt` is the scheduler's `now` after it.

It doesn't matter whether an app applies a new plan before or after it delivers the alerts that just came due, as long as both come from the same schedule: a batch leaves the center's due alerts alone, and `deliver` knows an alert by its time as well. An alert from an older schedule is different. When the new plan has moved it, delivering it for its old time takes the place of its new request, until the next `apply` adds that again.

A plan that moves an alert to a later time while the center is delivering it replaces that delivery: macOS cancels it, and the alert comes at its new time only (§8).

Removing the obsolete requests before adding gives the new ones the room. Nothing in the batch is atomic or gap-free: a failed add, a superseded batch or another writer leaves the center as it is, and the next `apply` reconciles again. There is no rollback.

**Requests.** A desired alert's request has its identity's identifier, a non-repeating `UNCalendarNotificationTrigger`, and the content the `content` closure returns for it. The trigger's components are the year, month, day, hour, minute and second, in a Gregorian calendar in UTC that is also the components' `calendar` and `timeZone` (so triggers don't move with the device's time zone), of the whole second `(s − 0.001).rounded(.up)`, both operations in IEEE-754 double precision, where `s` is the fire date's `timeIntervalSinceReferenceDate` (seconds since 2001-01-01 00:00:00 UTC, whose whole seconds are also whole seconds since 1970). So a fire date up to about a millisecond past a whole second keeps that second, and arithmetic noise doesn't add one; a larger fraction rounds up, and a request fires at most about a millisecond before its alert. When the scheduler has a `threadIdentifier`, it sets the returned content's thread to it. The closure decides everything else, including the sound (`AlertSound.notificationSound` maps the alert's sound), the interruption level and the relevance score.

**Matching.** A pending request matches a desired one when its identifier is the same, its trigger is a non-repeating calendar trigger for the same instant, and its content has the same title, subtitle, body, sound, badge, thread, category, user info (equal as `NSDictionary`s), interruption level, relevance score, target content identifier and filter criteria. A trigger's instant is read with its components' calendar in their time zone (Foundation keeps the calendar's zone equal to theirs). A trigger whose components lack a calendar or a time zone names no instant the scheduler relies on: it never matches, and the scheduler replaces it with its own request, which carries both. Attachments aren't compared: the system moves their files.

**The report.**
- When alerts aren't allowed, every desired alert fails with `notAuthorized` (step 6). Otherwise an alert whose add threw fails with `addFailed`.
- After the read-back, a desired alert whose fire date is after `verifiedAt` is **confirmed** when alerts are allowed and the read-back holds a matching request, and then has no failure, not even an `addFailed` from its add: the center can still hold an earlier, matching request. Otherwise, if step 6 left it to the center, the report doesn't mention it: nothing failed, and the center shows it within seconds. Otherwise, if it has no failure yet, it fails with `unconfirmed`: its request is missing, an older one with the same identifier is still there, or the read-back failed and confirms nothing.
- A desired alert whose fire date isn't after `verifiedAt`, one at `verifiedAt` included, is never confirmed or `unconfirmed`, and keeps any failure it already has: the read-back can't tell a delivered request from a lost one.

`confirmed` lists occurrences in plan order. `confirmedCoveredUntil` is `max(verifiedAt, min(plan.coveredUntil, u))`, where `u` is the earliest fire date of a desired alert after `verifiedAt` that isn't confirmed and wasn't left to the center (a hand-made plan need not be sorted), or `plan.coveredUntil` when there is none, as for an empty plan. A failed read-back makes `confirmed` empty and `confirmedCoveredUntil` nil. A superseded batch reports `superseded`, the failures it saw, an empty `confirmed`, a nil `confirmedCoveredUntil`, and the instant it stopped as `verifiedAt`. So the report claims nothing that the read-back didn't show, except that it counts on the center for the alerts left to it, and a failure always shortens `confirmedCoveredUntil` when it falls within the plan's coverage. Neither field proves that a notification was presented or heard.

**Delivering due alerts.** `deliver(_:content:)` is for apps that also run the in-process engine: an alert the plan left out (a later reminder) still deserves a banner when it comes due. In the pump's order, it calls `authorizationStatus()`; if alerts aren't allowed, every alert fails with `notAuthorized`. Otherwise it reads the pending requests (a read that throws counts no request as pending) and the delivered notifications, then goes through the alerts by fire date and identity. With `now` the scheduler's clock after the pending read, the first of these rules that holds for an alert decides:
1. An earlier `deliver` is still looking for an alert with its identifier (below): **skipped**, because that call decides.
2. The request pending under its identifier is overdue: that request's time isn't after `now`. The center is late, and can begin with the request at any moment, whether it's for this alert's time or for another: **looked for again**.
3. The request pending under its identifier is for its time, which is ahead, or for another time that is due, so at most 2.5 seconds ahead: **skipped**, because the center will show it.
4. The alert is due and the center has it (The center's alerts): **skipped**, because the center is showing it, or has shown it, whatever the lists say.
5. A delivered notification has its identifier and a date no earlier than 1.5 seconds before its fire date: **skipped**, because this occurrence was delivered. This is how a scheduler knows an alert that was delivered before its first pending read.
6. No request is pending under its identifier, and the center has another alert with its identifier that is due, and that no delivered notification with this identifier can be: none has a date from 2.5 seconds before that alert's time on. **Looked for again**: a setting has moved the alert, and the center may still be delivering it for its other time. The scheduler can't tell that from a notification that the person has cleared, so the alert waits in both cases, for as long as the other one is due. That only happens when the center doesn't have the alert for its new time: the plan left it out, or that time had passed when the app planned.
7. No request is pending under its identifier, and it's uncertain: **looked for again**, because an earlier run's request may be on its way.
8. Otherwise it's **posted** at once. A request that is pending for a later time isn't this alert's: a changed setting moved the alert, or the center rejected its new request. Posting the alert replaces it.

Posting means a request with the alert's identifier, no trigger, and the content the closure returns, with the thread set as for an `apply`. Like any added request, it replaces a pending one with its identifier. The alert is posted, or fails with `addFailed`. `deliver` doesn't decide whether an alert is due to be shown, the engine does: a future alert is posted at once too. `posted` and `skipped` list occurrences by fire date and identity.

**Looking again.** macOS takes a request off the pending requests within 30 milliseconds of its time, but it may be behind after a sleep or a clock change. Once `deliver` has dealt with the other alerts, it looks up to 60 times for those that may be on their way:
- Before each look it gives up its turn in the pump and pauses for half a second, so other calls run meanwhile. Then it waits for its turn like a new call, and reads the pending requests and the delivered notifications. When the pending read throws, the look tells nothing, and there's no delivered read. Cancelling the task that called `deliver` changes nothing: an early post could meet the center's delivery, and without one the alert could be lost.
- It skips an alert when a request is pending under its identifier for a time ahead: the clock was set back, or a new plan moved the alert. It also skips one when no request is pending under its identifier and rule 4 or 5 holds. That's how it finds that the center has begun with a late request, or has delivered the alert. Then it's done with this alert, and rule 1 doesn't hold for it in other calls any more. Every other alert is left for the next look.
- From the 30th look on, except after the last one, it withdraws the requests that the look finds overdue: `removePendingNotificationRequests(withIdentifiers:)`, sorted by identifier as text. The center can't begin with them any more, and they aren't the center's alerts now. If it began just before, the withdrawal doesn't stop it (§8), and one of the next looks finds the alert delivered.
- When five minutes or more have passed since the call's last pending read, by the clock after each (one that throws counts too), it's **too late**: the Mac has slept meanwhile, the system has suspended the app, or the clock was set ahead. `deliver` reads nothing more, and skips the alerts that are left. A request that is still pending stays the center's.
- After the 60th look `deliver` posts the alerts that are left, in the same turn and like the others. Only an alert whose request was still pending at the last read that didn't throw, and that `deliver` hasn't withdrawn since, stays the center's: it's skipped.

So a center that is late has 15 seconds to begin with an alert and another 15 to finish, and an alert that it doesn't get to is posted after about 30 seconds, or later if other calls take long. Four limits remain:
- When an app quits, or it's too late, while `deliver` looks for an alert that the center doesn't have, nobody shows that alert. Examples are one that the plan had left out, and one whose request `deliver` has withdrawn. After a quit it still comes when the app is started again within the engine's grace (§4.6).
- When `deliver` looks for an alert that has come out and isn't listed, because the person has cleared it or because the center lists none, it posts the alert in the end, which makes a second banner. That's mostly an app that was started again after the alert's time.
- When a delivery takes longer than `deliver` waits for it, 15 seconds after the withdrawal or 30 seconds after the app's start, `deliver` posts the alert into it, and the person gets neither. The longest delivery that was measured took 10.7 seconds (§8).
- When the center has taken an alert and then doesn't show it, the alert is lost: the scheduler can't tell it from one that the person has cleared (§9.3).

**Authorization** is the app's to request (§2). The scheduler never asks; the protocol has no way to.

**Every observable result.** Two implementations of this section must agree on each of these, for the same calls and the same center:

| Result | Rule | Pinned by |
|---|---|---|
| Validation errors | Before any call; namespaces first, then repeated identities, for `apply` and `deliver`; the payloads of Validation | `reconciliation/namespaces`; payloads by `NotificationSchedulerTests` |
| Pump | `apply` and `deliver` calls one at a time, in arrival order; an `apply` batch checks for a later plan immediately before each call and only then; a later valid `apply` supersedes it, a rejected call or a `deliver` doesn't; a `deliver` is never superseded, and gives up its turn before each time it looks again | `reconciliation/pump`; `NotificationSchedulerTests` (`theLatestOfManyOverlappingPlansWins`, `aLaterPlanStopsTheBatchAtItsNextCall`, `deliverWaitsForAnApplyAndDoesNotSupersedeIt`, `deliverTakesItsTurnInArrivalOrder`, `anApplyDoesNotSupersedeADeliver`); `OneBannerTests` (`otherCallsRunWhileDeliverWaits`, `anotherCallLooksForTheAlertAlready`, `anotherCallPostsWhatThisOneIsDoneWith`) |
| The center's alerts | What a pending read, an add and a removal change, and that the next pending read has to confirm a batch's add; due from 2.5 seconds before an alert's time until a day after it; one scheduler's memory, which a new one doesn't have, and which alerts are uncertain then | `reconciliation/center`; `OneBannerTests` (`afterTheAppIsStartedAgain`, `afterAStartWhileTheAlertComesOut`, `afterAnEarlierRunPostedItEarly`, `deliveredTwice`, `anAlertTheCenterDidNotKeepIsPosted`, `anUnconfirmedAlertIsPosted`, `anAlertTheSchedulerWithdrewIsPosted`, `aMovedAlertGetsItsOwnBanner`, `anAlertIsDueFromJustBeforeItsTimeUntilADayAfterIt`, `aFailedReadForgetsNothing`); `NotificationSchedulerTests.onlyANonRepeatingCalendarTriggerMatches` |
| `apply`'s calls | Steps 1–7, each only when this section says; a due request isn't removed while alerts are allowed, and a due alert the center has isn't added, nor is an uncertain one; removals sorted by identifier as text; a negative retention as zero; adds in plan order | every reconciliation vector's `calls`; `NotificationSchedulerTests` (`aNegativeRetentionCountsAsZero`, `deliveredRemovalsAreSortedByIdentifier`); `OneBannerTests` (`anApplyAtThatVeryMoment`, `afterASleep`, `afterAStartWhileTheAlertComesOut`, `anAlertMovedToLaterComesAtItsNewTime`, `aFractionOfASecondCountsAsDueToo`) |
| Requests | The identifier; a non-repeating trigger, Gregorian in UTC in both calendar and zone, with the year to the second and nothing finer, at `(s − 0.001).rounded(.up)` in double precision on the reference-date scale; the content, with the thread | `reconciliation/apply`; `NotificationSchedulerTests` (`triggersRoundUpToAWholeSecond`, `triggersRoundUpBefore2001Too`, `aThreadIsSetOnlyWhenTheSchedulerHasOne`); `CharacterizationPortTests.triggersAreNonRepeatingUTCCalendarDates` |
| Matching | Identifier, a non-repeating calendar trigger for the same instant, read with its own calendar and zone (none without both), the listed content fields; attachments not compared; the first request listed under an identifier | `reconciliation/identity`; `NotificationSchedulerTests` (`everyComparedFieldCounts`, one case per field; `onlyANonRepeatingCalendarTriggerMatches`; `aPendingTriggerIsReadWithItsOwnCalendarAndZone`; `theFirstRequestUnderAnIdentifierCounts`; `attachmentsAreNotCompared`) |
| `t`, `verifiedAt` and what is due | `t` when the pump reaches the batch; `verifiedAt` the clock after the read-back, or when a superseded batch stops; what is due by the clock after a pending read, and right before step 4's removal and each add | `reconciliation/failures`, `reconciliation/pump`; `NotificationSchedulerTests` (`queuedBatchesReadTheClockWhenThePumpReachesThem`, `theBatchStartIsTheClockWhenItsFirstCallBegins`); `OneBannerTests.anApplyOnASlowCenter` |
| `confirmed` | Desired alerts (after `t`) that fire after `verifiedAt`, allowed, with a matching request in the read-back; plan order | `reconciliation/apply`, `reconciliation/authorization`, `reconciliation/failures` |
| `failures` | `notAuthorized` from step 6, also in a batch superseded after it (none in one superseded before it); `addFailed` per thrown add, with the error's `localizedDescription`; `unconfirmed` per the report's rules; none for a confirmed alert or one left to the center; kept for an alert that doesn't fire after `verifiedAt` | `reconciliation/failures`, `reconciliation/authorization`, `reconciliation/pump`, `reconciliation/center`; `NotificationSchedulerTests.addFailedCarriesTheErrorsDescription` |
| `superseded`, `confirmedCoveredUntil` | Per the report's rules; `nil` coverage for a superseded batch or a failed read-back; `u` the earliest unconfirmed fire date, which an alert left to the center isn't; never before `verifiedAt`, never past the plan's | `reconciliation/failures`, `reconciliation/pump`, `reconciliation/apply`, `reconciliation/center`; `NotificationSchedulerTests.anUnconfirmedAlertPastThePlansCoverageDoesNotExtendIt` |
| `deliver`'s calls and report | Authorization, then (when allowed) the pending read and the delivered read, even for an empty list, and immediate adds by fire date and identity; the eight rules in their order; then, for the alerts that may be on their way, up to 60 more reads of both lists, the removals from the 30th look on, and the last adds, unless it's too late; no check that an alert is due to be shown; `posted` and `skipped` by fire date and identity | `reconciliation/deliver`, `reconciliation/center`; `NotificationSchedulerTests.deliverSkipsOnlyDeliveriesFromTheLeewayOn`; `OneBannerTests` (`onTime`, `anAlertOutsideThePlanIsPostedAtOnce`, `anAlertMovedIntoThePastGetsOneBanner`, `anAlertMovedWhileItComesOut`, `afterAStartWhileTheAlertComesOut`, `anAlertTheCenterNeverShowsIsPosted`, `begunAroundTheWithdrawal`, `aRejectedPostIsTriedAgain`, `alertsTurnedOffDuringTheWait`, `twoCallsForOneAlert`, `anotherCallLooksForTheAlertAlready`, `anAlertMovedDuringTheWaitKeepsItsNewRequest`, `theClockIsSetBackDuringTheWait`, `deliverStopsLookingOnceTheCenterHasTheAlert`, `aLookComesHalfASecondLater`, `aCancelledDeliverGoesOn`, `itsTooLateAfterFiveMinutes`, `shorterSleepsDoNotAddUp`) |
| `deliver`'s requests | The identifier, no trigger, the closure's content with the thread | `NotificationSchedulerTests.aThreadIsSetOnlyWhenTheSchedulerHasOne` |

Authorization `.ephemeral` exists only on iOS and visionOS, so no vector holds it (the reconciliation vectors run on macOS too); it allows alerts like `.provisional` (step 1).

**Left unspecified.** Implementations may differ in these, so callers and tests mustn't depend on them:
- how often, when and for which alerts the `content` closure is called: it must be a pure function of its alert;
- whether the scheduler sets the thread on the content object the closure returned or on a copy, so a closure shouldn't return an object it shares;
- how text outside ASCII compares and sorts: with ASCII namespaces and prefixes, every identifier is ASCII;
- the trigger of a fire date outside the range of Foundation's Gregorian calendar, an infinite one included; the batch still adds its request and goes on;
- how long anything takes, except the pause before each time `deliver` looks again; only the order of calls is specified.

Everything else above is specified. Between calls the scheduler keeps its pump, the center's alerts, what it needs to tell an uncertain one, and the alerts that a `deliver` still looks for, and nothing else, so the same calls to a new scheduler, on the same center, give the same results.

### 4.6 The in-process engine

`InProcessAlertEngine` is for apps that keep running, such as a menu-bar app. It follows the complete `AlertSchedule`, so reminders the notification plan leaves out still come due.

- `update(_:)` replaces the schedule and checks for due alerts at the clock's `now`.
- `resync(now:)` checks for due alerts at `now`, or at the clock's `now` when it's nil. Apps call it when the device wakes, when the clock changes and when the app becomes active.
- After each check, the engine arms one wake-up at the fire date of the next alert that isn't due yet, plus 0.15 seconds (for a before-reminder whose prayer begins sooner, one second before its prayer, inside its early leeway, but never earlier than that leeway), and checks again when it fires. `SystemAlertClock` wakes with a tolerance of 0.75 seconds. Sleep and clock changes can make any timer late or early; `resync` covers both.

**Due.** At `now`, an alert that hasn't been handled is due when `now − fireDate` lies in `[−1.5 s, grace]`, where the grace is `atTimeGrace` for an at-time alert and `reminderGrace` for a reminder (negative values count as zero), and, for a before-reminder, `now` is before its prayer's time. So an alert up to 1.5 seconds ahead counts as due, an at-time alert is caught up for 5 minutes by default and a reminder for 2, and a before-reminder never fires once its prayer has begun. An alert past its grace is dropped silently.

**Once.** Each due alert is handled once: the engine records its `AlertOccurrenceID` and the check's `now` in its internal record before calling `onDue` with every alert that became due in that check, by fire date and identity. Repeated updates and wake checks don't repeat it or change its report time. A changed fire date is a new occurrence. Records are pruned on each check when their report time is at or before `now − max(86400, atTimeGrace + 60, reminderGrace + 60)` seconds: one day by default, or longer for a longer grace (§10.2). They aren't persisted, and keeping handled alerts across a relaunch is the app's policy.

**Notification exclusions.** On an explicit clock-change event, call `excludeHandledOccurrencesFromNotifications()` before `update` or `resync`. It marks the unexpired keys already in the handled record without checking or reporting due alerts. Every plan reads `notificationExclusions(at: now)`: retained marks union retained keys reported after the planning instant. A nil instant uses the engine's clock. Marks persist across ordinary replans and are pruned with their records. A query filters expired records even before another check. Wakes, activation and time-zone events do not mark; new early reports during a clock event remain eligible. This preserves ordinary pending requests during early reporting while keeping previously excluded occurrences out of later refreshes. The state is in memory and proves reporting, not operating-system delivery (§10.2).

**Audio.** `onDue` gets every due alert, whatever its sound; the app plays what it plays. `preferredAlert(among:)` is the documented default precedence for one sound among alerts due together: the latest fire date wins; at one instant `atTime` beats `before`, which beats `after`; and between two prayers' alerts of one kind at one instant, the later identity wins (Kazan's 20 June Fajr over 19 June's Isha). Apps first filter the alerts whose sound they play.

An in-process caller includes its catch-up interval in the requested range: `schedule(…, from: now − 5 minutes, …)`.

### 4.7 Isolation and cost

The planner is a pure function of its inputs: it reads the schedule once, over the requested range plus `maximumReminderOffset` on each side, and never searches further. Every value type compiles under both default-isolation settings. `NotificationScheduler` is an actor and runs the content closure on its own executor, so the closure must be `@Sendable` and build its content from values it captured. `InProcessAlertEngine` and `AlertClock` are `@MainActor`, and `onDue` runs on the main actor.

## 5. Design decisions

| Decision | Why |
|---|---|
| `settings` takes an `AlertSubject` (day, prayer, observance), not a `PrayerEvent` | A source gap has no event, but the planner transforms it with the settings of the prayer it hides (§4.3); a gap in a prayer whose alerts are off must not shorten coverage. A subject is what a gap can supply. Settings can still depend on the day and on Jumu'ah. |
| `AlertSchedule` reports `gaps: [AlertGap]`, not a `ScheduleCoverage` | Each alert kind moves a gap by its own offset, and `coverageByKind` needs to know which kind a gap belongs to. A `ScheduleCoverage` holds prayer kinds, not alert kinds, and SalahCore 0.1 has no public initializer for it (Core §9 #9). |
| `from:to:` with a half-open range | Fire-date ranges are half-open (§4.3, §4.4). In Swift, `to` excludes the end (`stride(from:to:by:)`) and `through` includes it, as in Core's `events(from:through:)`. |
| `AlertPlanner.reminderOffsetLimit` and `AlertPlanningError` | A caller can tell which input was wrong. A maximum offset beyond seven days would only widen the query; an offset outside the declared bound is rejected (§4.3). |
| `NotificationIdentity` builds and parses request identifiers; namespaces can't contain `/` | The scheduler removes only requests of its prefix and namespace, so ownership must be decidable from the identifier alone. An app also needs the identity of a notification the user tapped. |
| `NotificationScheduler.init` takes the center, a delivered-notification retention and a clock; `threadIdentifier` is optional | Tests inject failures through `AlertNotificationCenter`; an app chooses how long delivered notifications stay (§4.5 step 5); a nil thread leaves the content's own. |
| `apply` and `deliver` throw `NotificationSchedulerError` | Validation (the namespace, and an identity that appears twice) happens before any mutation; a typed error says so without a report that looks like a scheduling result. |
| `NotificationApplyReport.failures` holds `NotificationApplyFailure` values | An app and a test can tell "not allowed" from "rejected" from "not there on read-back". |
| `deliver(_:content:)` and `NotificationDeliveryReport` | An always-running app posts due alerts the plan left out. Posting them through the namespace's one owner keeps the "one writer per namespace" rule, and the scheduler can skip an occurrence the system already delivered or will deliver (Salah's catch-up, `catchUpWindows` in §6). |
| The scheduler remembers the center's alerts | While macOS delivers an alert it's on neither list, and a person can clear it right after that, so no rule about the lists alone tells a shown alert from a missing one (§4.5). Waiting for the delivered list would delay every alert the plan left out, by seconds on a busy Mac, and could wait for nothing. The scheduler is the namespace's one writer, so it knows what the center accepted and what it withdrew. Only right after the app's start, while the center is late, or after an alert has moved can it not know; then it waits. |
| `deliver` withdraws a stuck request 15 seconds before it posts the alert itself | The center can begin with an overdue request at any moment. If a post meets that delivery, macOS drops both (§8). A withdrawal doesn't stop a delivery that has begun, so afterwards the delivered notifications tell whether one had. |
| Cancelling the task that called `deliver` doesn't end its wait | The engine reports an alert once. If the wait ended early, `deliver` would have to post into a delivery, which costs both, or give the alert up. |
| When five minutes pass between two looks, it's too late for the alerts that are left | That's how long the engine catches up an alert at its time (§4.6). Without this limit, a Mac that sleeps during the wait would show the alert hours later, or a second time. Counted from the call instead, `deliver` could withdraw a request shortly before the five minutes are over and then give the alert up, although the Mac stayed awake. |
| `AlertClock`, `SystemAlertClock`, and `resync(now: Date? = nil)` | The engine's timer and its checks use one clock that tests can inject for sleep, wake and clock changes. A default of `.now` would bypass an injected clock. |
| `InProcessAlertEngine.preferredAlert(among:)` | Salah's tested audio precedence (§6) becomes the engine's documented default; apps play the sound themselves through `onDue`. |
| Public memberwise initializers on the value types | An app can test its own alert code with hand-made schedules and plans, and can install a plan it built without the planner. The scheduler validates whatever it gets. |

## 6. Behavior retained and corrected

Salah's characterization tests describe its `PrayerAlertScheduler` (salah-kit/Salah at `a0206dd`, `GuidanceTests/PrayerAlertSchedulerCharacterizationTests.swift`). Each test maps to SalahAlerts as follows.

| Salah's test | Kind | In SalahAlerts |
|---|---|---|
| `characterizesTheAlertWindowIsYesterdayTodayAndTomorrow` | defect | Plans cover a horizon (14 days by default) within a budget, not three days (§4.4). |
| `alertWindowDaysAreCivilDaysInThePrayerZone` | retained | Identities use owning days in the location's zone (§4.2). |
| `characterizesTheThreeDayWindowNeverReachesTheCap`, `characterizesFirstSixtyRequestsByFireDateWithoutKindPriority` | defect | Near-term reservation, then at-time fill (§4.4). |
| `schedulesEveryEnabledAlertStillAheadInTheWindow` | retained | The plan holds every enabled future alert that fits, in fire order. |
| `catchUpWindows` (14 cases) | retained | Engine catch-up (§4.6); `deliver` posts caught-up alerts that have no request (§4.5). |
| `characterizesIdentifiersCarryTheFireTimestamp` | defect | Stable identities without a timestamp (§4.2). |
| `requestContentPerKind` | retained | Content, including Salah's interruption levels and relevance, comes from the app's closure unchanged; the scheduler only sets the thread (§4.5). |
| `silentModeSchedulesSilentRequests` | app policy | The closure chooses the sound; `AlertSound.none` maps to no sound. |
| `triggersAreNonRepeatingUTCCalendarDates` | retained | §4.5 Requests. |
| `launchHousekeepingRemovesOnlyOldOwnDeliveredNotifications` | retained | Retention of delivered notifications, limited to the owned prefix and namespace (§4.5 step 5). |
| `rescheduleRemovesOwnDeliveredNotificationsThatNoLongerMatch` | changed | A plan holds only upcoming alerts, so the scheduler can't tell what a delivered notification "should" say now; delivered notifications stay until their retention ends. Removing one because its prayer moved would also erase the record that it was delivered. |
| `characterizesAMovedAlertIsRemovedBeforeItsReplacementIsAdded` | defect | A moved alert keeps its identifier and is replaced by an add, never removed first (§4.5 step 4). |
| `obsoleteOwnRequestsAreRemovedAndOthersKept` | retained | §4.5 step 4; other apps' requests stay. |
| `emptyScheduleClearsOwnRequestsAndDeliveries` | retained, changed | An empty plan removes every owned pending request; delivered notifications follow their retention (above). |
| `deniedAuthorizationRemovesOwnRequestsAndAddsNone` | retained | §4.5 step 4: when alerts aren't allowed every owned request is obsolete and nothing is added. |
| `authorizationIsRequestedOnlyWithSomethingToSchedule` | app policy | The scheduler never requests authorization. |
| `latestDueAlertPlays`, `adhanBeatsABeforeReminderAtTheSameInstant`, `beforeReminderBeatsAnAfterReminderAtTheSameInstant` | retained | `preferredAlert(among:)` (§4.6). |
| `duaFollowsOnlyTheAdhan` | app policy | Audio playback stays in apps. |
| `systemSoundsAndSilentModePlayNoAppAudio` | retained | `onDue` reports every due alert with its sound; the app plays only its own. |
| `aHandledAlertIsNotRepeated` | retained | §4.6 Once. |
| `armsTheAlertTimerJustAfterTheNextAlert` | retained | §4.6: the wake-up at the next fire date plus 0.15 s, 0.75 s tolerance. |

## 7. Vectors

`Vectors/README.md` documents the schema of `Vectors/alerts/` and `Vectors/reconciliation/`. Alert vectors run the planner on a `TimetableSource` or a `CalculationSource`; reconciliation vectors run the scheduler against a modelled notification center and assert what it holds afterwards, not what was requested. The expectations come from this RFC, through a generator that models §4.3–§4.5 independently of the Swift implementation.

**Checks before the release** (2026-10-14). Before SalahAlerts shipped in 0.2.0, every vector was recomputed with separate models of this RFC and RFC 0001 §4.6, and mutants of the scheduler were run against the rules of §4.5. No expectation was wrong. The checks found rules too loose for two implementations to agree on, and vectors that proved less than they claimed. §4.5 now states each such rule, and its table of every observable result says what pins it.
- **Rules made explicit:** a failed read-back confirms nothing; `deliver` counts a pending read that throws as nothing pending; namespaces are checked before repeated identities, and which identity and namespace each validation error names; a rejected call supersedes nothing; `u` is the earliest unconfirmed fire date, not the first in plan order; a batch checks for a later plan immediately before each call and only then, and the scheduler reads its clock at stated points; how a pending trigger's instant is read, and that a trigger without both a calendar and a time zone never matches; a confirmed alert has no failure, and an alert that doesn't fire after `verifiedAt` keeps its own; what `deliver` posts, that it doesn't check whether an alert is due, and that it takes its turn in the pump; the first request listed under an identifier counts; `addFailed` carries the error's `localizedDescription`; and what is left unspecified. `Vectors/README.md` says how the modelled center keeps a delivered notification whose identifier repeats.
- **The trigger's second.** A rule exact in whole microseconds proved inexact in double precision, and could trap for extreme or infinite fire dates. §4.5 therefore states the arithmetic the scheduler has used since the start, `(s − 0.001).rounded(.up)` in double precision: any implementation on Foundation's `Date` reproduces it bit for bit, and it can't trap. Tests pin it on both sides of the millisecond (0.9, 1 and 1.1 milliseconds), before 2001 and for extreme dates, and the generator refuses a vector at exactly a millisecond past a second.
- **Vectors that make a rule observable:** the query's reach to `start − m` and `end + m` (`after-reminder-from-the-query-start`, `before-reminder-from-near-the-query-end`); negative budget values (`negative-max-pending-counts-as-zero`, `negative-near-term-window-counts-as-zero`); a fire date a quarter second past a whole second, since half a second can't tell rounding up from rounding to the nearest second; a superseded batch's failures; a Jumu'ah gap subject (`alerts.errors.gap-subject-ordinary-before-jumuah`); a repeated identity, also at two fire dates, which `Validation` rejects; the order of validation (`reconciliation.namespaces.foreign-alert-before-repeated-identity`); a pending read that throws in `deliver` (`reconciliation.deliver.failed-pending-read`), and a failed read that still sees delivered notifications (`reconciliation.deliver.failed-read-still-sees-deliveries`); `deliver`'s leeway (`reconciliation.deliver.delivered-within-the-leeway`), its order (`reconciliation.deliver.fire-date-before-identity`), its delivered read without a retention, and an empty list (`reconciliation.deliver.nothing-to-deliver`); and others for the rules a modelled center can show, such as a rejected call that supersedes nothing (`reconciliation.pump.rejected-plan-supersedes-nothing`) and the coverage of an unsorted plan (`reconciliation.failures.unsorted-plan-coverage`).
- **Swift tests for what a modelled center can't show:** the clock during a hold; `deliver`'s turn in the pump, and the content and thread it posts; attachments; a negative retention, which counts as zero; a pending trigger written as a Hijri date in the Umm al-Qura calendar, which must match; and triggers without a calendar or a time zone, in both zones.
- **Mutation testing.** A last sweep ran 103 mutants of the scheduler against §4.5's table. The pins it cites killed 87, and three were equivalent. Tests now kill the other thirteen: the check before the delivered read, before the first add and before the delivered housekeeping; the order of delivered removals; the exact zero of a negative retention; the batch's start against a clock that moves during its first call; coverage past the plan's own; the far edge of `deliver`'s 1.5-second leeway; the rounding's reference-date scale and its components; and the `addFailed` message.

§10 lists the existing vectors these checks changed.

## 8. Evidence

- **Vectors.** 74 alert-planning vectors (`Vectors/alerts/`) and 123 reconciliation vectors (`Vectors/reconciliation/`), generated from a model of this RFC; the original 60 planning vectors were written before the implementation and recomputed with separate models (§7), nine excluded-occurrence plus five retained-state vectors follow §10.3, and 63 vectors of the center's alerts follow §10.5. `AlertVectorTests` runs the alert vectors on every platform, Linux included; `ReconciliationVectorTests` runs the reconciliation vectors where UserNotifications exists.
- **Characterization.** Salah's characterization tests of its `PrayerAlertScheduler` (salah-kit/Salah at `a0206dd`), ported as `CharacterizationPortTests` with the outcomes §6 lists.
- **Unit tests.**
  - `AlertPlannerTests` covers the planner.
  - `NotificationSchedulerTests` covers every compared content field, triggers and their rounding, pending triggers' calendars and zones, threads, five overlapping plans, `deliver`'s turn and content, attachments, retention and extreme dates.
  - `OneBannerTests` counts the banners an alert gets when its time comes before or after each call of `apply` and `deliver`: on time, after a sleep, after the clock is set, when the alert moves, with a center that takes eleven seconds to deliver it or never lists it, once the person has cleared it, and when the app is started again before the alert's time or while it comes out. Its center drops an alert that gets a new request during its delivery, as macOS does. It also checks that no alert is lost.
  - `InProcessAlertEngineTests` covers catch-up, a before-reminder after its prayer, deduplication, and sleep, wake and clock changes with an injected clock.
  - Before 0.2.0, the tests killed 100 of 103 mutants of the scheduler against §4.5's table, and the other three were equivalent (§7). For §10.5, 104 mutants of its new rules were made, and the tests kill them all.
- **CalculatedPhone on an iPhone 17 simulator** (iOS 27.0, the real clock and the system's notification center; `CalculatedPhoneUITests/AlertJourneys`, 2026-10-14):
  - Turning alerts on asked for permission through Springboard, and the journey allowed it.
  - From a fixture timetable 100 seconds ahead, the app installed 60 requests and the read-back confirmed every one.
  - With the app terminated, the first alert's banner appeared in Springboard.
  - With the fixture's times moved by 500 seconds, the same identifiers were pending at the new times, all confirmed, and the scheduled coverage equalled the planned coverage.
  - With Dhuhr's adds failing, Dhuhr's old request stayed pending and unconfirmed, and the scheduled coverage ended at Dhuhr's new time, before the planned coverage.
  - With alerts off, a probe added 70 requests a day apart and the system kept 64.
- **A simulator finding.** On the iOS 27.0 simulator, after the user first allowed notifications, every add failed with "Repository could not save notification. Source is not authorized.", although the authorization status read as allowed.
  - It lasted more than two minutes, through relaunches, until the simulator restarted. CI's iOS 26 simulators accepted requests at once.
  - The report showed each rejected alert as `addFailed`, as §4.5 says. CalculatedPhone tries again with growing delays and shows the system's reason.
  - Whether an iOS 27 device does the same is a step of the iPhone check below.
- **MenuBar on a Mac** (macOS 27, 0.3.0; `MenuBarTests` and `MenuBarRoundTripTests`). The app gives `InProcessAlertEngine` the uncapped schedule and `NotificationScheduler` the budgeted plan; with a budget of two, a reminder the plan left out still came due, got a banner through `deliver` and played the tone. Two alerts due together played the one `preferredAlert(among:)` picks. A wake notification posted to an injected NSWorkspace center after a sleep through Asr caught it up; a clock change within the grace caught up and beyond it skipped. In the running app, a simulated three-minute sleep (the app moves its clock forward and posts the wake notification to itself) caught Asr's alert up and played the tone. The app reuses `AlertClock` for its display's refreshes and its twelve-hour replan.
- **Deliver after the replan's apply** (MenuBar, 0.3.0). After a wake, the app first delivered the engine's report and then replanned. With Asr's request still pending, `deliver` skipped Asr, and the replan's `apply`, planned from after Asr, removed the request: no banner. From 0.3.0 on, the app delivered after the apply, and replanned first when the engine's own wake-up reported an alert more than a second late ([#45](https://github.com/salah-kit/SalahKit/issues/45)). Since §10.5 an `apply` leaves a due request alone, and the app needs neither.
- **The moment in which no list has an alert** (macOS 27.3; [#72](https://github.com/salah-kit/SalahKit/issues/72)). macOS took each scheduled request off the pending requests within 30 milliseconds of its time.
  - It delivered five real banners of Salah 0.27 to 0.58 seconds after their time. The engine reported three of the five before that.
  - For an app with full permission, macOS first runs an alert through several steps of its own. Its log shows that it stops one of them after ten seconds. On a busy Mac, one test alert took 7.2 seconds to get through these steps and another 10.6. The first was on neither list for all of the four seconds that the test watched it. Of 219 requests that macOS worked through there in one afternoon, 20 took more than ten seconds, and none took more than 10.7 on its own. A request waits while macOS works through another one with the same identifier. One took 21.1 seconds that way.
  - A quiet (provisional) notification skips these steps. It was listed as delivered a few milliseconds after it had left the pending requests.
  - With both Notification Center and banners off for the app, macOS still listed a delivered alert 26 seconds later. With Notification Center off and banners on, that hasn't been measured.
- **What an app's call does to a delivery** (macOS 27.3, a test app with full permission and its banners off; four runs, all with the same result unless noted). Each call came 7 to 25 milliseconds after the alert's time, when its request had just left the pending ones.
  - An immediate request under the alert's identifier: macOS drops both. Neither was ever listed as delivered. macOS's log says "removed from delivery before pipeline finished processing" for its own notification and "CancellationError() in add pipeline" for the app's. Salah lost a real banner this way ([salah-kit/Salah#45](https://github.com/salah-kit/Salah/issues/45)).
  - A removal of the pending request: the alert was delivered all the same. A removal and then an immediate request: both dropped.
  - A calendar request for 14 seconds later: the alert was never listed, and the new request was delivered at its time.
  - For comparison, an immediate request under the identifier of a request that was still 17 to 19 seconds ahead: it was delivered once, and the pending request was gone. A removal before it changed nothing about that.
  - Two immediate requests in a row under one identifier: neither was delivered in three runs, and the second one in the fourth.
  - A quiet notification skips those steps, so there an immediate request a moment later gives a second notification.
- **Twelve situations on a real Mac** (macOS 27.3, 2027-01-01; a test app with full permission and its banners off, on a busy Mac): on time, at the very moment, with the app started again before the alert's time or while it came out, with a plan applied then that dropped the alert or changed its words, after the person had cleared the alert, with an alert that the plan had left out, with one that a setting moved, and with two `deliver` calls at once. With 0.4.1's scheduler the alert was delivered exactly once in three of them, twice in one and never in eight. With this one it was delivered exactly once in all twelve, in each of three runs. The counts are from macOS's own log. macOS took up to 10.6 seconds for an alert.
- **Still to observe on hardware**, listed as pending in the release notes: closed-app delivery on a real iPhone, and in-process reminders across real Mac sleep and wake, with MenuBar.

## 9. Open questions

1. **Persisting handled occurrences.** The engine's handled record lives in memory. An app relaunched within an alert's grace replays it. Whether the engine should accept a handled set to restore waits for a consumer that needs it. The scheduler's memory of the center's alerts doesn't survive a relaunch either (§4.5). When the first pending read of a new scheduler comes after an alert's time, only the delivered notifications can say that the center has shown the alert, so `deliver` looks for it there for 30 seconds before it posts. An alert that the person has cleared by then, or that the center never lists, gets a second banner.
2. **Several processes, one namespace.** Only one process may write a namespace. A widget extension or a notification service extension that needs alerts changed asks the app.
3. **A center that drops an overdue request.** When an alert's time passes while the Mac sleeps, `deliver` leaves the alert to the center for a while, and takes it for shown once its request isn't pending any more (§4.5). If a center dropped such a request without showing it, the alert would get no banner, and the scheduler couldn't tell: an alert that isn't listed as delivered may still be on its way, or the person may have cleared it. What macOS does with such a request after a real sleep is part of [#28](https://github.com/salah-kit/SalahKit/issues/28) (step 6).

## 10. Changes after review

1. **Before the implementation** (2026-10-14), with the reasons in §7:
   - `reconciliation.failures.read-back-fails`: a failed read-back now leaves every alert `unconfirmed`, so a failure report never looks like success.
   - `reconciliation.deliver.due-alerts`: the new delivery of Dhuhr's after-reminder replaces its older delivered record, as the README's center now says.
   - `reconciliation.apply.fractional-second-rounds-up`: its fire date is a quarter second past 12:19, not half, so rounding to the nearest second fails it.
   - `reconciliation.namespaces.duplicate-identity-to-deliver`: the repeated identity has two fire dates, so rejecting only a repeated occurrence fails it.
   - Wording only: `alerts.schedule.offsets-at-the-maximum`, `alerts.schedule.offset-at-the-maximum-on-the-range-end`, `alerts.schedule.reminders-of-events-outside-the-range`, `alerts.plan.negative-budget-counts-as-zero`, `alerts.errors.jumuah-gap-subject`.

2. **0.4.0 amendment: handled occurrences after a clock rollback (#16).** The engine retains its internal report-time record for one day after reporting, extended to `max(86400, atTimeGrace + 60, reminderGrace + 60)` seconds for longer graces. Records are written before `onDue`; each due check drops records at that age or older and their notification-exclusion marks.

   `excludeHandledOccurrencesFromNotifications()` marks only the unexpired occurrences already reported, without checking or delivering alerts. Consumers call it on an explicit clock-change event before `update` or `resync`. `notificationExclusions(at:)` returns those retained marks plus retained keys whose report time is after the supplied planning instant (nil uses the engine clock). Every replan uses this query, including ordinary updates, wakes, activation and time-zone changes. Those ordinary events do not mark new exclusions. Newly reported early alerts remain eligible, and excluded alerts stay excluded across later replans. The query and marking operation disregard expired records even before a due check prunes them.

   `AlertPlanner.notificationPlan(_:from:budget:excluding:)` accepts `Set<AlertOccurrenceID> = []`. It excludes every supplied exact occurrence before both selection phases, consumes no allowance and creates no coverage hole. Source gaps still shorten coverage. A changed fire date or namespace is a different occurrence. The empty default preserves existing call behavior. Both Salah and `Examples/MenuBar` use the engine's two methods; neither maintains an app-owned handled record.

   The record proves engine reporting, not system delivery. A clock-change exclusion can remove an early-reported request that has not reached its system delivery time. State does not survive relaunch or pruning. Due delivery stays after the latest `apply` (since §10.5 the order doesn't matter); operating-system presentation and elapsed time during asynchronous `apply`/`deliver` remain outside this record's guarantees.

   The maintainer waived the one-week comment window for this pre-1.0 addition. Later API changes follow CONTRIBUTING's RFC process.

3. **0.4.0 amendment: rollback after a system delivery (#18).** A report at `T − 1 second`, system delivery at `T`, and rollback to `T − 0.5 seconds` must not reinstall the delivered request. Comparing only the new instant with the report time missed this case. A one-plan exclusion also failed when an ordinary refresh followed the clock event. Hosted MenuBar and Salah regressions reproduce the pending-to-delivered transition, rollback, ordinary update and wake; the engine-owned retained mark addresses the whole sequence. Other tests preserve ordinary early pending requests, newly due early reports during a clock event, changed occurrences and retention limits.

   The nine new `alerts/handled.json` vectors use occurrence-only `query.excluding`. They pin exact-key exclusion, capacity in both selection phases, full coverage when all alerts are excluded, early-window and at-fire-date exclusion, changed dates, foreign namespaces, reminders and gaps. Five new `alerts/retained.json` cases add `query.engineSteps`: a manual-clock sequence of update, resync, mark, idle and relaunch operations. An independent Python model calculates the final exclusion set, callback report history and plan. Cases pin marks across ordinary checks, marking without delivery, newly due early reports, expiry before another check and relaunch. Both the exact exclusion set and report history are asserted, so an unwanted mark-time report or an expired key outside the plan's range cannot pass unnoticed. Every original alert/reconciliation vector remains unchanged. These added cases encode the changed exclusion lifecycle; compiled DocC examples exercise the same public ordering.

   The maintainer waived the one-week comment window for these pre-1.0 changes. Later API changes follow CONTRIBUTING's RFC process.

4. **Provenance wording** (2026-10-15). The notes of 38 vectors, 19 in `Vectors/alerts/` and 19 in `Vectors/reconciliation/`, now cite this RFC's sections for each rule and name Salah's characterization tests (salah-kit/Salah at `a0206dd`); `alerts.plan.d7-two-complete-days-and-eight-days-at-time` describes §4.4's arithmetic example in its own words. Wording only: no input or expected output changed.

5. **Amendment after 0.4.1: one banner for each alert (#72).** `deliver` posted every alert that was neither pending nor listed as delivered. While macOS delivers an alert it's neither, for seconds on a busy Mac, and when an app posts it at that moment, macOS drops both (§8). So the person got no banner, or two if the app's notifications are quiet. That could happen on time, after a sleep or a clock change, and right after the app's start. An alert that the person had cleared got a second banner when `deliver` ran later. `apply` could do the same when an alert's time came while its batch ran, and it could withdraw a request that `deliver` had just left to the center, so the alert got no banner.

   The scheduler now remembers the center's alerts (§4.5).
   - `deliver` leaves them to the center and posts the others at once, as before. It compares a pending request's time as well as its identifier, so a request from before an alert moved doesn't hold that alert back.
   - `apply` doesn't remove or add an alert that is due and that the center has (steps 4 and 6). Its report doesn't count such an alert as unconfirmed, and the confirmed coverage doesn't end at it.
   - An app may apply a plan and deliver the same schedule's due alerts in either order.
   - `deliver` can't always know at once whether an alert is on its way: when its request is still pending after its time, when the app has just been started again, or when a setting has moved the alert. Then it looks for the alert for about 30 seconds before it posts it, while other calls run. Halfway it withdraws a request that is still pending, so that its own post can't meet the center's delivery. Cancelling the call doesn't end this. When the Mac sleeps for five minutes or more meanwhile, it's too late for the alert.

   The API is unchanged.

   The modelled center of `Vectors/README.md` now delivers as macOS does. An alert is on neither list for the first half second after its time, and a request added under its identifier in that time cancels it. 59 of the 60 existing reconciliation vectors and every alert vector stay as they were. `reconciliation.deliver.due-alerts` has a new first step, an earlier `deliver` without alerts: a scheduler whose first read comes after its alerts' time now looks for them before it posts them, and that isn't what this vector is about. 63 vectors in `reconciliation/center.json` are new. SalahKit 0.4.1 fails 47 of them; the others pin results it already gave, such as posting an alert whose request it had withdrawn in time or that the center didn't keep. An independent Python model computed the new vectors from §4.5.
