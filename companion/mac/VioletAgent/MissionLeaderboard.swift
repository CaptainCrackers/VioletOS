import SwiftUI

/// Live scores and contributor portraits, shared by every Missions layout.
struct MissionLeaderboard: View {
    @ObservedObject private var board = Leaderboard.shared
    @AppStorage("leaderboardName") private var me = ""
    @State private var everyone = false
    @State private var naming = false
    @State private var name = ""
    @FocusState private var typing: Bool
    var body: some View { leaders.onAppear { board.refresh() } }

    // MARK: leaders

    /// The top three, everyone on request, and you.
    private var leaders: some View {
        let people = board.people
        let mine = people.firstIndex { $0.name.caseInsensitiveCompare(me) == .orderedSame }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Leaderboard").accessibilityAddTraits(.isHeader).font(Violet.text(20).weight(.semibold)).foregroundStyle(Violet.ink)
                Spacer()
                if people.count > 3 {
                    Button(everyone ? "Show the top three" : "See everyone") {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) { everyone.toggle() }
                    }
                    .buttonStyle(.plain).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                }
            }
            .padding(.bottom, 16)
            VStack(spacing: 10) {
                ForEach(Array(people.prefix(everyone ? 50 : 3).enumerated()), id: \.element.id) { i, p in
                    LeaderRow(rank: i + 1, person: p)
                        .transition(.opacity)
                }
                // Keep the signed-in owner’s position visible below the leaders.
                you(people: people, mine: mine)
            }
        }
    }

    @ViewBuilder private func you(people: [Leaderboard.Person], mine: Int?) -> some View {
        if me.isEmpty || naming {
            HStack(spacing: 14) {
                Text("–").font(Violet.text(13)).foregroundStyle(Violet.inkFaint).frame(width: 22, alignment: .trailing)
                Image(systemName: "person.crop.circle").font(.system(size: 22, weight: .light)).foregroundStyle(Violet.inkSoft)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Your GitHub name", text: $name)
                        .textFieldStyle(.plain).font(Violet.text(15)).foregroundStyle(Violet.ink)
                        .focused($typing)
                        .onSubmit(save)
                    Text("To see your place. It stays on this Mac.").font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                }
                Spacer()
                if !name.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button("Show me", action: save).buttonStyle(Pill(kind: .dark, height: 32))
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
            .contentShape(Rectangle())
            .onTapGesture { typing = true }
        } else if let mine {
            Button { name = me; naming = true; typing = true } label: { LeaderRow(rank: mine + 1, person: people[mine], you: true) }
                .buttonStyle(.plain)
                .help("Change your GitHub name")
        } else {
            Button { name = me; naming = true; typing = true } label: {
                HStack(spacing: 14) {
                    Text("–").font(Violet.text(13)).foregroundStyle(Violet.inkFaint).frame(width: 22, alignment: .trailing)
                    Image(systemName: "person.crop.circle").font(.system(size: 22, weight: .light)).foregroundStyle(Violet.inkSoft)
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(me).font(Violet.text(15)).foregroundStyle(Violet.ink)
                        Text("You · no recorded score yet")
                            .font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                    }
                    Spacer()
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.fillSelected))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Change your GitHub name")
        }
    }

    private func save() {
        me = name.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        naming = false
        typing = false
    }

}

/// A builder on the leaderboard: place, face, name and commits, and the points large.
private struct LeaderRow: View {
    let rank: Int
    let person: Leaderboard.Person
    var you = false

    var body: some View {
        HStack(spacing: 14) {
            Text("\(rank)").font(Violet.text(13).monospacedDigit()).foregroundStyle(Violet.inkFaint).frame(width: 22, alignment: .trailing)
            AsyncImage(url: URL(string: "https://github.com/\(person.name).png?size=128")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Text(String(person.name.prefix(1)).uppercased()).font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Violet.fill)
            }
            .frame(width: 48, height: 48)
            .clipShape(Circle())
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let url = person.url {
                    Link(destination: url) { Text(person.name).font(Violet.text(16).weight(.medium)).foregroundStyle(Violet.ink) }
                } else {
                    Text(person.name).font(Violet.text(16).weight(.medium)).foregroundStyle(Violet.ink)
                }
                Text(you ? "You · \(person.commits.formatted()) contributions" : "\(person.commits.formatted()) contributions").font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
            }
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(person.points.formatted()).font(Violet.display(rank == 1 ? 34 : 28)).monospacedDigit()
                Text("pt").font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
            }
            .foregroundStyle(Violet.ink)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background { shape }
        .geometryGroup()
    }

    private var shape: some View {
        RoundedRectangle(cornerRadius: Violet.card, style: .continuous)
            .fill(you ? Violet.fillSelected : Violet.raised)
    }
}
