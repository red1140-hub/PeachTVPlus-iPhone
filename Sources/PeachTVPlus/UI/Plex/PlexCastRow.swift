import SwiftUI

extension Array where Element == PlexPerson {
    /// Un même acteur peut apparaître plusieurs fois (rôles multiples) → une seule pastille (par `tagKey`).
    var uniqueByTagKey: [PlexPerson] {
        var seen = Set<String>()
        return filter { seen.insert($0.tagKey).inserted }
    }
}

/// Rangée « Distribution » partagée par les fiches film et série. Chaque visage ouvre `destination`
/// (la fiche acteur). Textes serveur en `Text(verbatim:)` (données hostiles, jamais interprétées).
struct PlexCastRow<Destination: View>: View {
    let people: [PlexPerson]
    let photoURL: (PlexPerson) -> URL?
    let destination: (PlexPerson) -> Destination

    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 72

    init(people: [PlexPerson], photoURL: @escaping (PlexPerson) -> URL?,
         @ViewBuilder destination: @escaping (PlexPerson) -> Destination) {
        self.people = people
        self.photoURL = photoURL
        self.destination = destination
    }

    var body: some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Distribution").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(people) { person in
                            NavigationLink {
                                destination(person)
                            } label: {
                                cell(person)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func cell(_ person: PlexPerson) -> some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(Color(white: 0.12))
                if let url = photoURL(person) {
                    PlexAsyncImage(url: url) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        } else {
                            ProgressView()
                        }
                    }
                } else {
                    Image(systemName: "person.fill").foregroundStyle(Theme.accent)
                }
            }
            .frame(width: avatarSize, height: avatarSize)
            .clipShape(Circle())
            Text(verbatim: person.tag).font(.caption).lineLimit(2).multilineTextAlignment(.center)
            if let role = person.role, !role.isEmpty {
                Text(verbatim: role).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
        }
        .frame(width: avatarSize + 24)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Affiche les titres de cet acteur"))
    }
}
