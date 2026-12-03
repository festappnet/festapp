import FestappLiveCore
import SwiftUI

struct LiveSettings: View {
    @ObservedObject var model: LiveModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.isConnected {
                HStack {
                    Label(model.title, systemImage: "checkmark.circle.fill")
                        .font(.headline)
                    Spacer()
                    Button("Odpojit", action: model.disconnect)
                }
            } else {
                Text("Propojte akci").font(.title2.bold())
                Text("Na vstupenky.online vyberete akci a povolíte přístup ke čtení.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if model.status == .authorizing || model.status == .connecting {
                        ProgressView().controlSize(.small)
                        if model.status == .authorizing { Button("Zrušit", action: model.cancelAuthorization) }
                    } else {
                        if model.canRetryRestore {
                            Button("Obnovit připojení", action: model.restoreAccount)
                            Button("Odpojit", action: model.disconnect)
                        } else {
                            Button("Propojit s akcí", action: model.connect)
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                            Button("Vyzkoušet demo", action: model.startDemo)
                        }
                    }
                }
            }
            Toggle("Zobrazovat kapacitu formuláře", isOn: $model.showCapacity)
            if model.showCapacity {
                Toggle("Zobrazovat volná místa", isOn: $model.showFreePlaces)
                if model.selectedOccasion != nil || model.status == .demo { CapacitySettings(model: model) }
            }
            if model.selectedOccasion != nil || model.status == .demo { ProductAlertSettings(model: model) }
            Link("Spravovat přístup na vstupenky.online", destination: WidgetAuthorization.managementURL)
            if let message = model.message {
                Label(message, systemImage: "exclamationmark.circle").fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.storageNotice {
                Text(notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Picker("Jména v oznámení", selection: $model.nameStyle) {
                ForEach(ParticipantNameStyle.allCases) { style in Text(style.title).tag(style) }
            }
            Toggle("Spustit oslavu přes celou obrazovku", isOn: $model.fullScreenCelebrations)
            Toggle("Nechat widget nad ostatními okny", isOn: $model.alwaysOnTop)
        }
        .padding(22)
        .frame(width: 440)
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(PortalBrand.navy)
        .background(.white)
        .tint(PortalBrand.link)
        .preferredColorScheme(.light)
    }

}
