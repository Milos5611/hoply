import SwiftUI

extension View {
    func cappedWidth(_ maxWidth: CGFloat = .infinity) -> some View {
        WidthCap(maxWidth: maxWidth) { self }
    }
}

// Not `.frame(maxWidth:)`, which stretches a short menu to the maximum.
private struct WidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified)
        let width = min(ideal.width, maxWidth, proposal.width ?? ideal.width)
        return child.sizeThatFits(ProposedViewSize(width: width, height: ideal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
