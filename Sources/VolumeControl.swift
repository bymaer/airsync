import SwiftUI
import AppKit

// NSSlider tracks its own thumb even while the menu refreshes device state.
struct VolumeControl: NSViewRepresentable {
    let value: Double
    let label: String
    let change: (Double) -> Void
    let editing: (Bool) -> Void

    final class Control: NSSlider {
        var owner: VolumeControl?
        var trackingMouse = false
        override func mouseDown(with event: NSEvent) {
            trackingMouse = true
            owner?.editing(true)
            super.mouseDown(with:event)
            trackingMouse = false
            owner?.editing(false)
        }
        @objc func changed() {
            owner?.change(doubleValue)
            if !trackingMouse { owner?.editing(false) }
        }
    }
    func makeNSView(context: Context) -> Control {
        let c = Control()
        c.minValue = 0; c.maxValue = 1
        c.isContinuous = true
        c.target = c; c.action = #selector(Control.changed)
        c.setContentHuggingPriority(.defaultLow, for:.horizontal)
        return c
    }
    func updateNSView(_ c: Control, context: Context) {
        c.owner = self
        c.isEnabled = context.environment.isEnabled
        c.setAccessibilityLabel(label)
        if !c.trackingMouse { c.doubleValue = value }
    }
}
