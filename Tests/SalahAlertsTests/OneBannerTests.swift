#if canImport(UserNotifications) && !os(tvOS)
  import Foundation
  import SalahAlerts
  import SalahCore
  import Testing
  import UserNotifications

  /// One banner for each alert, never two and never none (RFC 0003 §4.5, The center's alerts).
  ///
  /// An app that keeps running gives the center its plan with `apply`, and the alerts that come
  /// due to `deliver`. For a moment after an alert's time the center lists the alert nowhere,
  /// and any call of the scheduler can fall into that moment. A post that does costs the alert,
  /// as it does on macOS. So the first tests try every moment: a call takes 20 milliseconds here,
  /// and they start the calls in steps of 10, so the alert's time comes before and after the work
  /// of each call in turn.
  @Suite struct OneBannerTests {
    nonisolated static let time = Fixture.time(.asr)
    nonisolated static let asr = alert(.asr, at: time)
    nonisolated static let maghrib = alert(.maghrib, at: Fixture.time(.maghrib))

    nonisolated static func alert(_ prayer: PrayerKind, at fireDate: Date) -> PlannedAlert {
      PlannedAlert(
        id: Fixture.identity(prayer, .atTime),
        event: PrayerEvent(scheduleDay: Fixture.day, kind: prayer, time: fireDate),
        fireDate: fireDate, sound: .system)
    }

    nonisolated static func identifier(_ alert: PlannedAlert) -> String {
      alert.id.requestIdentifier(prefix: "salah.")
    }

    /// The centers the tests run against. macOS delivered banners 0.3 to 0.6 seconds after the
    /// alert's time, a test alert on a busy Mac more than ten seconds after it, and quiet
    /// notifications within a few milliseconds. A request that an app adds meanwhile under the
    /// same identifier costs both, except for quiet notifications, which then come twice. macOS
    /// lists an alert once it has delivered it. The last center never lists one, which an app has
    /// to expect when Notification Center is off for it.
    nonisolated enum Center: CaseIterable, Sendable {
      case banners, busy, quiet, offTheList

      func timing(takes: TimeInterval? = 0.01) -> ModelCenter.Timing {
        var timing = ModelCenter.Timing(takes: takes, call: 0.02)
        switch self {
        case .banners: break
        case .busy: timing.delivers = 11
        case .quiet: (timing.delivers, timing.cancels) = (0.005, false)
        case .offTheList: timing.lists = false
        }
        return timing
      }
    }

    /// What the app plans when it applies a new plan around the alert's time.
    nonisolated enum Plan: CaseIterable, Sendable {
      /// The same alerts, in the same words.
      case same
      /// The same alerts in other words, as after a change of language.
      case reworded
      /// Without the alert: the engine has reported it, and a clock change excludes it.
      case without
    }

    nonisolated enum Order: CaseIterable, Sendable { case applyFirst, deliverFirst, atOnce }

    /// A running app on a modelled center, with Asr's and Maghrib's alerts.
    nonisolated struct App: Sendable {
      let clock: TestClock
      let center: ModelCenter
      let looks = Looks()
      private(set) var scheduler: NotificationScheduler

      init(_ timing: ModelCenter.Timing = .init(), at now: Date = Fixture.date(6, 0)) {
        let clock = TestClock(now)
        self.clock = clock
        center = ModelCenter(clock: clock, timing: timing)
        scheduler = Self.scheduler(center, clock, looks)
      }

      /// The app quits and starts again: a new scheduler on the same center.
      mutating func restart() {
        scheduler = Self.scheduler(center, clock, looks)
      }

      static func scheduler(
        _ center: ModelCenter, _ clock: TestClock, _ looks: Looks
      ) -> NotificationScheduler {
        NotificationScheduler(
          identifierPrefix: "salah.", namespace: "prayers", center: center, now: { clock.now },
          pause: {
            await looks.add()
            clock.advance(by: 0.5)
          })
      }

      /// Plans from the clock's moment, as the planner does, and applies the plan.
      @discardableResult
      func apply(
        _ alerts: [PlannedAlert], wording: String = "v1"
      ) async throws -> NotificationApplyReport {
        let now = clock.now
        let plan = NotificationPlan(
          namespace: "prayers", effectiveRange: DateInterval(start: now, duration: 86_400),
          alerts: alerts.filter { $0.fireDate >= now }, coveredUntil: now + 86_400,
          coverageByKind: [:])
        return try await scheduler.apply(plan, content: Self.content(wording))
      }

      func apply(_ plan: Plan) async throws {
        switch plan {
        case .same: try await apply([asr, maghrib])
        case .reworded: try await apply([asr, maghrib], wording: "v2")
        case .without: try await apply([maghrib])
        }
      }

      @discardableResult
      func deliver(_ alerts: [PlannedAlert]) async throws -> NotificationDeliveryReport {
        try await scheduler.deliver(alerts, content: Self.content("v1"))
      }

      static func content(
        _ wording: String
      ) -> @Sendable (PlannedAlert) -> UNMutableNotificationContent {
        { alert in
          let content = UNMutableNotificationContent()
          content.title = alert.id.prayer.rawValue
          content.body = wording
          return content
        }
      }

      /// Moves the clock to `date`, unless it's past it.
      func wait(until date: Date) {
        clock.set(max(clock.now, date))
      }

      /// How many banners the alert gets in the end: everything the center still holds for it
      /// has a minute to come out.
      func banners(for alert: PlannedAlert) -> Int {
        wait(until: alert.fireDate)
        clock.advance(by: 60)
        return center.shown.filter { $0 == identifier(alert) }.count
      }
    }

    /// Counts how often `deliver` paused to look again, and can do something before a look.
    nonisolated final class Looks: @unchecked Sendable {
      // @unchecked: `value` and `actions` are only read and written while holding `lock`.
      private let lock = NSLock()
      private var value = 0
      private var actions: [Int: @Sendable () async throws -> Void] = [:]
      var count: Int { lock.withLock { value } }

      func before(_ look: Int, _ body: @escaping @Sendable () async throws -> Void) {
        lock.withLock { actions[look] = body }
      }

      func add() async {
        let body = lock.withLock { () -> (@Sendable () async throws -> Void)? in
          value += 1
          return actions[value]
        }
        do { try await body?() } catch { Issue.record(error) }
      }
    }

    // MARK: Every way in

    /// The engine reports the alert right after its time, and the center shows it by itself.
    @Test(arguments: Center.allCases)
    func onTime(_ center: Center) async throws {
      for delay in [0, 0.001, 0.15, 0.25, 0.45, 0.9, 5, 10.9, 11.1, 290] {
        let app = App(center.timing())
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time + delay)
        let report = try await app.deliver([Self.asr])
        #expect(app.banners(for: Self.asr) == 1, "reported \(delay) s after its time")
        #expect(report.skipped == [Self.asr.occurrenceID], "reported \(delay) s after its time")
        #expect(app.banners(for: Self.maghrib) == 1)
      }
    }

    /// The app applies a plan while the alert comes due: up to three seconds before its time and
    /// one after it. The plan before had the alert, or it's new. The engine's report comes with
    /// it, as on a wake-up of the Mac, or 0.15 seconds after the alert's time.
    @Test(arguments: [Center.banners, .quiet, .offTheList], Plan.allCases)
    func anApplyAtThatVeryMoment(_ center: Center, _ plan: Plan) async throws {
      let moments =
        [-3, -2.6, -2.5, -2.4, -2, -1.5, -1, -0.5, 0.05, 0.1, 0.2, 0.3, 0.5, 1]
        + stride(from: -0.245, through: 0.035, by: 0.01).map { $0 }
      let engineReports = [
        (early: true, isNew: false), (false, false), (true, true), (false, true),
      ]
      var wrong: [String] = []
      for moment in moments {
        for order in Order.allCases {
          for (reportsEarly, isNew) in engineReports {
            let app = App(center.timing())
            try await app.apply(isNew ? [Self.maghrib] : [Self.asr, Self.maghrib])
            app.clock.set(Self.time + moment)
            let reported = Self.time + (reportsEarly ? -1.5 : 0.15)
            switch order {
            case .applyFirst:
              try await app.apply(plan)
              app.wait(until: reported)
              try await app.deliver([Self.asr])
            case .deliverFirst:
              app.wait(until: reported)
              try await app.deliver([Self.asr])
              try await app.apply(plan)
            case .atOnce:
              app.wait(until: reported)
              async let applied: Void = app.apply(plan)
              async let delivered = app.deliver([Self.asr])
              _ = try await (applied, delivered)
            }
            let banners = app.banners(for: Self.asr)
            if banners != 1 {
              wrong.append("\(banners) at \(moment) s, \(order)\(isNew ? ", new" : "")")
            }
          }
        }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of \(moments.count * 12): \(wrong.prefix(8))")
    }

    /// Every call to the center takes a second. A batch that began well before the alert was due
    /// then gets to its removal, or to its add, when the alert is due or has come out.
    @Test(arguments: Plan.allCases, Order.allCases)
    func anApplyOnASlowCenter(_ plan: Plan, _ order: Order) async throws {
      var wrong: [String] = []
      for start in stride(from: -9, through: 0, by: 0.25) {
        let app = App(ModelCenter.Timing(takes: 0.01, lists: false, call: 1))
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time + start)
        switch order {
        case .applyFirst:
          try await app.apply(plan)
          app.wait(until: Self.time + 0.15)
          try await app.deliver([Self.asr])
        case .deliverFirst:
          app.wait(until: Self.time - 1.5)
          try await app.deliver([Self.asr])
          try await app.apply(plan)
        case .atOnce:
          app.wait(until: Self.time - 1.5)
          async let applied: Void = app.apply(plan)
          async let delivered = app.deliver([Self.asr])
          _ = try await (applied, delivered)
        }
        let banners = app.banners(for: Self.asr)
        if banners != 1 { wrong.append("\(banners), applied at \(start) s") }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of 37: \(wrong.prefix(8))")
    }

    /// The Mac sleeps through the alert, or the clock is set forward over it. The center and the
    /// app get going at the same time, and the center begins with the alert before, between or
    /// after the app's calls, or so late that `deliver` has withdrawn the request.
    @Test(arguments: Center.allCases, Order.allCases)
    func afterASleep(_ center: Center, _ order: Order) async throws {
      let delays =
        stride(from: 0, through: 0.5, by: 0.01).map { $0 } + [1, 2, 5, 10, 14.9, 16, 17, 20, 33]
      var wrong: [String] = []
      for delay in delays {
        let app = App(center.timing(takes: 0))
        try await app.apply([Self.asr, Self.maghrib])
        app.center.sleep()
        app.clock.set(Self.time + 60)
        app.center.wake(after: delay)
        switch order {
        case .applyFirst:
          try await app.apply([Self.asr, Self.maghrib])
          try await app.deliver([Self.asr])
        case .deliverFirst:
          try await app.deliver([Self.asr])
          try await app.apply([Self.asr, Self.maghrib])
        case .atOnce:
          async let applied = app.apply([Self.asr, Self.maghrib])
          async let delivered = app.deliver([Self.asr])
          _ = try await (applied, delivered)
        }
        let banners = app.banners(for: Self.asr)
        if banners != 1 { wrong.append("\(banners), begun \(delay) s after the wake") }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of \(delays.count): \(wrong.prefix(8))")
    }

    /// The center begins with a late request while `deliver` withdraws it after the 30th look:
    /// before that look's reads, between them and the withdrawal, or not at all any more. A
    /// delivery that has begun goes on, and a later look finds the alert, also when the task is
    /// cancelled right after the withdrawal.
    @Test(arguments: [Center.banners, .busy, .quiet], [false, true])
    func begunAroundTheWithdrawal(_ center: Center, _ isCancelled: Bool) async throws {
      var outcomes: Set<String> = []
      for delay in stride(from: 15.9, through: 16.5, by: 0.01) {
        let app = App(center.timing(takes: 0))
        try await app.apply([Self.asr, Self.maghrib])
        app.center.sleep()
        app.clock.set(Self.time + 60)
        app.center.wake(after: delay)
        if isCancelled { app.looks.before(31) { withUnsafeCurrentTask { $0?.cancel() } } }
        let report = try await Task { try await app.deliver([Self.asr]) }.value
        let withdrawn = app.center.calls.contains { $0["removePending"] != nil }
        outcomes.insert(
          (withdrawn ? "withdrawn" : "left") + (report.posted.isEmpty ? ", skipped" : ", posted"))
        #expect(app.banners(for: Self.asr) == 1, "begun \(delay) s after the wake")
      }
      #expect(outcomes == ["left, skipped", "withdrawn, skipped", "withdrawn, posted"])
    }

    /// The clock is set back a little, right after the center has shown the alert and before the
    /// engine has reported it. The alert is ahead again, the engine reports it early, and the
    /// new plan has it.
    @Test(arguments: Center.allCases)
    func afterTheClockIsSetBack(_ center: Center) async throws {
      for order in [Order.applyFirst, .deliverFirst] {
        let app = App(center.timing())
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time + 0.1)
        #expect(app.center.shown == [Self.identifier(Self.asr)])
        app.clock.set(Self.time - 0.8)
        if order == .applyFirst { try await app.apply([Self.asr, Self.maghrib]) }
        try await app.deliver([Self.asr])
        if order == .deliverFirst { try await app.apply([Self.asr, Self.maghrib]) }
        #expect(app.banners(for: Self.asr) == 1, "\(order)")
      }
    }

    /// The person clears the alert before the engine reports it, or before the app replans.
    @Test func afterThePersonHasClearedIt() async throws {
      let app = App(Center.banners.timing())
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 20)
      app.center.clearDelivered()
      #expect(app.center.delivered.isEmpty)
      try await app.apply([Self.asr, Self.maghrib])
      let report = try await app.deliver([Self.asr])
      #expect(report.skipped == [Self.asr.occurrenceID])
      #expect(app.banners(for: Self.asr) == 1)
    }

    /// The app is started again between scheduling the alert and its time. The new scheduler
    /// learns what the center has from its first read, as long as that's before the alert's time.
    @Test(arguments: Center.allCases, Plan.allCases)
    func afterTheAppIsStartedAgain(_ center: Center, _ plan: Plan) async throws {
      // The first read does its work 0.03 seconds after the batch starts.
      let moments =
        [-9_000, -60, -3, -2.5, -1] + stride(from: -0.305, through: -0.035, by: 0.01).map { $0 }
      var wrong: [String] = []
      for moment in moments {
        var app = App(center.timing())
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time + moment)
        app.restart()
        try await app.apply(plan)
        app.wait(until: Self.time + 0.15)
        try await app.deliver([Self.asr])
        let banners = app.banners(for: Self.asr)
        if banners != 1 { wrong.append("\(banners), started \(moment) s after its time") }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of \(moments.count): \(wrong.prefix(8))")
    }

    /// The app is started again right at the alert's time or up to 90 seconds after it, so the
    /// first read of the new scheduler can't tell whether the alert is on its way. The earlier
    /// run gave it to the center, or left it out: either way it gets one banner.
    @Test(arguments: [Center.banners, .busy, .quiet], Order.allCases)
    func afterAStartWhileTheAlertComesOut(_ center: Center, _ order: Order) async throws {
      let moments =
        stride(from: -0.045, through: 0.645, by: 0.01).map { $0 } + [1, 2, 5, 10.9, 11, 11.1, 90]
      var wrong: [String] = []
      for moment in moments {
        for plan in Plan.allCases {
          for leftOut in [false, true] {
            var app = App(center.timing())
            try await app.apply(leftOut ? [Self.maghrib] : [Self.asr, Self.maghrib])
            app.clock.set(Self.time + moment)
            app.restart()
            switch order {
            case .applyFirst:
              try await app.apply(plan)
              app.wait(until: Self.time + 0.15)
              try await app.deliver([Self.asr])
            case .deliverFirst:
              app.wait(until: Self.time + 0.15)
              try await app.deliver([Self.asr])
              try await app.apply(plan)
            case .atOnce:
              app.wait(until: Self.time + 0.15)
              let started = app
              async let applied: Void = started.apply(plan)
              async let delivered = started.deliver([Self.asr])
              _ = try await (applied, delivered)
            }
            let banners = app.banners(for: Self.asr)
            if banners != 1 {
              wrong.append("\(banners) at \(moment) s, \(plan)\(leftOut ? ", left out" : "")")
            }
          }
        }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of \(moments.count * 6): \(wrong.prefix(8))")
    }

    /// The plan leaves the alert out, the engine reported it 1.5 seconds early, and `deliver`
    /// posted it. Then the app is started again, before the alert's time or right after it, and
    /// the new engine reports the alert once more.
    @Test(arguments: [Center.banners, .busy, .quiet], Order.allCases)
    func afterAnEarlierRunPostedItEarly(_ center: Center, _ order: Order) async throws {
      var wrong: [String] = []
      for moment in stride(from: -1.43, through: 0.3, by: 0.01) {
        var app = App(center.timing())
        try await app.apply([Self.maghrib])
        app.clock.set(Self.time - 1.5)
        try await app.deliver([Self.asr])
        app.clock.set(Self.time + moment)
        app.restart()
        switch order {
        case .applyFirst:
          try await app.apply([Self.maghrib])
          try await app.deliver([Self.asr])
        case .deliverFirst:
          try await app.deliver([Self.asr])
          try await app.apply([Self.maghrib])
        case .atOnce:
          let started = app
          async let applied = started.apply([Self.maghrib])
          async let delivered = started.deliver([Self.asr])
          _ = try await (applied, delivered)
        }
        let banners = app.banners(for: Self.asr)
        if banners != 1 { wrong.append("\(banners), started \(moment) s after its time") }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of 174: \(wrong.prefix(8))")
    }

    /// The alert moves while the center delivers it, or is late with it: the person has changed a
    /// setting, and the engine reports the alert for its new time, two minutes before. A post
    /// would meet the delivery, so `deliver` waits until the alert is out.
    @Test(arguments: [Center.banners, .busy, .quiet], Order.allCases)
    func anAlertMovedWhileItComesOut(_ center: Center, _ order: Order) async throws {
      let moved = Self.alert(.asr, at: Self.time - 120)
      let moments = stride(from: -0.045, through: 0.645, by: 0.01).map { $0 } + [1, 2, 5, 11, 12]
      var wrong: [String] = []
      for moment in moments {
        for isLate in [false, true] {
          let app = App(center.timing(takes: isLate ? 0 : 0.01))
          try await app.apply([Self.asr, Self.maghrib])
          if isLate {
            app.center.sleep()
            app.clock.set(Self.time + 60)
            app.center.wake(after: max(0, moment))
          } else {
            app.clock.set(Self.time + moment)
          }
          switch order {
          case .applyFirst:
            try await app.apply([moved, Self.maghrib])
            try await app.deliver([moved])
          case .deliverFirst:
            try await app.deliver([moved])
            try await app.apply([moved, Self.maghrib])
          case .atOnce:
            async let applied = app.apply([moved, Self.maghrib])
            async let delivered = app.deliver([moved])
            _ = try await (applied, delivered)
          }
          let banners = app.banners(for: Self.asr)
          if banners != 1 { wrong.append("\(banners) at \(moment) s\(isLate ? ", late" : "")") }
        }
      }
      #expect(wrong.isEmpty, "\(wrong.count) of \(moments.count * 2): \(wrong.prefix(8))")
    }

    /// A plan moves the alert to a later time while the center delivers it. macOS gives up that
    /// delivery, and the alert comes at its new time. A quiet one is out already.
    @Test(arguments: Center.allCases)
    func anAlertMovedToLaterComesAtItsNewTime(_ center: Center) async throws {
      let app = App(center.timing())
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 0.15)
      try await app.deliver([Self.asr])
      let moved = Self.alert(.asr, at: Self.time + 600)
      try await app.apply([moved, Self.maghrib])
      app.clock.set(Self.time + 590)
      #expect(app.center.shown.count == (center == .quiet ? 1 : 0))
      app.clock.set(Self.time + 600.15)
      let report = try await app.deliver([moved])
      #expect(report.skipped == [moved.occurrenceID])
      #expect(app.banners(for: moved) == (center == .quiet ? 2 : 1))
    }

    /// `deliver` gets the same alert more than once: one it posted itself, and one the center
    /// showed.
    @Test(arguments: Center.allCases)
    func deliveredTwice(_ center: Center) async throws {
      for planned in [true, false] {
        for pause in [0, 0.2, 30] {
          let app = App(center.timing())
          try await app.apply(planned ? [Self.asr, Self.maghrib] : [Self.maghrib])
          app.clock.set(Self.time + 0.15)
          try await app.deliver([Self.asr])
          app.clock.advance(by: pause)
          let again = try await app.deliver([Self.asr])
          #expect(again.skipped == [Self.asr.occurrenceID])
          #expect(app.banners(for: Self.asr) == 1, "planned: \(planned), again after \(pause) s")
        }
      }
    }

    // MARK: No alert is lost

    /// The plan left the alert out: it's posted at once, without a look at the center after it.
    @Test(arguments: Center.allCases)
    func anAlertOutsideThePlanIsPostedAtOnce(_ center: Center) async throws {
      for reported in [-1.5, 0.15, 60] {
        for replans in [false, true] {
          let app = App(center.timing())
          try await app.apply([Self.maghrib])
          app.clock.set(Self.time + reported)
          let report = try await app.deliver([Self.asr])
          #expect(report.posted == [Self.asr.occurrenceID])
          #expect(app.looks.count == 0)
          // The next plan has room for it, and the alert is still ahead.
          if replans { try await app.apply([Self.asr, Self.maghrib]) }
          #expect(app.banners(for: Self.asr) == 1, "reported \(reported) s after its time")
        }
      }
    }

    /// What can happen to an alert's request before its time.
    nonisolated enum Loss: CaseIterable, Sendable {
      case addFails, notKept
      /// A request from before the alert moved stays, an hour earlier or later than the alert.
      case earlierRequestStays, laterRequestStays
    }

    /// The center didn't take the alert, or took it and didn't keep it: `deliver` posts it, once.
    /// That holds for a plan applied long before the alert's time and for one applied just before
    /// it.
    @Test(arguments: Loss.allCases, [-34_500, -2, -1, -0.2])
    func anAlertTheCenterDidNotKeepIsPosted(_ loss: Loss, _ applied: TimeInterval) async throws {
      let app = App(Center.banners.timing())
      let asr = Self.identifier(Self.asr)
      switch loss {
      case .addFails, .notKept: break
      case .earlierRequestStays: try await app.apply([Self.alert(.asr, at: Self.time - 3_600)])
      case .laterRequestStays: try await app.apply([Self.alert(.asr, at: Self.time + 3_600)])
      }
      app.clock.set(Self.time + applied)
      app.center.configure(
        failAdds: [.addFails, .laterRequestStays].contains(loss) ? [asr] : [],
        ignoreAdds: loss == .earlierRequestStays ? [asr] : [],
        dropAdds: loss == .notKept ? [asr] : [], failReads: [])
      let installed = try await app.apply([Self.asr, Self.maghrib])
      #expect(installed.confirmed == [Self.maghrib.occurrenceID])
      app.center.configure(failAdds: [], ignoreAdds: [], dropAdds: [], failReads: [])
      app.clock.set(Self.time + 0.15)
      // The earlier request came out an hour before, as the older occurrence it is.
      let before = app.center.shown.filter { $0 == asr }.count
      #expect(before == (loss == .earlierRequestStays ? 1 : 0))
      let report = try await app.deliver([Self.asr])
      #expect(report.posted == [Self.asr.occurrenceID])
      #expect(app.looks.count == 0)
      #expect(app.center.shown.filter { $0 == asr }.count == before + 1)
      // The later request doesn't come out any more: the post has taken its place.
      app.clock.set(Self.time + 3_660)
      #expect(app.banners(for: Self.asr) == before + 1)
    }

    /// The center accepted the alert's request and didn't keep it, and no read could show that.
    /// Nothing says that the center has the alert, so `deliver` posts it.
    @Test func anUnconfirmedAlertIsPosted() async throws {
      let app = App(Center.banners.timing())
      app.center.configure(
        failAdds: [], ignoreAdds: [], dropAdds: [Self.identifier(Self.asr)], failReads: [2])
      let installed = try await app.apply([Self.asr, Self.maghrib])
      #expect(installed.confirmed.isEmpty)
      app.center.configure(failAdds: [], ignoreAdds: [], dropAdds: [], failReads: [])
      app.clock.set(Self.time + 0.15)
      let report = try await app.deliver([Self.asr])
      #expect(report.posted == [Self.asr.occurrenceID])
      #expect(app.banners(for: Self.asr) == 1)
    }

    /// The person changes a setting, and an alert whose time was still ahead has just come due:
    /// it gets one banner, at once, and nothing comes at the old time. When the old time is so
    /// near that the center is about to show the alert, `deliver` leaves it to the center.
    @Test(arguments: Center.allCases, Order.allCases)
    func anAlertMovedIntoThePastGetsOneBanner(_ center: Center, _ order: Order) async throws {
      for ahead in [1, 30, 3_000.0] {
        let app = App(center.timing())
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time - ahead)
        let moved = Self.alert(.asr, at: Self.time - ahead - 60)
        let report: NotificationDeliveryReport
        switch order {
        case .applyFirst:
          try await app.apply([moved, Self.maghrib])
          report = try await app.deliver([moved])
        case .deliverFirst:
          report = try await app.deliver([moved])
          try await app.apply([moved, Self.maghrib])
        case .atOnce:
          async let applied = app.apply([moved, Self.maghrib])
          async let delivered = app.deliver([moved])
          report = try await delivered
          _ = try await applied
        }
        #expect((ahead == 1 ? report.skipped : report.posted) == [moved.occurrenceID])
        #expect(app.looks.count == 0)
        #expect(app.banners(for: Self.asr) == 1, "the old time was \(ahead) s ahead")
      }
    }

    /// The scheduler withdrew the request in time, because a plan no longer had the alert or
    /// because alerts weren't allowed: `deliver` posts it at once.
    @Test func anAlertTheSchedulerWithdrewIsPosted() async throws {
      for denied in [false, true] {
        let app = App(Center.offTheList.timing())
        try await app.apply([Self.asr, Self.maghrib])
        // Without authorization even a due request goes.
        app.clock.set(Self.time - (denied ? 1 : 10))
        if denied { app.center.setAuthorization(.denied) }
        try await app.apply([Self.maghrib])
        #expect(app.center.pending[Self.identifier(Self.asr)] == nil)
        app.center.setAuthorization(.authorized)
        app.clock.set(Self.time + 0.15)
        let report = try await app.deliver([Self.asr])
        #expect(report.posted == [Self.asr.occurrenceID], "denied: \(denied)")
        #expect(app.looks.count == 0)
        #expect(app.banners(for: Self.asr) == 1, "denied: \(denied)")
      }
    }

    /// A center that never gets to two overdue requests: `deliver` looks 30 times, half a second
    /// apart, withdraws the requests, looks 30 times more, and then posts the alerts. What else
    /// came due doesn't wait for that.
    @Test(arguments: Order.allCases)
    func anAlertTheCenterNeverShowsIsPosted(_ order: Order) async throws {
      let app = App(Center.banners.timing(takes: nil))
      // It comes out before Asr's alert, and its identifier sorts after Asr's.
      let dhuhr = Self.alert(.dhuhr, at: Self.time - 30)
      let planned = [dhuhr, Self.asr, Self.maghrib]
      try await app.apply(planned)
      let leftOut = Self.alert(.isha, at: Self.time)
      let due = [Self.asr, leftOut, dhuhr]
      app.clock.set(Self.time + 60)
      let report: NotificationDeliveryReport
      switch order {
      case .applyFirst:
        try await app.apply(planned)
        report = try await app.deliver(due)
      case .deliverFirst:
        report = try await app.deliver(due)
        try await app.apply(planned)
      case .atOnce:
        async let applied = app.apply(planned)
        async let delivered = app.deliver(due)
        report = try await delivered
        _ = try await applied
      }
      #expect(report.posted == [dhuhr, Self.asr, leftOut].map(\.occurrenceID))
      #expect(report.skipped.isEmpty && report.failures.isEmpty)
      #expect(app.looks.count == 60)
      // The alert the plan left out at once, then the looks and the two alerts.
      #expect(app.center.shown == [leftOut, dhuhr, Self.asr].map(Self.identifier))
      let calls = app.center.calls
      if order != .atOnce {
        func posted(_ alert: PlannedAlert) -> JSON {
          .object(["addImmediate": .string(Self.identifier(alert))])
        }
        let looks = (1...30).flatMap { _ -> [JSON] in
          ["pendingRequests", "deliveredNotifications"]
        }
        let withdrawn = [Self.asr, dhuhr].map { JSON.string(Self.identifier($0)) }
        let expected =
          [posted(leftOut)] + looks + [.object(["removePending": .array(withdrawn)])] + looks
          + [posted(dhuhr), posted(Self.asr)]
        let posting = try #require(calls.firstIndex(of: expected[0]))
        #expect(Array(calls[posting...].prefix(expected.count)) == expected)
      }
      #expect(calls.filter { $0["removePending"] != nil }.count == 1)
      #expect(app.center.pending.keys.map { $0 } == [Self.identifier(Self.maghrib)])
      #expect(app.banners(for: Self.asr) == 1)
      #expect(app.banners(for: dhuhr) == 1)
    }

    /// The center never gets to the alert, and rejects the post as well. `deliver` had withdrawn
    /// the request, so the center doesn't have the alert any more: the next call posts it at once.
    @Test func aRejectedPostIsTriedAgain() async throws {
      let app = App(Center.banners.timing(takes: nil))
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 60)
      app.center.configure(
        failAdds: [Self.identifier(Self.asr)], ignoreAdds: [], dropAdds: [], failReads: [])
      let rejected = try await app.deliver([Self.asr])
      #expect(rejected.failures.keys.map { $0 } == [Self.asr.id])
      #expect(rejected.posted.isEmpty && rejected.skipped.isEmpty)
      #expect(app.looks.count == 60)
      #expect(app.center.pending[Self.identifier(Self.asr)] == nil)
      app.center.configure(failAdds: [], ignoreAdds: [], dropAdds: [], failReads: [])
      let report = try await app.deliver([Self.asr])
      #expect(report.posted == [Self.asr.occurrenceID])
      #expect(app.looks.count == 60)
      #expect(app.banners(for: Self.asr) == 1)
    }

    /// The person denies notifications while `deliver` looks, and the app replans: the plan
    /// removes every request, a late one too. macOS then rejects what an app posts, so the alert
    /// fails and nothing comes out.
    @Test func alertsTurnedOffDuringTheWait() async throws {
      let app = App(Center.banners.timing(takes: nil))
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 60)
      app.looks.before(3) {
        app.center.setAuthorization(.denied)
        app.center.configure(
          failAdds: [Self.identifier(Self.asr)], ignoreAdds: [], dropAdds: [], failReads: [])
        try await Self.duringAPause { try await app.apply([Self.maghrib]) }
      }
      let report = try await app.deliver([Self.asr])
      #expect(report.failures.keys.map { $0 } == [Self.asr.id])
      #expect(app.center.pending.isEmpty)
      #expect(app.banners(for: Self.asr) == 0)
    }

    /// Whether the condition holds within two seconds. So a scheduler that gets stuck fails a test
    /// and doesn't hang it.
    static func soon(_ condition: @Sendable () async -> Bool) async throws -> Bool {
      for _ in 0..<1_000 {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(2))
      }
      return false
    }

    /// Makes other calls while `deliver` pauses.
    static func duringAPause(
      _ calls: @escaping @Sendable () async throws -> Void
    ) async throws {
      let finished = ReconciliationVector.Flag()
      let others = Task {
        try await calls()
        finished.set()
      }
      let inTime = try await soon { finished.value }
      #expect(inTime, "other calls wait until deliver is done")
      if inTime { try await others.value }
    }

    /// Other calls don't wait while `deliver` looks: an alert the plan left out is posted, and a
    /// plan applied, before the next look.
    @Test func otherCallsRunWhileDeliverWaits() async throws {
      let app = App(Center.banners.timing(takes: nil))
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 60)
      let leftOut = Self.alert(.isha, at: Self.time + 60)
      app.looks.before(3) {
        try await Self.duringAPause {
          let report = try await app.deliver([leftOut])
          #expect(report.posted == [leftOut.occurrenceID])
          try await app.apply([Self.maghrib])
        }
        #expect(app.center.shown == [Self.identifier(leftOut)])
      }
      let report = try await app.deliver([Self.asr])
      #expect(report.posted == [Self.asr.occurrenceID])
      #expect(app.looks.count == 60)
      #expect(app.center.shown == [leftOut, Self.asr].map(Self.identifier))
    }

    /// The same alert is reported again while a `deliver` still looks for it: before, right after
    /// and long after the withdrawal, and before the last look. The second call skips it at once,
    /// and the first one posts it, once.
    @Test(arguments: [1, 30, 31, 45, 60])
    func anotherCallLooksForTheAlertAlready(_ look: Int) async throws {
      let app = App(Center.banners.timing(takes: nil))
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 60)
      app.looks.before(look) {
        try await Self.duringAPause {
          let second = try await app.deliver([Self.asr])
          #expect(second.skipped == [Self.asr.occurrenceID])
        }
        #expect(app.looks.count == look)
      }
      let first = try await app.deliver([Self.asr])
      #expect(first.posted == [Self.asr.occurrenceID])
      #expect(app.looks.count == 60)
      let third = try await app.deliver([Self.asr])
      #expect(third.skipped == [Self.asr.occurrenceID])
      #expect(app.center.shown == [Self.identifier(Self.asr)])
    }

    /// `deliver` looks for two alerts of a late center, and a plan moves one of them ahead. The
    /// call is done with that one, and looks only for the other. When the alert moves once more
    /// and is due at once, another call shows it.
    @Test func anotherCallPostsWhatThisOneIsDoneWith() async throws {
      let app = App(Center.banners.timing(takes: 0))
      let dhuhr = Self.alert(.dhuhr, at: Self.time - 30)
      try await app.apply([dhuhr, Self.asr, Self.maghrib])
      app.center.sleep()
      app.clock.set(Self.time + 60)
      app.looks.before(2) {
        try await Self.duringAPause {
          try await app.apply([Self.alert(.asr, at: Self.time + 600), Self.maghrib])
        }
        app.looks.before(5) {
          let moved = Self.alert(.asr, at: app.clock.now - 5)
          try await Self.duringAPause {
            try await app.apply([Self.maghrib])
            let second = try await app.deliver([moved])
            #expect(second.posted == [moved.occurrenceID])
          }
        }
      }
      let first = try await app.deliver([dhuhr, Self.asr])
      #expect(first.posted == [dhuhr.occurrenceID])
      #expect(first.skipped == [Self.asr.occurrenceID])
      #expect(app.center.shown == [Self.asr, dhuhr].map(Self.identifier))
    }

    /// Two calls at the same moment get the same alert, which a late center gets to during the
    /// wait, or not at all: there's one banner.
    @Test(arguments: [0.25, 2, nil])
    func twoCallsForOneAlert(_ wakes: TimeInterval?) async throws {
      let app = App(Center.banners.timing(takes: 0))
      try await app.apply([Self.asr, Self.maghrib])
      app.center.sleep()
      app.clock.set(Self.time + 60)
      if let wakes { app.center.wake(after: wakes) }
      async let first = app.deliver([Self.asr])
      async let second = app.deliver([Self.asr])
      let reports = try await [first, second]
      #expect(reports.flatMap(\.posted) == (wakes == nil ? [Self.asr.occurrenceID] : []))
      #expect(reports.allSatisfy { $0.failures.isEmpty })
      #expect(app.center.shown == [Self.identifier(Self.asr)])
    }

    /// The plan moves the alert while `deliver` waits for the center. The new request isn't late:
    /// `deliver` leaves it alone, and the alert comes out at its new time.
    @Test func anAlertMovedDuringTheWaitKeepsItsNewRequest() async throws {
      let app = App(Center.banners.timing(takes: 0))
      try await app.apply([Self.asr, Self.maghrib])
      app.center.sleep()
      app.clock.set(Self.time + 60)
      let moved = Self.alert(.asr, at: Self.time + 600)
      app.looks.before(3) {
        try await Self.duringAPause { try await app.apply([moved, Self.maghrib]) }
      }
      let report = try await app.deliver([Self.asr])
      #expect(report.skipped == [Self.asr.occurrenceID])
      #expect(app.looks.count == 3)
      app.center.wake()
      #expect(app.center.shown.isEmpty)
      #expect(app.banners(for: moved) == 1)
    }

    /// The clock was ahead, and it's set back while `deliver` waits for the center. The alert's
    /// time is ahead again, so the center isn't late: it shows the alert then, and not now.
    @Test func theClockIsSetBackDuringTheWait() async throws {
      let app = App(Center.banners.timing(takes: 0))
      try await app.apply([Self.asr, Self.maghrib])
      app.center.sleep()
      app.clock.set(Self.time + 60)
      app.looks.before(3) { app.clock.set(Self.time - 3_600) }
      let report = try await app.deliver([Self.asr])
      #expect(report.skipped == [Self.asr.occurrenceID])
      #expect(app.looks.count == 3)
      app.center.wake()
      #expect(app.center.shown.isEmpty)
      #expect(app.banners(for: Self.asr) == 1)
    }

    /// `deliver` stops looking as soon as the center has taken the alert, and a look that fails
    /// tells it nothing.
    @Test func deliverStopsLookingOnceTheCenterHasTheAlert() async throws {
      let app = App(Center.offTheList.timing(takes: 1))
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 0.15)
      // The morning's plan read the pending requests twice and this call once; its first three
      // looks fail. The center takes the alert before the second one.
      app.center.configure(failAdds: [], ignoreAdds: [], dropAdds: [], failReads: [4, 5, 6])
      let report = try await app.deliver([Self.asr])
      #expect(report.skipped == [Self.asr.occurrenceID])
      #expect(app.looks.count == 4)
      #expect(app.banners(for: Self.asr) == 1)
    }

    /// An app's scheduler really waits half a second before each look, in a cancelled task too.
    /// The shortest of four waits counts, since a busy machine makes them longer.
    @Test(arguments: [false, true])
    func aLookComesHalfASecondLater(_ isCancelled: Bool) async throws {
      let clock = TestClock(Fixture.date(6, 0))
      let center = ModelCenter(clock: clock)
      let scheduler = NotificationScheduler(
        identifierPrefix: "salah.", namespace: "prayers", center: center, now: { clock.now })
      let plan = NotificationPlan(
        namespace: "prayers", effectiveRange: DateInterval(start: clock.now, duration: 86_400),
        alerts: [Self.asr], coveredUntil: clock.now + 86_400, coverageByKind: [:])
      _ = try await scheduler.apply(plan, content: App.content("v1"))
      // The center gets to the alert right after the fourth read.
      center.beginStep(readBackAt: nil, late: 4)
      clock.set(Self.time + 60)
      let report = try await Task {
        if isCancelled { withUnsafeCurrentTask { $0?.cancel() } }
        return try await scheduler.deliver([Self.asr], content: App.content("v1"))
      }.value
      #expect(report.skipped == [Self.asr.occurrenceID])
      let reads = center.pendingReadTimes.suffix(5)
      let waits = zip(reads, reads.dropFirst()).map { $0.duration(to: $1) }
      #expect(waits.count == 4)
      #expect(try #require(waits.min()) >= .milliseconds(500))
    }

    /// The task that called `deliver` is cancelled, before the call or while it looks for an alert
    /// that may be on its way. It goes on looking: a post right then could cost the alert, and so
    /// could giving it up.
    @Test(arguments: [Center.banners, .busy, .quiet], [0, 1, 2, 5, 31])
    func aCancelledDeliverGoesOn(_ center: Center, _ look: Int) async throws {
      for leftOut in [false, true] {
        var app = App(center.timing())
        try await app.apply(leftOut ? [Self.maghrib] : [Self.asr, Self.maghrib])
        app.clock.set(Self.time + 0.05)
        app.restart()
        if look > 0 { app.looks.before(look) { withUnsafeCurrentTask { $0?.cancel() } } }
        let started = app
        let report = try await Task {
          if look == 0 { withUnsafeCurrentTask { $0?.cancel() } }
          return try await started.deliver([Self.asr])
        }.value
        #expect((leftOut ? report.posted : report.skipped) == [Self.asr.occurrenceID])
        #expect(app.banners(for: Self.asr) == 1)
      }
    }

    /// What `deliver` looks for when the Mac goes to sleep, or the system suspends the app.
    nonisolated enum Wait: CaseIterable, Sendable {
      /// The plan had left the alert out, and the app was started again.
      case leftOut
      /// It has come out after the app's start, and the person has cleared it.
      case cleared
      /// `deliver` has just withdrawn its request.
      case withdrawn
      /// Its request is still pending.
      case pending
    }

    /// The Mac sleeps while `deliver` looks for an alert. If it slept for five minutes or more, it's
    /// too late: an alert comes neither hours after its time nor for a second time. What is still
    /// pending stays the center's.
    @Test(arguments: Wait.allCases)
    func itsTooLateAfterFiveMinutes(_ wait: Wait) async throws {
      for (asleep, isTooLate) in [(240.0, false), (10_800, true)] {
        var app = App(Center.banners.timing(takes: wait == .withdrawn ? nil : 0))
        try await app.apply(wait == .leftOut ? [Self.maghrib] : [Self.asr, Self.maghrib])
        if wait == .pending { app.center.sleep() }
        app.clock.set(Self.time + 0.15)
        if wait == .leftOut || wait == .cleared { app.restart() }
        let started = app
        app.looks.before(wait == .withdrawn ? 31 : 1) {
          started.clock.advance(by: asleep)
          if wait == .cleared { started.center.clearDelivered() }
        }
        let report = try await app.deliver([Self.asr])
        #expect(report.posted == (isTooLate ? [] : [Self.asr.occurrenceID]))
        #expect(report.skipped == (isTooLate ? [Self.asr.occurrenceID] : []))
        if wait == .pending { app.center.wake() }
        let own = wait == .cleared || (wait == .pending && isTooLate) ? 1 : 0
        #expect(app.banners(for: Self.asr) == own + (isTooLate ? 0 : 1))
        #expect(app.looks.count == (isTooLate ? (wait == .withdrawn ? 31 : 1) : 60))
        // The call is done with the alert then. Another one doesn't leave the alert to it.
        if wait == .withdrawn && isTooLate {
          #expect(try await app.deliver([Self.asr]).posted == [Self.asr.occurrenceID])
        }
      }
    }

    /// Shorter sleeps don't add up, or `deliver` could give up an alert whose request it has just
    /// withdrawn. A look whose read fails counts as one, too.
    @Test(arguments: [false, true])
    func shorterSleepsDoNotAddUp(_ fails: Bool) async throws {
      let app = App(Center.banners.timing(takes: nil))
      try await app.apply([Self.asr, Self.maghrib])
      app.clock.set(Self.time + 0.15)
      // The batch makes the first two reads, and the third comes before the first look.
      app.center.configure(
        failAdds: [], ignoreAdds: [], dropAdds: [], failReads: fails ? [4, 33, 34] : [])
      for look in [1, 2, 30, 31, 32, 60] {
        app.looks.before(look) { app.clock.advance(by: 299) }
      }
      let report = try await app.deliver([Self.asr])
      #expect(report.posted == [Self.asr.occurrenceID])
      #expect(app.looks.count == 60)
      #expect(app.banners(for: Self.asr) == 1)
    }

    // MARK: What the scheduler remembers

    /// An alert that moves after it has come out is another occurrence: it gets its own banner,
    /// whoever shows it, and the first one isn't repeated. When the center never listed the first
    /// one, `deliver` can't tell that it's out, and looks for it before it posts the moved one.
    @Test(arguments: Center.allCases)
    func aMovedAlertGetsItsOwnBanner(_ center: Center) async throws {
      let moved = Self.alert(.asr, at: Self.time + 600)
      for planned in [true, false] {
        let app = App(center.timing())
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time + 0.15)
        try await app.deliver([Self.asr])
        app.clock.set(Self.time + 20)
        if planned { try await app.apply([moved, Self.maghrib]) }
        app.clock.set(Self.time + 600.15)
        let report = try await app.deliver([moved])
        #expect((planned ? report.skipped : report.posted) == [moved.occurrenceID])
        #expect(app.looks.count == (center == .offTheList && !planned ? 60 : 0))
        app.clock.advance(by: 30)
        let again = try await app.deliver([Self.asr])
        #expect(again.skipped == [Self.asr.occurrenceID])
        #expect(app.banners(for: moved) == 2, "planned: \(planned)")
      }
    }

    /// The bounds of a due alert: from 2.5 seconds before its time a plan without it leaves its
    /// request alone, and until a day after it a second report doesn't repeat it.
    @Test func anAlertIsDueFromJustBeforeItsTimeUntilADayAfterIt() async throws {
      for (early, stays) in [(2.5, true), (2.501, false)] {
        let app = App(ModelCenter.Timing())
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time - early)
        try await app.apply([Self.maghrib])
        #expect((app.center.pending[Self.identifier(Self.asr)] != nil) == stays, "\(early) s early")
      }
      for (late, skips) in [(86_399.999, true), (86_400, false)] {
        let app = App(ModelCenter.Timing(lists: false))
        try await app.apply([Self.asr, Self.maghrib])
        app.clock.set(Self.time + late)
        let report = try await app.deliver([Self.asr])
        #expect(report.posted.isEmpty == skips, "\(late) s late")
      }
      // A center that still hasn't shown the alert a day later keeps its request no longer.
      for (late, stays) in [(86_399.999, true), (86_400, false)] {
        let app = App(ModelCenter.Timing(takes: nil))
        try await app.apply([Self.asr])
        app.clock.set(Self.time + late)
        try await app.apply([])
        #expect((app.center.pending[Self.identifier(Self.asr)] != nil) == stays, "\(late) s late")
      }
    }

    /// A fire date with a fraction of a second: its request fires up to a second later, and the
    /// engine can report the alert 1.5 seconds before its fire date. A plan without the alert
    /// leaves the request alone from then on, and `deliver` knows the alert by its request's time.
    @Test(arguments: [0.002, 0.25, 0.999])
    func aFractionOfASecondCountsAsDueToo(_ fraction: TimeInterval) async throws {
      let asr = Self.alert(.asr, at: Self.time + fraction)
      for reported in [asr.fireDate - 1.5, asr.fireDate + 0.15, Self.time + 1.15] {
        for (order, lists) in [
          (Order.applyFirst, true), (.deliverFirst, true), (.applyFirst, false),
          (.deliverFirst, false),
        ] {
          let app = App(ModelCenter.Timing(lists: lists))
          try await app.apply([asr, Self.maghrib])
          app.clock.set(reported)
          if order == .applyFirst { try await app.apply([Self.maghrib]) }
          let report = try await app.deliver([asr])
          #expect(report.skipped == [asr.occurrenceID])
          #expect(app.looks.count == 0)
          if order == .deliverFirst { try await app.apply([Self.maghrib]) }
          #expect(
            app.banners(for: asr) == 1,
            "\(order), \(reported.timeIntervalSince(Self.time)) s after the whole second")
        }
      }
    }

    /// A pending read that fails, long before the alert's time or right after it, doesn't make the
    /// scheduler forget what an earlier one confirmed.
    @Test func aFailedReadForgetsNothing() async throws {
      let app = App(Center.offTheList.timing())
      app.center.configure(failAdds: [], ignoreAdds: [], dropAdds: [], failReads: [3, 4])
      let installed = try await app.apply([Self.asr, Self.maghrib])
      #expect(installed.confirmed == [Self.asr, Self.maghrib].map(\.occurrenceID))
      try await app.deliver([])
      app.clock.set(Self.time + 0.15)
      let report = try await app.deliver([Self.asr])
      #expect(report.skipped == [Self.asr.occurrenceID])
      #expect(app.banners(for: Self.asr) == 1)
    }
  }
#endif
