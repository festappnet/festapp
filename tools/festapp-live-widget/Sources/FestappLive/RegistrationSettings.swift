import FestappLiveCore
import SwiftUI

struct ProductAlertSettings: View {
    @ObservedObject var model: LiveModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.status == .demo {
                Picker("Režim ukázky", selection: $model.demoHasTickets) {
                    Text("Přihlášky").tag(false)
                    Text("Vstupenky").tag(true)
                }
            }
            Picker("Oslavit", selection: rosterSelection) {
                Text(model.hasTickets == true ? "Objednané vstupenky" : "Nové přihlášky").tag(false)
                Text("Nové osoby v seznamu účastníků").tag(true)
            }
            if !model.rosterAlerts {
                Picker("Sledovat extra produkt", selection: productSelection) {
                    Text("Žádný produkt").tag(nil as Int64?)
                    if let selection = model.productID, !model.products.contains(where: { $0.id == selection }) {
                        Text("Vybraný produkt").tag(Optional(selection))
                    }
                    ForEach(model.products) { product in
                        Text(product.title).tag(Optional(product.id))
                    }
                }
            }
            if let message = model.productStatus { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private var rosterSelection: Binding<Bool> {
        Binding(get: { model.rosterAlerts }, set: { model.chooseRosterAlerts($0) })
    }

    private var productSelection: Binding<Int64?> {
        Binding(get: { model.productID }, set: { model.chooseExtraProduct($0) })
    }
}

struct CapacitySettings: View {
    @ObservedObject var model: LiveModel
    @State private var target = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Kapacita formuláře").font(.headline)
            if model.forms.count > 1 {
                Picker("Formulář", selection: selection) {
                    Text("Vyberte formulář").tag(nil as Int64?)
                    ForEach(model.forms) { form in
                        Text(form.title ?? "Formulář \(form.id)").tag(Optional(form.id))
                    }
                }
            }
            if let form = model.selectedForm, let snapshot = form.capacity {
                HStack {
                    TextField("Cíl widgetu", text: $target, prompt: Text("Nepovinný cíl widgetu"))
                    Button("Uložit cíl") { model.setTarget(Int(target)); loadTarget() }
                        .disabled(!validTarget(limit: snapshot.limit))
                }
                Text(snapshot.limit.map { "Limit formuláře: \($0.formatted()). Cíl se projeví jen ve widgetu." }
                    ?? "Cíl se projeví jen ve widgetu.")
                    .foregroundStyle(.secondary).font(.footnote)
            }
        }
        .onChange(of: model.formID, initial: true) { loadTarget() }
    }

    private func validTarget(limit: Int?) -> Bool {
        if target.isEmpty { return true }
        guard let value = Int(target), value > 0 else { return false }
        return limit.map { value <= $0 } ?? true
    }

    private func loadTarget() { target = model.effectiveTarget.map(String.init) ?? "" }

    private var selection: Binding<Int64?> {
        Binding(get: { model.formID }, set: { id in
            if let id { model.chooseForm(id) }
        })
    }
}
