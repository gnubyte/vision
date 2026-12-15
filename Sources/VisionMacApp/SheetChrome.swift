import SwiftUI

// Shared chrome for the settings pages and secondary sheets (prompt history, memory, vault, skills), so their search
// fields, headers and footers look like one tool.

/// A search field: magnifying glass, the text, a clear button while there is text, on the surface fill with the
/// standard corner.
struct SearchField: View {
    @Binding var text: String
    var prompt: String = "Search"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
    }
}

/// A sheet's header: an icon and a headline title on the left, whatever controls the sheet needs on the right.
struct SheetHeader<Trailing: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            Label(title, systemImage: icon).font(.headline)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

extension SheetHeader where Trailing == EmptyView {
    init(title: String, icon: String) {
        self.init(title: title, icon: icon) { EmptyView() }
    }
}

/// A sheet's footer: a quiet note on the left and the default-action Done on the right.
struct SheetFooter<Leading: View>: View {
    let done: () -> Void
    @ViewBuilder var leading: Leading

    var body: some View {
        HStack(spacing: 10) {
            leading
            Spacer(minLength: 8)
            Button("Done", action: done)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

extension SheetFooter where Leading == EmptyView {
    init(done: @escaping () -> Void) {
        self.init(done: done) { EmptyView() }
    }
}
