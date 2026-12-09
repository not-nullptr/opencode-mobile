import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

/// Hosts the Picture in Picture layer at 1 × 1, out of sight, so a window can float.
///
/// Picture in Picture only floats a layer that is in the view hierarchy and on screen: a
/// layer in a hidden view, in a zero-alpha view or in a view that left the hierarchy has
/// no window to float from. Keeping the view at one point makes it invisible without
/// making it absent, and it takes no touches, so it can never steal one from the screen
/// it sits in.
struct AgentTurnPipView: UIViewRepresentable {
    /// The controller whose layer this hosts.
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

    /// A view whose bounds the layer follows. The layer draws into its own frame, and
    /// Picture in Picture takes the aspect it is given from the layer, not from this view.
    final class LayerHostView: UIView {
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
            // No implicit animation: resizing the window's layer must not fade a frame.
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
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// Hosts `controller`'s Picture in Picture layer in this view's hierarchy, at 1 × 1 and
    /// out of sight.
    ///
    /// Hosting only keeps the layer somewhere Picture in Picture can float it; arming the
    /// window stays with the controller, because the keep-alive it belongs to must stay off
    /// until the person turns it on. Call this on the screen that is up while the agent
    /// works — the screen the person leaves when they switch apps.
    func agentTurnPictureInPicture(_ controller: AgentTurnPipController) -> some View {
        modifier(AgentTurnPipModifier(controller: controller))
    }
}
