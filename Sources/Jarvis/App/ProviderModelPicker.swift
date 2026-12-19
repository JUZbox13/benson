import SwiftUI

/// Searchable model list for providers that expose a model catalog (ChatGPT plan, Gemini).
/// Mirrors `OpenRouterModelPicker`, with the catalog fetch injected.
struct ProviderModelPicker: View {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
    }

    let providerName: String
    @Binding var selection: String
    let fetch: @Sendable () async throws -> [Entry]

    @State private var models: [Entry] = []
    @State private var query = ""
    @State private var refreshID = 0
    @State private var loading = true
    @State private var failed = false
    @FocusState private var searching: Bool

    private var results: [Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return models }
        return models.filter { $0.name.localizedCaseInsensitiveContains(term) || $0.id.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Model").fontWeight(.medium)
                Text(selection)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(selection)
                Spacer(minLength: 4)
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        refreshID += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh \(providerName) models")
                    .help("Refresh \(providerName) models")
                }
            }

            if failed {
                Text("Couldn’t load \(providerName) models. Your selection is saved.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !loading && !models.isEmpty && !models.contains(where: { $0.id == selection }) {
                Text("This model isn’t listed for your account. Choose another model.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !models.isEmpty {
                TextField("Search by name or model ID", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .onSubmit {
                        if let model = results.first { select(model) }
                    }

                if results.isEmpty {
                    Text("No matching models").font(.callout).foregroundStyle(.secondary)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(results) { model in
                                    row(model)
                                }
                            }
                        }
                        .frame(height: 128)
                        .onAppear { proxy.scrollTo(selection, anchor: .center) }
                    }
                }
            }
        }
        .task(id: refreshID) {
            loading = true
            failed = false
            do {
                let catalog = try await fetch()
                guard !Task.isCancelled else { return }
                models = catalog
                if !catalog.contains(where: { $0.id == selection }), let first = catalog.first {
                    selection = first.id
                }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            loading = false
        }
    }

    private func row(_ model: Entry) -> some View {
        let selected = model.id == selection
        return Button {
            select(model)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name).font(.system(size: 12, weight: .medium))
                    if model.name != model.id {
                        Text(model.id).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 36)
            .background(selected ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func select(_ model: Entry) {
        selection = model.id
        searching = false
        query = ""
    }
}
