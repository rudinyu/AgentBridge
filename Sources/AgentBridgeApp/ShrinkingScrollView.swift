import SwiftUI

/// As tall as its content while there is room, and scrolls when there is not. A
/// plain `ScrollView` takes all the height it is offered, and content that does not
/// scroll pushes its neighbours out of the window.
struct ShrinkingScrollView<Content: View>: View {
    /// It does not get lower than this, unless the content itself is.
    let minHeight: CGFloat
    /// The part of the height it is offered that it takes at most.
    var maxShare: CGFloat = 1
    @ViewBuilder let content: Content

    var body: some View {
        UpToContentHeight(minHeight: minHeight, maxShare: maxShare) {
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
                .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Asks the scroll view for its content's height during layout, so no measured
/// height arrives one frame late.
private struct UpToContentHeight: Layout {
    let minHeight: CGFloat
    let maxShare: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let scrollView = subviews.first else { return .zero }
        let content = scrollView.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let height = min(content.height, max(minHeight, proposal.height.map { $0 * maxShare } ?? content.height))
        return CGSize(width: proposal.width ?? content.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
