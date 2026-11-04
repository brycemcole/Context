import SwiftUI
import UIKit

struct AppIconPickerView: View {
    private struct Option: Identifiable {
        let id: String
        let name: String?
        let title: String
    }

    private let options: [Option] = [
        Option(id: "Default", name: nil, title: "Default"),
        Option(id: "OrchidSoft", name: "OrchidSoft", title: "Orchid"),
        Option(id: "OrchidSoftSparse", name: "OrchidSoftSparse", title: "Orchid Sparse"),
        Option(id: "OrchidInk", name: "OrchidInk", title: "Orchid Ink"),
        Option(id: "OrchidInkSparse", name: "OrchidInkSparse", title: "Orchid Ink Sparse"),
        Option(id: "VandaPurple", name: "VandaPurple", title: "Vanda"),
        Option(id: "VandaCluster", name: "VandaCluster", title: "Vanda Cluster"),
        Option(id: "Blossom", name: "Blossom", title: "Blossom"),
        Option(id: "Sakura", name: "Sakura", title: "Sakura"),
        Option(id: "Pinwheel", name: "Pinwheel", title: "Pinwheel"),
        Option(id: "Bloom", name: "Bloom", title: "Bloom"),
        Option(id: "HalftonePurple", name: "HalftonePurple", title: "Purple"),
        Option(id: "HalftoneOcean", name: "HalftoneOcean", title: "Ocean"),
        Option(id: "HalftoneSunset", name: "HalftoneSunset", title: "Sunset"),
        Option(id: "HalftoneMint", name: "HalftoneMint", title: "Mint"),
        Option(id: "HalftoneGraphite", name: "HalftoneGraphite", title: "Graphite"),
        Option(id: "HalftoneRose", name: "HalftoneRose", title: "Rose")
    ]

    @State private var selected = UIApplication.shared.alternateIconName
    @State private var failure: String?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 20)], spacing: 24) {
                ForEach(options) { option in
                    Button { choose(option) } label: {
                        VStack(spacing: 8) {
                            Image("IconPreview\(option.id)")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 88, height: 88)
                                .overlay(alignment: .bottomTrailing) {
                                    if selected == option.name {
                                        Image(systemName: "checkmark.circle.fill")
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .tint)
                                            .font(.title3)
                                            .offset(x: 6, y: 6)
                                    }
                                }
                            Text(option.title)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == option.name ? .isSelected : [])
                }
            }
            .padding(24)
        }
        .navigationTitle("App Icon")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn’t change icon", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func choose(_ option: Option) {
        guard selected != option.name else { return }
        UIApplication.shared.setAlternateIconName(option.name) { error in
            DispatchQueue.main.async {
                if let error {
                    failure = error.localizedDescription
                } else {
                    withAnimation(.spring(duration: 0.3, bounce: 0.2)) { selected = option.name }
                }
            }
        }
    }
}
