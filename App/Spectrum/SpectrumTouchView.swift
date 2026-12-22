import SDRCore
import SwiftUI

/// Nimmt Berührungen, Trackpad und Mausrad über dem Spektrum entgegen.
///
/// - Tippen: abstimmen
/// - Ziehen: Kanal, Kanalkante oder Ausschnitt; an der Skala senkrecht die Aufteilung
/// - Kneifen: vergrößern
/// - Scrollen: waagerecht verschieben, senkrecht in Schritten abstimmen
struct SpectrumTouchView: UIViewRepresentable {

    let model: ReceiverModel

    func makeUIView(context: Context) -> TouchView { TouchView(model: model) }
    func updateUIView(_ view: TouchView, context: Context) {}

    final class TouchView: UIView {

        private enum Drag { case tuning, split }

        private let model: ReceiverModel
        private var active: Drag?
        private var lastScroll = CGPoint.zero
        private var scrollRest = 0.0

        init(model: ReceiverModel) {
            self.model = model
            super.init(frame: .zero)
            isAccessibilityElement = true
            accessibilityIdentifier = "spektrum"
            accessibilityLabel = "Spektrum und Wasserfall"
            accessibilityHint = "Tippen stimmt ab, Ziehen verschiebt, Kneifen vergrößert."
            accessibilityTraits = [.adjustable, .allowsDirectInteraction]

            let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
            drag.maximumNumberOfTouches = 1
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
            scroll.allowedScrollTypesMask = .all
            scroll.allowedTouchTypes = []
            addGestureRecognizer(drag)
            addGestureRecognizer(scroll)
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        }

        required init?(coder: NSCoder) { fatalError("wird nicht aus einer Nib geladen") }

        override func accessibilityIncrement() { model.stepFrequency(by: 1) }
        override func accessibilityDecrement() { model.stepFrequency(by: -1) }
        override var accessibilityValue: String? {
            get { FrequencyFormat.short(Double(model.tuning.frequency)) }
            set {}
        }

        private var width: Double { bounds.width }

        private func frequency(at x: Double) -> Double {
            model.tuning.view.frequency(at: x, width: max(width, 1))
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            model.tune(near: frequency(at: gesture.location(in: self).x))
        }

        @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
            let point = gesture.location(in: self), moved = gesture.translation(in: self)
            switch gesture.state {
            case .began:
                let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
                let layout = SpectrumLayout(height: bounds.height, share: model.display.spectrumShare)
                let onAxis = start.y > layout.curveHeight - 10 && start.y < layout.waterfallTop + 10
                if onAxis && abs(moved.y) > abs(moved.x) {
                    active = .split
                } else {
                    active = .tuning
                    model.beginDrag(at: start.x, width: width, reach: 18)
                    model.drag(to: point.x, width: width)
                }
            case .changed:
                switch active {
                case .split:
                    let height = max(bounds.height - SpectrumLayout.axisHeight, 1)
                    model.display.spectrumShare = min(max((point.y - SpectrumLayout.axisHeight / 2) / height, 0.12), 0.88)
                case .tuning:
                    model.drag(to: point.x, width: width)
                case nil:
                    break
                }
            default:
                active = nil
                model.endDrag()
            }
        }

        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .began || gesture.state == .changed else { return }
            model.zoom(by: gesture.scale, around: frequency(at: gesture.location(in: self).x))
            gesture.scale = 1
        }

        @objc private func scrolled(_ gesture: UIPanGestureRecognizer) {
            let total = gesture.translation(in: self)
            if gesture.state == .began {
                lastScroll = .zero
                scrollRest = 0
            }
            let dx = total.x - lastScroll.x, dy = total.y - lastScroll.y
            lastScroll = total
            if abs(dx) > abs(dy) {
                model.pan(by: -dx / max(width, 1) * model.tuning.view.span)
            } else {
                scrollRest += dy / 12
                let steps = Int(scrollRest)
                if steps != 0 {
                    scrollRest -= Double(steps)
                    model.stepFrequency(by: steps)
                }
            }
        }
    }
}
