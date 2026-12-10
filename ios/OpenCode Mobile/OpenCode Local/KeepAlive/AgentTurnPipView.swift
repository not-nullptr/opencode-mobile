import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

/// Hosts the Picture in Picture layer at 1 × 1, out of sight, so a window can float.
///
/// Picture in Picture only floats a layer that is in the view hierarchy and on screen: a
/// layer in a hidden view, in a zero-alpha view or in a view that left the hierarchy has no
/// window to float from. The view is one point square, takes no touches and carries no
/// accessibility element, so it is invisible and untouchable without being absent — and its
/// size is fixed here rather than left to the call site.
struct AgentTurnPipView: View {
    /// The controller whose layer this hosts.
    let controller: AgentTurnPipController

    var body: some View {
        LayerHost(controller: controller)
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// The UIKit side: the layer has to live in a `UIView`'s layer tree, and take its frame
    /// from that view's bounds.
    private struct LayerHost: UIViewRepresentable {
        let controller: AgentTurnPipController

        func makeUIView(context: Context) -> LayerHostView {
            let view = LayerHostView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            view.host(controller.makeLayer())
            return view
        }

        func updateUIView(_ view: LayerHostView, context: Context) {
            view.host(controller.makeLayer())
        }
    }

    /// A view whose bounds the layer follows. Picture in Picture takes the window's shape
    /// from the layer and its frames, not from this view.
    private final class LayerHostView: UIView {
        private var hosted: AVSampleBufferDisplayLayer?

        func host(_ layer: AVSampleBufferDisplayLayer) {
            guard hosted !== layer else { return }
            hosted?.removeFromSuperlayer()
            self.layer.addSublayer(layer)
            hosted = layer
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // The layer takes the view's bounds in one step: an implicit animation would
            // fade a frame the window is waiting for.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }
}

/// Puts the Picture in Picture layer in a screen's hierarchy, out of sight.
struct AgentTurnPipModifier: ViewModifier {
    /// The controller whose layer this hosts.
    let controller: AgentTurnPipController

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            AgentTurnPipView(controller: controller)
        }
    }
}

extension View {
    /// Hosts `controller`'s Picture in Picture layer in this view's hierarchy, at 1 × 1 and
    /// out of sight.
    ///
    /// Hosting only keeps the layer somewhere Picture in Picture can float it; arming the
    /// window stays with the controller, because the keep-alive it belongs to must stay off
    /// until the person turns it on. Call it on the screen that is up while the agent works:
    /// the screen the person leaves when they switch apps.
    func agentTurnPictureInPicture(_ controller: AgentTurnPipController) -> some View {
        modifier(AgentTurnPipModifier(controller: controller))
    }
}
