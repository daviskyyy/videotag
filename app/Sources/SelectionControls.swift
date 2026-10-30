import SwiftUI
import AppKit

struct SelectAllCheckbox: NSViewRepresentable {
    let state: NSControl.StateValue
    let enabled: Bool
    let change: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "全选", target: context.coordinator, action: #selector(Coordinator.changed))
        button.allowsMixedState = true; button.controlSize = .small; button.font = .systemFont(ofSize: 12)
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.parent = self; context.coordinator.displayedState = state; button.state = state; button.isEnabled = enabled
    }
    final class Coordinator: NSObject {
        var parent: SelectAllCheckbox
        var displayedState: NSControl.StateValue
        init(_ parent: SelectAllCheckbox) { self.parent = parent; displayedState = parent.state }
        @objc func changed(_ sender: NSButton) {
            let select = displayedState != .on
            displayedState = select ? .on : .off
            sender.state = displayedState
            parent.change(select)
        }
    }
}
