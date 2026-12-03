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

    static func height(showCapacity: Bool) -> CGFloat { showCapacity ? 276 : 224 }

    @ObservedObject var model: LiveModel
    let showsCapacity: Bool
    let openSettings: () -> Void
    let hideWindow: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(alignment: .leading, spacing: 0) {
                Text(model.title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .help(model.title)
                    .accessibilityAddTraits(.isHeader)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(model.count?.formatted() ?? "—")
                        .font(.system(size: 63, weight: .semibold))
                        .tracking(-3)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.35)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: model.count)
                        .accessibilityIdentifier("participantCount")
                    Text(model.rosterRestricted ? "Seznam účastníků není zpřístupněn" : "Přihlášení účastníci")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(PortalBrand.navy.opacity(0.72))
                }
                Spacer(minLength: 4)
                if showsCapacity { capacity }
                footer
                    .padding(.top, 6)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: Self.width, height: Self.height(showCapacity: showsCapacity))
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
    }

    @ViewBuilder private var capacity: some View {
        if let form = model.selectedForm, let capacity = form.capacity {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(form.title ?? "Kapacita formuláře").lineLimit(1)
                    Spacer(minLength: 6)
                    if let limit = capacity.limit {
                        Text("\(capacity.occupiedPeople.formatted()) / \(limit.formatted())")
                            .monospacedDigit().fontWeight(.semibold)
                    } else {
                        Text("\(capacity.occupiedPeople.formatted()) přihlášení").fontWeight(.semibold)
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
                        Text("Přihlašování je uzavřené")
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
                Text(celebrationLabel(celebration)).fontWeight(.semibold)
                    .accessibilityIdentifier("arrivalMessage")
            } else {
                Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(statusLabel)
            }
            Spacer(minLength: 4)
            if model.status == .demo {
                Button("Přidat přihlášení", action: model.addDemoParticipant)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("simulateArrival")
            } else if model.status == .disconnected || model.status == .chooseOccasion {
                Button(model.status == .chooseOccasion ? "Vybrat akci" : "Propojit účet", action: openSettings).buttonStyle(.link)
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
        .frame(height: 27)
        .padding(.horizontal, 10)
        .background(PortalBrand.canvas, in: RoundedRectangle(cornerRadius: 8))
        .help(model.message ?? statusLabel)
    }

    private func celebrationLabel(_ celebration: LiveModel.Celebration) -> String {
        if let product = celebration.product { return "+\(celebration.count) · \(product)" }
        if celebration.count == 1, let name = celebration.names.first { return "+1 · \(name)" }
        if !celebration.names.isEmpty { return "+\(celebration.count) · \(celebration.names.joined(separator: ", "))" }
        if celebration.count == 1 { return "+1 nové přihlášení!" }
        return "+\(celebration.count) přihlášení!"
    }

    private var statusColor: Color {
        switch model.status {
        case .live: Color(red: 0.08, green: 0.45, blue: 0.33)
        case .demo, .authorizing, .connecting, .chooseOccasion: PortalBrand.link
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
        case .chooseOccasion: "Účet je propojený"
        case .stale: model.lastUpdate.map { "Poslední stav · \($0.formatted(date: .omitted, time: .shortened))" } ?? "Připojení se obnovuje…"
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
