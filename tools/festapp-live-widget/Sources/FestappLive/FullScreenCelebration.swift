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
                if let celebration = model.celebration {
                    Text(celebration.headline)
                        .font(.system(size: 54, weight: .bold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(PortalBrand.navy)
                    Text(celebration.ordinalLabel)
                        .font(.system(size: 36, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(PortalBrand.link)
                    if let name = celebration.name {
                        Text(name).font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(PortalBrand.link)
                    }
                    if extraRevealed, let product = celebration.product {
                        Text(product).font(.system(size: 36, weight: .bold))
                            .foregroundStyle(PortalBrand.link)
                            .transition(.opacity)
                    }
                    if let note = model.visibleCelebrationNote {
                        Text(note).font(.system(size: 22))
                            .foregroundStyle(PortalBrand.navy)
                    }
                }
            }.multilineTextAlignment(.center).padding(42)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.light)
        .task {
            do {
                if !reduceMotion { try await Task.sleep(for: .milliseconds(520)) }
                revealed = true
                guard model.celebration?.product != nil else { return }
                try await Task.sleep(for: .milliseconds(860))
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.25)) { extraRevealed = true }
            } catch { }
        }
    }
}
