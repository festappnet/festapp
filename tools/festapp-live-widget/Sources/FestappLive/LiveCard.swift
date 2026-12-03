import FestappLiveCore
import SwiftUI

enum PortalBrand {
    static let navy = Color(red: 25 / 255, green: 36 / 255, blue: 59 / 255)
    static let blue = Color(red: 128 / 255, green: 189 / 255, blue: 242 / 255)
    static let link = Color(red: 44 / 255, green: 81 / 255, blue: 142 / 255)
    static let canvas = Color(red: 235 / 255, green: 241 / 255, blue: 246 / 255)
    static let line = Color(red: 209 / 255, green: 220 / 255, blue: 231 / 255)

    static let lightLogo = Bundle.main.url(forResource: "PortalLogoLight", withExtension: "png").flatMap(NSImage.init(contentsOf:))
    static let logo = Bundle.main.url(forResource: "PortalLogo", withExtension: "png").flatMap(NSImage.init(contentsOf:))
}

struct LiveCard: View {
    static let width: CGFloat = 350

    static func height(showCapacity: Bool, status: LiveModel.Status) -> CGFloat {
        if status.showsConnectionCard { return 224 }
        return showCapacity ? 276 : 224
    }

    @ObservedObject var model: LiveModel
    let openSettings: () -> Void
    let hideWindow: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealedExtraID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if model.status.showsConnectionCard {
                connectionCard
            } else {
                countCard
            }
        }
        .frame(width: Self.width, height: Self.height(showCapacity: model.showCapacity, status: model.status))
        .foregroundStyle(PortalBrand.navy)
        .background(.white)
        .overlay(alignment: .center) {
            if let celebration = model.celebration, !reduceMotion {
                Confetti().id(celebration.id).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(PortalBrand.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.light)
        .task(id: model.celebration?.id) {
            guard let celebration = model.celebration,
                  celebration.details.first?.product != nil else { return }
            do {
                try await Task.sleep(for: .milliseconds(800))
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.25)) { revealedExtraID = celebration.id }
            } catch { }
        }
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.title)
                .font(.system(size: 20, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(connectionMessage)
                .font(.system(size: 13))
                .foregroundStyle(PortalBrand.navy.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if model.status == .authorizing {
                    ProgressView().controlSize(.small)
                    Button("Zrušit", action: model.cancelAuthorization).controlSize(.regular)
                } else if model.canRetryRestore {
                    Button("Obnovit připojení", action: model.restoreAccount)
                        .buttonStyle(.borderedProminent)
                    Button("Odpojit", action: model.disconnect)
                } else {
                    Button("Propojit akci", action: model.connect)
                        .buttonStyle(.borderedProminent)
                    Button("Vyzkoušet demo", action: model.startDemo)
                }
            }
            .controlSize(.large)
            .tint(PortalBrand.link)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var connectionMessage: String {
        if model.status == .authorizing { return "Výběr dokončete na vstupenky.online." }
        return model.message ?? model.storageNotice ?? "Po výběru akce na vstupenky.online tady uvidíte počet přihlášek nebo vstupenek."
    }

    private var countCard: some View {
    VStack(alignment: .leading, spacing: 0) {
        Text(model.title)
            .font(.system(size: 16, weight: .semibold))
            .lineLimit(1)
            .help(model.title)
            .accessibilityAddTraits(.isHeader)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(model.visibleCount?.formatted() ?? "—")
                .font(.system(size: 63, weight: .semibold))
                .tracking(-3)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.35)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: model.visibleCount)
                .accessibilityIdentifier("participantCount")
            Text(model.visibleCountTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(PortalBrand.navy.opacity(0.72))
        }
        Spacer(minLength: 4)
        if model.showCapacity { capacity }
        footer
            .padding(.top, 6)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
    }

    @ViewBuilder private var capacity: some View {
        if let form = model.selectedForm, let capacity = form.capacity {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(form.title ?? (model.hasTickets == true ? "Kapacita vstupenek" : "Kapacita formuláře")).lineLimit(1)
                    Spacer(minLength: 6)
                    if let limit = capacity.limit {
                        Text("\(capacity.occupiedPeople.formatted()) / \(limit.formatted())")
                            .monospacedDigit().fontWeight(.semibold)
                    } else {
                        Text(capacity.occupiedPeople.formatted()).fontWeight(.semibold)
                    }
                }
                if let limit = capacity.limit {
                    ProgressView(value: capacity.fraction(of: model.effectiveTarget ?? limit))
                        .tint(PortalBrand.link)
                        .accessibilityLabel(model.effectiveTarget == nil ? "Obsazenost formuláře" : "Naplnění cíle widgetu")
                }
                HStack {
                    if model.capacityState == .stale {
                        Text("Poslední stav kapacity")
                    } else if form.registrationMode == "closed" {
                        Text(model.hasTickets == true ? "Prodej je uzavřený" : "Přihlašování je uzavřené")
                    } else if form.registrationMode == "blueprint" {
                        Text("Kapacitu určuje plánek")
                    } else if model.showFreePlaces, let remaining = capacity.remainingPublic {
                        Text("Volná místa: \(remaining.formatted())")
                    } else if capacity.limit == nil {
                        Text("Bez limitu formuláře")
                    }
                    if let target = model.effectiveTarget {
                        Spacer()
                        Text("Cíl: \(target.formatted())")
                    }
                }
                .foregroundStyle(PortalBrand.navy.opacity(0.75))
            }
            .font(.system(size: 11))
        } else if model.capacityState != .idle {
            HStack {
                if model.forms.count > 1 {
                    Button("Vyberte formulář pro kapacitu", action: openSettings).buttonStyle(.link)
                } else {
                    Text(model.capacityState == .unavailable ? "Kapacita není dostupná" : "Kapacita formuláře není nastavená")
                }
                Spacer()
            }.font(.system(size: 11))
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let logo = PortalBrand.logo {
                Image(nsImage: logo).resizable().scaledToFit().frame(width: 124)
                    .accessibilityLabel("vstupenky.online")
            } else {
                Text("vstupenky.online").font(.system(size: 15, weight: .bold))
            }
            Spacer()
            control("gearshape", label: "Nastavení", action: openSettings)
            control("minus", label: "Schovat do řádku nabídek", action: hideWindow)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
        .foregroundStyle(.white)
        .background(PortalBrand.navy)
    }

    private func control(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.12), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let celebration = model.celebration {
                Image(systemName: "party.popper.fill").foregroundStyle(PortalBrand.link)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(celebration.headline).fontWeight(.semibold)
                        .accessibilityIdentifier("arrivalMessage")
                    if let first = celebration.details.first {
                        if let name = first.name {
                            Text(name).foregroundStyle(PortalBrand.navy.opacity(0.78))
                        }
                        if revealedExtraID == celebration.id, let product = first.product {
                            Label("Extra produkt · \(product)", systemImage: "sparkles")
                                .foregroundStyle(PortalBrand.link)
                                .transition(.opacity)
                        }
                    }
                }
                .help(celebrationHelp(celebration))
            } else {
                Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(statusLabel)
            }
            Spacer(minLength: 4)
            if model.status == .demo {
                Button("Přidat účastníka", action: model.addDemoParticipant)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("simulateArrival")
            } else if model.status == .live || model.status == .stale {
                Button(action: model.refresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Obnovit počet přihlášených")
                .help("Obnovit počet přihlášených")
            }
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .frame(height: footerHeight)
        .padding(.horizontal, 10)
        .background(PortalBrand.canvas, in: RoundedRectangle(cornerRadius: 8))
        .help(model.message ?? statusLabel)
    }

    private func celebrationHelp(_ celebration: LiveModel.Celebration) -> String {
        let details = revealedExtraID == celebration.id ? celebration.details.compactMap(\.text) : celebration.details.compactMap(\.name)
        return ([celebration.headline] + details).joined(separator: "\n")
    }

    private var footerHeight: CGFloat {
        guard let celebration = model.celebration, let detail = celebration.details.first else { return 27 }
        let hasExtra = revealedExtraID == celebration.id && detail.product != nil
        if detail.name != nil && hasExtra { return 52 }
        return detail.name != nil || hasExtra ? 40 : 27
    }

    private var statusColor: Color {
        switch model.status {
        case .live: Color(red: 0.08, green: 0.45, blue: 0.33)
        case .demo, .authorizing, .connecting: PortalBrand.link
        case .stale: Color(red: 0.66, green: 0.32, blue: 0.04)
        case .disconnected: PortalBrand.navy.opacity(0.42)
        }
    }

    private var statusLabel: String {
        switch model.status {
        case .demo: "Ukázková akce"
        case .live: "Živě · každých 15 s"
        case .authorizing: "Čekám na připojení…"
        case .connecting: "Načítám účastníky…"
        case .stale: model.visibleLastUpdate.map { "Poslední stav · \($0.formatted(date: .omitted, time: .shortened))" } ?? "Připojení se obnovuje…"
        case .disconnected: model.message ?? "Účet není propojený"
        }
    }
}

struct Confetti: View {
    @State private var started = Date()
    private let colors: [Color] = [PortalBrand.blue, PortalBrand.link, PortalBrand.navy, .orange]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
            let elapsed = max(0, frame.date.timeIntervalSince(started))
            if elapsed < 1.45 {
                Canvas { context, size in
                    for index in 0..<38 {
                        let angle = Double(index) * 2.39996
                        let speed = Double(62 + (index * 47) % 147)
                        let x = size.width * 0.50 + cos(angle) * speed * elapsed
                        let y = size.height * 0.49 + sin(angle) * speed * elapsed + 77 * elapsed * elapsed
                        var piece = context
                        piece.translateBy(x: x, y: y)
                        piece.rotate(by: .radians(angle + elapsed * 5))
                        piece.opacity = min(1, max(0, (1.45 - elapsed) * 1.9))
                        let rect = CGRect(x: -2, y: -3, width: 4, height: index.isMultiple(of: 3) ? 4 : 8)
                        piece.fill(Path(roundedRect: rect, cornerRadius: 1.2), with: .color(colors[index % colors.count]))
                    }
                }
            }
        }
    }
}
