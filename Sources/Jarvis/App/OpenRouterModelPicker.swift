import SwiftUI

struct OpenRouterModelPicker: View {
    @Binding var selection: String
    @State private var models: [OpenRouterCatalog.Model] = []
    @State private var query = ""
    @State private var refreshID = 0
    @State private var loading = true
    @State private var failed = false
    @FocusState private var searching: Bool

    private var results: [OpenRouterCatalog.Model] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return models.filter { $0.matches(term) }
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
                    .accessibilityLabel("Refresh OpenRouter models")
                    .help("Refresh OpenRouter models")
                }
            }

            if failed {
                Text("Couldn’t refresh OpenRouter models. Your selection is saved.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !loading && !models.contains(where: { $0.id == selection }) {
                Text("This model is no longer listed. Choose another model.")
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
                        .onChange(of: query) { _, value in
                            if value.isEmpty {
                                proxy.scrollTo(selection, anchor: .center)
                            } else if let first = results.first {
                                proxy.scrollTo(first.id, anchor: .top)
                            }
                        }
                    }
                }
                Text("\(models.count) models with image input and tool calling")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: refreshID) {
            loading = true
            failed = false
            do {
                let catalog = try await OpenRouterCatalog.fetch()
                guard !Task.isCancelled else { return }
                models = catalog
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            loading = false
        }
    }

    private func row(_ model: OpenRouterCatalog.Model) -> some View {
        let selected = model.id == selection
        return Button {
            select(model)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name).font(.system(size: 12, weight: .medium))
                    Text(model.id).font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 41)
            .background(selected ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func select(_ model: OpenRouterCatalog.Model) {
        selection = model.id
        searching = false
        query = ""
    }
}
