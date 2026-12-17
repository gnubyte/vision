import SwiftUI
import VisionHarnessCore

// MARK: - Settings ▸ Themes

/// Every colour theme as a small picture of the app in it, grouped from calm to unhinged. A click switches to it.
struct ThemeSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    private let columns = [GridItem(.adaptive(minimum: 230, maximum: 280), spacing: 16, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                ForEach(AppTheme.Wildness.allCases, id: \.self) { level in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(level.label).font(.title3.weight(.semibold))
                            WildnessMeter(level: level)
                            Text(level.blurb).font(.callout).foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                            ForEach(ThemeCatalog.themes(level)) { theme in
                                ThemeCard(theme: theme, dark: theme.isDark(systemIsDark: scheme == .dark),
                                          selected: theme.id == model.config.themeID) {
                                    model.config.themeID = theme.id
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var header: some View {
        let current = ThemeCatalog.theme(model.config.themeID)
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Color Theme").font(.title2.weight(.semibold))
                Text("Now: \(current.name). Fifteen themes, from calm to unhinged. Press ⌃⌘T anywhere to flip through them with the arrow keys, like VS Code's theme picker.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if current.id != ThemeCatalog.defaultID {
                Button("Reset to Vision") { model.config.themeID = ThemeCatalog.defaultID }
            }
        }
    }
}

/// One to five flames: how wild a theme gets.
struct WildnessMeter: View {
    let level: AppTheme.Wildness

    var body: some View {
        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { i in
                Image(systemName: i <= level.rawValue ? "flame.fill" : "flame")
                    .font(.system(size: 10))
                    .foregroundStyle(i <= level.rawValue ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.quaternary))
            }
        }
        .help("\(level.label): \(level.rawValue) of 5")
        .accessibilityLabel("\(level.label), wildness \(level.rawValue) of 5")
    }
}

/// A theme as the Themes tab shows it: the picture, its name in its own typeface, a line about it.
private struct ThemeCard: View {
    let theme: AppTheme
    let dark: Bool
    let selected: Bool
    let choose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 8) {
                ThemePreview(theme: theme, dark: dark)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(selected ? Theme.color(theme.accent.value(dark: dark)) : Theme.hairline,
                                          lineWidth: selected ? 2.5 : 1)
                    )
                    .shadow(color: .black.opacity(hovering ? 0.22 : 0.08), radius: hovering ? 8 : 3, y: 2)
                HStack(spacing: 6) {
                    Text(theme.name)
                        .font(.system(size: 13, weight: .semibold, design: theme.typeface.design))
                    if selected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                    }
                    Spacer(minLength: 0)
                    Text(theme.appearance == .system ? "Light & dark" : theme.appearance == .dark ? "Dark" : "Light")
                        .font(Theme.captionFont)
                        .foregroundStyle(.tertiary)
                }
                Text(theme.blurb)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A small picture of the app in a theme: the sidebar, a message of yours, a reply, a tool line and the composer —
/// drawn from the theme's own colours, so every card shows its theme whatever theme the app is in.
struct ThemePreview: View {
    let theme: AppTheme
    let dark: Bool
    var height: CGFloat = 118

    var body: some View {
        let text = theme.text.map { color($0) } ?? (dark ? Color.white.opacity(0.9) : Color.black.opacity(0.85))
        let design = theme.typeface.design
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 3).fill(color(theme.accent)).frame(height: 11)
                    .overlay(Capsule().fill(color(theme.onAccent).opacity(0.85)).frame(width: 22, height: 3))
                ForEach(0..<5, id: \.self) { i in
                    Capsule()
                        .fill(i == 1 ? color(theme.accent).opacity(0.55) : text.opacity(0.22))
                        .frame(width: [40, 32, 46, 28, 36][i], height: 4)
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .frame(width: 64)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(theme.sidebar.map { color($0) } ?? (dark ? Color(white: 0.17) : Color(white: 0.92)))

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer(minLength: 0)
                    Text("Fix the build?")
                        .font(.system(size: 8.5, design: design))
                        .foregroundStyle(text)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(color(theme.userBubble), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                Text("Found it — the cache key ignores the locale.")
                    .font(.system(size: 8.5, design: design))
                    .foregroundStyle(text)
                    .lineLimit(1)
                Text("Ran 2 commands, edited a file ›")
                    .font(.system(size: 7.5, design: design))
                    .foregroundStyle(text.opacity(0.5))
                Capsule().fill(text.opacity(0.18)).frame(width: 90, height: 4)
                Spacer(minLength: 0)
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color(theme.raised))
                    .frame(height: 20)
                    .overlay(alignment: .trailing) {
                        Circle().fill(color(theme.accent)).frame(width: 13, height: 13)
                            .overlay(Image(systemName: "arrow.up").font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(color(theme.onAccent)))
                            .padding(.trailing, 4)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(text.opacity(0.08), lineWidth: 1))
            }
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(color(theme.canvas))
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityHidden(true)
    }

    private func color(_ swatch: AppTheme.Swatch) -> Color {
        Theme.color(swatch.value(dark: dark))
    }
}

