import SwiftUI

/// Mirrors `src/routes/Library.tsx`'s phone layout: a searchable list,
/// tap a card to edit it, swipe to delete.
struct LibraryView: View {
    @EnvironmentObject private var auth: AuthStore
    @StateObject private var store = CardsStore()
    @State private var search = ""
    @State private var openCard: Flashcard?
    @State private var adding = false

    private var filtered: [Flashcard] {
        let trimmed = search.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return store.cards }
        return store.cards.filter { CardStats.matches(CardStats.searchText(for: $0), query: trimmed) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !store.loaded {
                    ProgressView()
                } else if store.cards.isEmpty {
                    ContentUnavailableView(
                        "No cards yet",
                        systemImage: "rectangle.stack",
                        description: Text("Capture something, or add a card by hand.")
                    )
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    List(filtered) { card in
                        Button {
                            openCard = card
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(card.front).font(.body).foregroundStyle(.primary)
                                Text(card.back).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                Text(CardStats.line(for: card, now: store.at))
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                guard let uid = auth.user?.uid else { return }
                                CardsRepository.delete(uid: uid, card: card)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Library")
            .searchable(text: $search, prompt: store.cards.isEmpty ? "Search" : "Search \(store.cards.count) cards")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
            }
            .onAppear {
                if let uid = auth.user?.uid { store.start(uid: uid) }
            }
            .sheet(item: $openCard) { card in
                CardDetailView(card: card, uid: auth.user?.uid ?? "", now: store.at) { openCard = nil }
            }
            .sheet(isPresented: $adding) {
                AddCardView(uid: auth.user?.uid ?? "") { adding = false }
            }
        }
    }
}
