import SwiftUI

struct FullScreenCelebration: View {
    @ObservedObject var model: LiveModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false
    @State private var extraRevealed = false

    var body: some View {
        ZStack {
            PortalBrand.canvas.opacity(0.97)
            if revealed && !reduceMotion {
                Confetti().scaleEffect(2.4).accessibilityHidden(true)
            }
            if extraRevealed && !reduceMotion {
                Confetti().scaleEffect(3.1).accessibilityHidden(true)
            }
            VStack(spacing: 20) {
                if let logo = PortalBrand.lightLogo {
                    Image(nsImage: logo).resizable().scaledToFit().frame(width: 220)
                        .accessibilityLabel("vstupenky.online")
                        .scaleEffect(revealed ? 1.04 : 1)
                        .animation(reduceMotion ? nil : .spring(response: 0.32), value: revealed)
                }
                if revealed, let celebration = model.celebration {
                    Text(celebration.headline)
                        .font(.system(size: 54, weight: .bold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(PortalBrand.navy)
                    ForEach(Array(celebration.details.enumerated()), id: \.offset) { _, detail in
                        VStack(spacing: 6) {
                            if let name = detail.name { Text(name).font(.system(size: 30, weight: .semibold)) }
                            if extraRevealed, let product = detail.product {
                                VStack(spacing: 4) {
                                    Text("Extra produkt").font(.system(size: 16, weight: .semibold))
                                    Text(product).font(.system(size: 36, weight: .bold))
                                }
                                .transition(.opacity)
                            }
                        }
                        .foregroundStyle(PortalBrand.link)
                        .multilineTextAlignment(.center)
                    }
                }
            }.padding(42)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.light)
        .task {
            do {
                if !reduceMotion { try await Task.sleep(for: .milliseconds(520)) }
                revealed = true
                guard model.celebration?.details.contains(where: { $0.product != nil }) == true else { return }
                try await Task.sleep(for: .milliseconds(860))
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.25)) { extraRevealed = true }
            } catch { }
        }
    }
}
