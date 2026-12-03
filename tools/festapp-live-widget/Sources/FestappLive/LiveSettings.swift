import FestappLiveCore
import SwiftUI

struct LiveSettings: View {
    @ObservedObject var model: LiveModel
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.isConnected {
                HStack {
                    Label("Účet Festapp je propojený", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                    Spacer()
                    Button("Odpojit na Macu", action: model.disconnect)
                }
                occasionPicker
            } else {
                Text("Propojte účet Festapp").font(.title2.bold())
                Text("Na vstupenky.online vyberete akci a povolíte přístup ke čtení.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if model.status == .authorizing {
                        ProgressView().controlSize(.small)
                        Button("Zrušit", action: model.cancelAuthorization)
                    } else {
                        Button("Propojit na webu", action: model.connect)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                        if model.canRetryRestore {
                            Button("Obnovit připojení", action: model.restoreAccount)
                        } else {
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

    private var occasionPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.occasions.isEmpty {
                Button("Načíst dostupné akce", action: model.refreshOccasions)
            } else {
                TextField("Hledat akci", text: $search)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.occasions.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { occasion in
                            Button { model.chooseOccasion(occasion) } label: {
                                HStack {
                                    Text(occasion.title).lineLimit(1)
                                    Spacer()
                                    if model.selectedOccasion == occasion {
                                        Image(systemName: "checkmark").accessibilityLabel("Vybraná akce")
                                    }
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(8)
                            .disabled(model.status == .connecting)
                        }
                    }
                }
                .frame(height: 110)
                .background(PortalBrand.canvas, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}
