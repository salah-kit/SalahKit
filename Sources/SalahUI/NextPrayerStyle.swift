#if canImport(SwiftUI)
  import SalahCore
  import SwiftUI

  /// The look of a ``NextPrayerView``: a card, a widget's main content or a watch complication.
  ///
  /// The configuration's text is `nil` wherever the state doesn't know the selected focus, such as
  /// after the last published day of a timetable. A style must keep that uncertainty visible:
  /// show a placeholder or your own wording, never a time or a countdown of its own.
  ///
  /// ```swift
  /// struct CircularStyle: NextPrayerStyle {
  ///   func makeBody(configuration: Configuration) -> some View {
  ///     VStack {
  ///       configuration.abbreviation ?? Text(verbatim: "–")
  ///       configuration.countdown?.monospacedDigit().multilineTextAlignment(.center)
  ///     }
  ///   }
  /// }
  ///
  /// NextPrayerView(state: state, names: names, timeZone: location.timeZone)
  ///   .nextPrayerStyle(CircularStyle())
  /// ```
  ///
  /// Without a style, the view uses ``PlainNextPrayerStyle``. A style that shows the live countdown
  /// in a widget, beside other text or in a layout that depends on its width, has to give it room:
  /// see ``NextPrayerConfiguration/countdown``.
  @MainActor @preconcurrency
  public protocol NextPrayerStyle {
    /// The view for the next prayer.
    associatedtype Body: View

    /// Makes the view for the next prayer.
    @ViewBuilder func makeBody(configuration: Configuration) -> Body

    /// The state and ready-made text.
    typealias Configuration = NextPrayerConfiguration
  }

  /// What a ``NextPrayerStyle`` draws from.
  public struct NextPrayerConfiguration {
    /// The state the view shows.
    public let state: PrayerState

    /// The known event selected by the view, and whether it counts down or up; `nil` when
    /// the state does not know an event for that selection.
    public let focus: PrayerFocus?

    /// The focused event's name in the names' locale, Jumu'ah when the event declares it; `nil`
    /// when the selected focus isn't known.
    public let name: Text?

    /// The focused event's abbreviation, for compact layouts; `nil` when the selected focus isn't
    /// known. VoiceOver reads it as the full name, so a circular complication that shows "A"
    /// still says "Asr".
    public let abbreviation: Text?

    /// The focused event's time, as the environment's locale writes a short time, in the view's
    /// time zone; `nil` when the selected focus isn't known.
    public let time: Text?

    /// The countdown to the focused event, live or static as requested; `nil` for a count-up
    /// or an unknown focus. It is never made up.
    ///
    /// In a widget, a live countdown fills the width it's offered and has no width of its own.
    /// `ViewThatFits` never picks a view that contains it, and with `fixedSize()`, on the
    /// countdown or on a view around it, the whole widget stays blank. An app or a preview
    /// shows neither: see <doc:StylingRowsAndCards#Give-a-live-countdown-room-in-a-widget>.
    public let countdown: Text?

    /// The elapsed time since the focused prayer started, live or static as requested;
    /// `nil` for a countdown or an unknown focus. The text is unsigned: styles supply wording.
    /// In a widget, a live count-up needs the same room as a live ``countdown``.
    public let countUp: Text?

    /// The name of the prayer that just started, while it's inside its just-started window;
    /// otherwise `nil`.
    public let justStarted: Text?

    /// The countdown or the count-up with a width of its own in a widget too, for the plain
    /// style.
    let timer: TimerText?

    /// Creates a next prayer's configuration. The timer texts and `timer` are set together, so
    /// the plain style can't miss one that a custom style gets.
    @MainActor
    init(
      state: PrayerState, focus: PrayerFocus?, name: Text?, abbreviation: Text?, time: Text?,
      countdown: TimerText?, countUp: TimerText?, justStarted: Text?
    ) {
      self.state = state
      self.focus = focus
      self.name = name
      self.abbreviation = abbreviation
      self.time = time
      self.countdown = countdown?.text
      self.countUp = countUp?.text
      self.justStarted = justStarted
      timer = countdown ?? countUp
    }
  }

  /// The default look: the just-started prayer when there is one, then the next prayer's name,
  /// time and countdown, stacked, in the system's fonts.
  ///
  /// Where the next prayer isn't known, the name and time read as a dash and no countdown is
  /// shown. Each line stays one line and shrinks to fit a narrow space. The view reads as one
  /// element in VoiceOver.
  public struct PlainNextPrayerStyle: NextPrayerStyle {
    /// Creates the plain next-prayer style.
    public init() {}

    /// Renders the selected prayer and its countdown or elapsed time with the plain style.
    public func makeBody(configuration: Configuration) -> some View {
      // Each line stays one line and shrinks to fit, so a narrow complication never breaks a
      // time or a countdown in the middle.
      VStack(alignment: .leading, spacing: 2) {
        if let justStarted = configuration.justStarted, configuration.focus?.isCountUp != true {
          justStarted
            .font(.caption)
            .foregroundStyle(.tint)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        (configuration.name ?? Text(verbatim: "–"))
          .font(.headline)
          .lineLimit(1)
          .minimumScaleFactor(0.7)
        (configuration.time ?? Text(verbatim: "–"))
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .minimumScaleFactor(0.7)
        if let timer = configuration.timer {
          timer
            .font(.title2)
            .fontWeight(.semibold)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
        }
      }
      .accessibilityElement(children: .combine)
    }
  }

  extension NextPrayerStyle where Self == PlainNextPrayerStyle {
    /// The default next-prayer style.
    public static var plain: PlainNextPrayerStyle { PlainNextPrayerStyle() }
  }

  extension View {
    /// Sets the style of the ``NextPrayerView``s in this view.
    ///
    /// - Parameter style: The next-prayer style.
    public func nextPrayerStyle(_ style: some NextPrayerStyle) -> some View {
      environment(\.nextPrayerStyle, AnyNextPrayerStyle(style))
    }
  }

  /// A next-prayer style with its type erased, for the environment.
  struct AnyNextPrayerStyle {
    let makeBody: @MainActor (NextPrayerConfiguration) -> AnyView

    @MainActor
    init<Style: NextPrayerStyle>(_ style: Style) {
      makeBody = { AnyView(style.makeBody(configuration: $0)) }
    }
  }

  extension EnvironmentValues {
    /// The style set with `nextPrayerStyle(_:)`, or `nil` for the plain style.
    var nextPrayerStyle: AnyNextPrayerStyle? {
      get { self[NextPrayerStyleKey.self] }
      set { self[NextPrayerStyleKey.self] = newValue }
    }
  }

  private struct NextPrayerStyleKey: EnvironmentKey {
    static var defaultValue: AnyNextPrayerStyle? { nil }
  }
#endif
