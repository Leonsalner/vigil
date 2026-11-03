import SwiftUI

/// The badge picker's More… sheet: search, a category sidebar and a grid of every SF Symbol that
/// is legible at the 7 pt badge size. Each cell shows the symbol as the menu bar draws it, beside
/// a zoomed copy.
struct SymbolPickerSheet: View {
    let current: String?
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: SymbolCatalog?
    @State private var category: String?
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Search symbols", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search symbols")
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            HStack(spacing: 0) {
                sidebar.frame(width: 170)
                Divider()
                content
            }
        }
        .frame(width: 600, height: 440)
        .task { catalog = await SymbolCatalog.shared() }
    }

    private var sidebar: some View {
        List(selection: $category) {
            Label("All", systemImage: "square.grid.2x2").tag(String?.none)
            ForEach(catalog?.categories ?? []) { item in
                Label(item.title, systemImage: item.icon).tag(String?.some(item.id))
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder private var content: some View {
        if let catalog {
            let names = catalog.names(in: category, matching: query)
            if names.isEmpty {
                Text("No symbols match").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 6)], spacing: 6) {
                        ForEach(names, id: \.self) { name in
                            SymbolCell(name: name, selected: name == current) {
                                onPick(name)
                                dismiss()
                            }
                        }
                    }
                    .padding(12)
                }
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct SymbolCell: View {
    let name: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                // As the menu bar draws it: 6 pt bold in a 7 pt box (MenuBarImageRenderer).
                Image(systemName: name)
                    .font(.system(size: 6, weight: .bold))
                    .frame(width: 7, height: 7)
                Image(systemName: name)
                    .font(.system(size: 22))
                    .frame(width: 30, height: 30)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
    }
}

extension View {
    /// Presents the symbol picker sheet; choosing a symbol calls `onPick`.
    func symbolPickerSheet(isPresented: Binding<Bool>, current: String?, onPick: @escaping (String) -> Void) -> some View {
        sheet(isPresented: isPresented) { SymbolPickerSheet(current: current, onPick: onPick) }
    }
}
