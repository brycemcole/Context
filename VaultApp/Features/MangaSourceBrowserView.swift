import SwiftUI

/// The "add a manga source / browse sources" entry point, mirroring Aidoku's
/// Browse screen. Lists the installed sources and lets the user open one to
/// browse its listings, search, and pull chapters into the vault.
struct MangaSourceBrowserView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    @State private var sources: [MangaSource] = MangaSourceRegistry.enabledSources()
    @State private var showAddByLink = false
    @State private var linkText = ""
    @State private var linkError: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Sources") {
                    ForEach(sources) { source in
                        NavigationLink {
                            if MangaSourceRegistry.adapter(for: source) != nil {
                                MangaSourceDetailView(model: model, source: source)
                            } else {
                                InAppSafariView(url: source.url)
                                    .ignoresSafeArea()
                                    .navigationTitle(source.name)
                                    .navigationBarTitleDisplayMode(.inline)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: source.iconSystemName)
                                    .font(.title3)
                                    .foregroundStyle(.tint)
                                    .frame(width: 34, height: 34)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(source.name).font(.headline)
                                    Text(MangaSourceRegistry.adapter(for: source) == nil
                                         ? "Search and read on website"
                                         : "Browse listings, search, and add to library")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            MangaSourceRegistry.removeSource(sources[index])
                        }
                        sources = MangaSourceRegistry.enabledSources()
                    }
                }
                Section {
                    Button {
                        showAddByLink = true
                    } label: {
                        Label("Add Source by Link", systemImage: "link.badge.plus")
                    }
                }
            }
            .navigationTitle("Browse Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showAddByLink) {
                addByLinkSheet
            }
        }
    }

    private var addByLinkSheet: some View {
        NavigationStack {
            Form {
                Section("Source Link") {
                    TextField("https://…", text: $linkText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    Button("Add Source") {
                        guard MangaSourceRegistry.addSource(fromLink: linkText) != nil else {
                            linkError = "Enter a full http:// or https:// link to a manga site."
                            return
                        }
                        sources = MangaSourceRegistry.enabledSources()
                        linkError = nil
                        linkText = ""
                        showAddByLink = false
                    }
                    .disabled(linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    if let linkError {
                        Text(linkError).foregroundStyle(.red)
                    } else {
                        Text("Paste a manga site URL. Recognized sources load their live adapter; unsupported hosts are stored as a custom source.")
                    }
                }
            }
            .navigationTitle("Add Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { showAddByLink = false }
                }
            }
        }
    }
}
