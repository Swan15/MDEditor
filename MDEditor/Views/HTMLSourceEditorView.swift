import SwiftUI

/// Source editor for a rendered HTML block, shown in a popover.
/// Thin UI: `HTMLBlocks.replaceSource` does the edit.
struct HTMLSourceEditorView: View {
    @State private var source: String

    let onApply: (String) -> Void
    let onCancel: () -> Void

    init(source: String, onApply: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        _source = State(initialValue: source)
        self.onApply = onApply
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("HTML")
                .font(.headline)
            TextEditor(text: $source)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 140)
                .border(Color.secondary.opacity(0.3))
            HStack {
                Text("Clear it to remove the block.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { onApply(source) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 460)
    }
}
