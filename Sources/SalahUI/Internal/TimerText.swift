#if canImport(SwiftUI)
  import SwiftUI

  /// A countdown's or a count-up's text, as every view of SalahUI's own shows it.
  ///
  /// In a widget, where the system keeps live text running without the app, that text has no
  /// ideal width. `ViewThatFits` never picks a view that contains it, and a fixed size, on the
  /// text or on a view around it, makes the system draw nothing at all of the widget. Nothing
  /// logs an error, and apps, previews, the widget's placeholder and rendered images lay the same
  /// text out as any other, so only a real widget shows it. This view gives the text the ideal
  /// width of the widest text it will show.
  struct TimerText: View {
    /// The timer, or the time at a fixed moment.
    let text: Text
    /// Static text as wide as the widest a live timer shows, on as many lines as it takes; `nil`
    /// for a static `text`.
    let room: Text?
    /// Whether the text goes to the end of its room.
    private var isTrailing = false

    init(text: Text, room: Text?) {
      self.text = text
      self.room = room
    }

    /// The timer with its text at the end of its room, so that it stays beside what follows when
    /// it gets shorter. Otherwise `multilineTextAlignment(_:)` decides.
    func trailing() -> TimerText {
      var timer = self
      timer.isTrailing = true
      return timer
    }

    var body: some View {
      if let room {
        FiniteIdealWidth {
          if isTrailing {
            // Text that knows its width fits it exactly and needs no aligning, which would move
            // it by a fraction of a pixel. In a widget it never fits, and the second one shows.
            ViewThatFits(in: .horizontal) {
              text
              text.multilineTextAlignment(.trailing)
            }
          } else {
            text
          }
          // A live timer takes the width of monospaced digits, whatever digits it's drawn with.
          room.monospacedDigit().lineLimit(nil).hidden()
        }
      } else {
        text
      }
    }
  }

  /// Lays out its first view as if it were alone, except that it takes the ideal width of its
  /// second view where it has none of its own.
  nonisolated struct FiniteIdealWidth: Layout {
    /// What to offer the first view for the container's `proposal`.
    private func offer(_ proposal: ProposedViewSize, to subviews: Subviews) -> ProposedViewSize {
      guard proposal.width == nil else { return proposal }
      // Live text asks for infinity in a widget. Elsewhere only a count-up of ten hours or more
      // is wider than its room, by a digit or two.
      let room = subviews[1].sizeThatFits(.unspecified).width
      guard subviews[0].sizeThatFits(proposal).width > 10 * room else { return proposal }
      return ProposedViewSize(width: room, height: proposal.height)
    }

    func sizeThatFits(
      proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGSize {
      subviews[0].sizeThatFits(offer(proposal, to: subviews))
    }

    func placeSubviews(
      in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
      subviews[0].place(at: bounds.origin, proposal: offer(proposal, to: subviews))
      subviews[1].place(at: bounds.origin, proposal: .unspecified)
    }

    /// The first view's baselines, not those of the second one's lines.
    func explicitAlignment(
      of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
      subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
      subviews[0].dimensions(in: offer(proposal, to: subviews))[explicit: guide]
    }
  }
#endif
