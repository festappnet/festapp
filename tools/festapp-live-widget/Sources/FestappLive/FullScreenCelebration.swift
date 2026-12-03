import SwiftUI

struct FullScreenCelebration: View {
    @ObservedObject var model: LiveModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        ZStack {
            PortalBrand.canvas.opacity(0.97)
            if revealed && !reduceMotion {
                Confetti().scaleEffect(2.4).accessibilityHidden(true)
            }
            VStack(spacing: 20) {
                if let logo = PortalBrand.lightLogo {
                    Image(nsImage: logo).resizable().scaledToFit().frame(width: 220)
                        .accessibilityLabel("vstupenky.online")
                        .scaleEffect(revealed ? 1.04 : 1)
                        .animation(reduceMotion ? nil : .spring(response: 0.32), value: revealed)
                }
                Text(revealed ? headline : "Právě dorazilo přihlášení…")
                    .font(.system(size: 54, weight: .bold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(PortalBrand.navy)
                if revealed, let detail {
                    Text(detail)
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(PortalBrand.link)
                }
            }.padding(42)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.light)
        .task {
            if !reduceMotion { try? await Task.sleep(for: .milliseconds(520)) }
            guard !Task.isCancelled else { return }
            revealed = true
        }
    }

    private var detail: String? {
        if let product = model.celebration?.product { return product }
        guard let names = model.celebration?.names, !names.isEmpty else { return nil }
        return names.joined(separator: ", ")
    }

    private var headline: String {
        guard let celebration = model.celebration else { return "Nové přihlášení" }
        if celebration.product != nil {
            return celebration.count == 1 ? "Nová volba produktu!" : "+\(celebration.count) voleb produktu!"
        }
        return celebration.count == 1 ? "Nové přihlášení!" : "+\(celebration.count) přihlášení!"
    }
}