// MARK: - The quick picker (⌃⌘T)

/// VS Code's "Preferences: Color Theme": type to filter, the arrow keys preview each theme on the window behind,
/// Return keeps it, Escape goes back to the one you had.
struct ThemeQuickPick: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var highlighted: String?
    @FocusState private var fieldFocused: Bool

    private var results: [AppTheme] { ThemeCatalog.search(query) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "paintpalette").foregroundStyle(.secondary)
                TextField("Select Color Theme (Up/Down Keys to Preview)", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($fieldFocused)
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.return) { commit(); return .handled }
                    .onKeyPress(.escape) { cancel(); return .handled }
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(AppTheme.Wildness.allCases, id: \.self) { level in
                            let themes = results.filter { $0.wildness == level }
                            if !themes.isEmpty {
                                HStack(spacing: 6) {
                                    Text(level.label.uppercased())
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    WildnessMeter(level: level)
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                                .padding(.bottom, 4)
                                ForEach(themes) { theme in
                                    row(theme).id(theme.id)
                                }
                            }
                        }
                        if results.isEmpty {
                            Text("No theme matches “\(query)”")
                                .foregroundStyle(.secondary)
                                .padding(16)
                        }
                    }
                    .padding(.bottom, 8)
                }
                .onChange(of: highlighted) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .frame(height: 400)
            Divider()
            HStack {
                Text("↑↓ preview · ↩ keep · esc cancel")
                Spacer()
                Button("Cancel") { cancel() }
                Button("Keep") { commit() }.keyboardShortcut(.defaultAction)
            }
            .font(Theme.metaFont)
            .foregroundStyle(.secondary)
            .padding(10)
        }
        .frame(width: 540)
        .onAppear {
            highlighted = model.config.themeID
            fieldFocused = true
        }
        .onChange(of: query) { _, _ in
            // The first match is the one Return keeps, and it shows at once.
            if let first = results.first, !results.contains(where: { $0.id == highlighted }) { preview(first.id) }
        }
        .onExitCommand { cancel() }
    }

    private func row(_ theme: AppTheme) -> some View {
        let isHighlighted = theme.id == highlighted
        let dark = theme.isDark(systemIsDark: scheme == .dark)
        return HStack(spacing: 10) {
            // Its canvas, accent and text, as three dots.
            HStack(spacing: 3) {
                ForEach([theme.canvas, theme.accent, theme.text ?? theme.raised], id: \.self) { swatch in
                    Circle()
                        .fill(Theme.color(swatch.value(dark: dark)))
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                        .frame(width: 11, height: 11)
                }
            }
            Text(theme.name)
                .font(.system(size: 13, weight: .medium, design: theme.typeface.design))
            Text(theme.blurb)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if theme.id == model.config.themeID {
                Text("current").font(Theme.captionFont).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isHighlighted ? Theme.accent.opacity(0.18) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            preview(theme.id)
            commit()
        }
    }

    private func move(_ step: Int) {
        let list = results
        guard !list.isEmpty else { return }
        let index = list.firstIndex { $0.id == highlighted } ?? (step > 0 ? -1 : list.count)
        preview(list[(index + step + list.count) % list.count].id)
    }

    private func preview(_ id: String) {
        highlighted = id
        model.previewThemeID = id == model.config.themeID ? nil : id
    }

    private func commit() {
        if let id = highlighted, ThemeCatalog.all.contains(where: { $0.id == id }) {
            model.config.themeID = id
        }
        model.previewThemeID = nil
        dismiss()
    }

    private func cancel() {
        model.previewThemeID = nil
        dismiss()
    }
}
