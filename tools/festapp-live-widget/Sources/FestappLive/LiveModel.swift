import FestappLiveCore
import SwiftUI

@MainActor
final class LiveModel: ObservableObject {
    enum Status: Equatable {
        case demo, authorizing, connecting, chooseOccasion, live, stale, disconnected
    }

    enum CapacityState: Equatable { case idle, current, stale, unavailable }

    struct Celebration: Identifiable, Equatable {
        let id: UUID
        let count: Int
        let names: [String]
        let product: String?

        init(id: UUID = UUID(), count: Int, names: [String], product: String? = nil) {
            self.id = id
            self.count = count
            self.names = names
            self.product = product
        }
    }

    @Published private(set) var status = Status.demo
    @Published private(set) var title = "Letní slavnost"
    @Published private(set) var count: Int?
    @Published private(set) var rosterRestricted = false
    @Published private(set) var forms: [RegistrationForm] = []
    @Published private(set) var capacityState = CapacityState.idle
    @Published private(set) var formID: Int64?
    @Published private(set) var target: Int?
    @Published private(set) var products: [RegistrationProduct] = []
    @Published private(set) var productID: Int64?
    @Published private(set) var productStatus: String?
    @Published var showCapacity: Bool {
        didSet {
            settings.set(showCapacity, forKey: "showCapacity")
            if showCapacity { refresh() }
        }
    }
    @Published var showFreePlaces: Bool {
        didSet { settings.set(showFreePlaces, forKey: "showFreePlaces") }
    }
    @Published var fullScreenCelebrations: Bool {
        didSet { settings.set(fullScreenCelebrations, forKey: "fullScreenCelebrations") }
    }

    var selectedForm: RegistrationForm? { forms.first { $0.id == formID } }
    var effectiveTarget: Int? { selectedForm?.capacity?.effectiveTarget(target) }
    @Published private(set) var lastUpdate: Date?
    @Published private(set) var message: String?
    @Published private(set) var storageNotice: String?
    @Published private(set) var celebration: Celebration?
    @Published private(set) var isConnected = false
    @Published private(set) var canRetryRestore = false
    @Published private(set) var occasions: [FestappOccasion] = []
    @Published private(set) var selectedOccasion: FestappOccasion?
    @Published var showNames = false {
        didSet {
            if !showNames, let celebration {
                self.celebration = Celebration(id: celebration.id, count: celebration.count, names: [], product: celebration.product)
            }
        }
    }
    @Published var alwaysOnTop: Bool {
        didSet { settings.set(alwaysOnTop, forKey: "alwaysOnTop") }
    }

    private let settings: UserDefaults
    private let store: ConnectionStore
    private var saved: SavedConnection?
    private var api: FestappAPI?
    private var tracker = SnapshotTracker()
    private var productTracker = SnapshotTracker()
    private var productCatalogueAt: Date?
    private var work: Task<Void, Never>?
    private var refreshSleep: Task<Void, Never>?
    private var celebrationTimeout: Task<Void, Never>?
    private var demoParticipants: [Participant] = []
    private var demoSelections: [Int64] = []

    init(settings: UserDefaults = .standard, store: ConnectionStore = ConnectionStore()) {
        self.settings = settings
        self.store = store
        showCapacity = settings.object(forKey: "showCapacity") as? Bool ?? true
        showFreePlaces = settings.bool(forKey: "showFreePlaces")
        fullScreenCelebrations = settings.bool(forKey: "fullScreenCelebrations")
        alwaysOnTop = settings.object(forKey: "alwaysOnTop") as? Bool ?? true
        startDemo()
    }

    func startDemo() {
        guard !isConnected else { return }
        resetTracking()
        status = .demo
        title = "Letní slavnost"
        demoParticipants = (1...24).map { Participant(id: "demo-\($0)", createdAt: "") }
        apply(demoParticipants)
        updateDemoCapacity()
        products = [RegistrationProduct(id: 1, title: "Bezplatný workshop")]
    }

    func addDemoParticipant() {
        guard status == .demo else { return }
        let demoNames = ["Eliška Nováková", "Matěj Veselý", "Tereza Dvořáková", "Adam Procházka"]
        let number = demoParticipants.count - 24
        demoParticipants.append(Participant(id: "demo-\(demoParticipants.count + 1)", createdAt: "",
                                            name: showNames ? demoNames[number % demoNames.count] : nil))
        apply(demoParticipants)
        updateDemoCapacity()
        if let product = products.first(where: { $0.id == productID }) {
            demoSelections.append(Int64(demoParticipants.count))
            applyProductSelections(demoSelections, product: product)
        }
    }

    private func updateDemoCapacity() {
        let count = demoParticipants.count
        forms = [RegistrationForm(id: 1, title: "Přihlášky na slavnost",
                                  capacity: RegistrationCapacity(limit: 40, occupiedPeople: count, remainingPublic: max(0, 39 - count)),
                                  registrationMode: count >= 39 ? "full" : "regular")]
        formID = forms.first?.id
        capacityState = .current
    }

    func connect() {
        guard !isConnected, status != .authorizing else { return }
        let attempt = WidgetAuthorization()
        authenticate(restoring: nil) { api in
            let callback = try await authorizeInBrowser(attempt) { NSWorkspace.shared.open($0) }
            try await api.exchange(attempt, code: callback.code, redirect: callback.redirect)
        }
    }

    func cancelAuthorization() {
        guard status == .authorizing else { return }
        resetTracking()
        showDisconnected()
    }

    func restoreAccount() {
        guard api == nil, !settings.bool(forKey: "skipConnectionRestore") else { return }
        let credential: SavedConnection
        do {
            guard let stored = try store.read() else { return }
            credential = stored
        } catch {
            storageNotice = "Klíčenka není dostupná. Propojte účet znovu."
            return
        }
        saved = credential
        authenticate(restoring: credential) { api in
            try await api.restore(refreshToken: credential.refreshToken)
        }
    }

    private func authenticate(restoring: SavedConnection?, action: @escaping (FestappAPI) async throws -> Void) {
        resetTracking()
        status = .authorizing
        title = restoring == nil ? "Potvrďte přístup na webu" : "Obnovuji připojení"
        canRetryRestore = false
        let api = FestappAPI()
        work = Task {
            do {
                try await action(api)
                guard !Task.isCancelled else {
                    if restoring == nil { try? await api.revoke() }
                    return
                }
                self.api = api
                isConnected = true
                await persist(api, eventID: restoring?.eventID)
                try Task.checkCancellation()
                title = "Vyberte akci"
                status = .chooseOccasion
                work = Task { await loadOccasions(api, preferredID: restoring?.eventID) }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? FestappFailure
                if [.expired, .permission].contains(failure) {
                    forgetAccount()
                } else {
                    canRetryRestore = restoring != nil
                }
                showDisconnected(message: error.localizedDescription)
            }
        }
    }

    func refreshOccasions() {
        guard let api, status == .chooseOccasion else { return }
        work?.cancel()
        work = Task { await loadOccasions(api, preferredID: nil) }
    }

    private func loadOccasions(_ api: FestappAPI, preferredID: Int64?) async {
        do {
            let available = try await api.availableOccasions()
            try Task.checkCancellation()
            occasions = available
            message = available.isEmpty ? "Pro widget zatím nejsou povolené žádné akce." : nil
            await persist(api, eventID: preferredID)
            try Task.checkCancellation()
            if let preferredID, let occasion = available.first(where: { $0.id == preferredID }) {
                chooseOccasion(occasion)
            }
        } catch {
            guard !Task.isCancelled else { return }
            await persist(api, eventID: preferredID)
            guard !Task.isCancelled else { return }
            if error as? FestappFailure == .expired { accountExpired(error.localizedDescription) }
            else { message = error.localizedDescription }
        }
    }

    func chooseOccasion(_ occasion: FestappOccasion) {
        guard let api else { return }
        resetTracking()
        status = .connecting
        title = occasion.title
        selectedOccasion = occasion
        productID = settings.string(forKey: "celebrationProduct.\(occasion.id)").flatMap { Int64($0) }
        work = Task {
            while !Task.isCancelled, let delay = await fetchSnapshot(api, occasion: occasion) {
                if delay > 15 {
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                } else {
                    refreshSleep = Task { _ = try? await Task.sleep(for: .seconds(delay)) }
                    await refreshSleep?.value
                }
            }
        }
    }

    func refresh() { refreshSleep?.cancel() }

    func disconnect() {
        let previous = api
        resetTracking()
        forgetAccount()
        showDisconnected()
        if let previous {
            Task {
                do { try await previous.revoke() }
                catch {
                    if !isConnected && status == .disconnected {
                        message = "Widget se odpojil. Přístup ve Festappu můžete odebrat ve správě přístupů."
                    }
                }
            }
        }
    }

    private func fetchSnapshot(_ api: FestappAPI, occasion: FestappOccasion) async -> Int? {
        var delay = 15
        do {
            let participants = try await api.participants(for: occasion.id, showNames: showNames)
            try Task.checkCancellation()
            rosterRestricted = false
            status = .live
            message = nil
            apply(participants)
        } catch {
            guard !Task.isCancelled else { return nil }
            switch error as? FestappFailure {
            case .expired:
                accountExpired(error.localizedDescription)
                return nil
            case .permission:
                rosterRestricted = true
                tracker = SnapshotTracker()
                count = nil
                lastUpdate = nil
                celebration = nil
                status = .live
                message = nil
            case .rateLimited(let seconds):
                delay = seconds
                status = .stale
                message = error.localizedDescription
            default:
                status = .stale
                message = error.localizedDescription
            }
        }
        await persist(api, eventID: occasion.id)
        guard !Task.isCancelled else { return nil }
        if delay > 15 {
            markCapacityStale()
            return delay
        }
        if showCapacity {
            do {
                let forms = try await api.registrationForms(for: occasion.id)
                try Task.checkCancellation()
                updateForms(forms, occasionID: occasion.id)
            } catch {
                guard !Task.isCancelled else { return nil }
                switch error as? FestappFailure {
                case .expired:
                    accountExpired(error.localizedDescription)
                    return nil
                case .permission:
                    forms = []
                    formID = nil
                    target = nil
                    capacityState = .unavailable
                case .rateLimited(let seconds):
                    markCapacityStale()
                    delay = seconds
                default:
                    markCapacityStale()
                }
            }
        }
        await persist(api, eventID: occasion.id)
        guard !Task.isCancelled else { return nil }
        if delay == 15 {
            do { try await updateProductNotifications(api, occasion: occasion) }
            catch {
                guard !Task.isCancelled else { return nil }
                switch error as? FestappFailure {
                case .expired:
                    accountExpired(error.localizedDescription)
                    return nil
                case .permission:
                    products = []
                    productTracker = SnapshotTracker()
                    productStatus = "Produkty nejsou zpřístupněné. Oprávnění zahrnuje čtení objednávek."
                    productCatalogueAt = Date()
                case .rateLimited(let seconds):
                    productStatus = error.localizedDescription
                    delay = seconds
                default: productStatus = "Produkty se nepodařilo načíst. Widget načtení zopakuje."
                }
            }
            await persist(api, eventID: occasion.id)
        }
        return Task.isCancelled ? nil : delay
    }

    func chooseProduct(_ id: Int64?) {
        guard selectedOccasion != nil || status == .demo else { return }
        productID = id
        if let occasion = selectedOccasion {
            settings.set(id.map(String.init), forKey: "celebrationProduct.\(occasion.id)")
        }
        productTracker = SnapshotTracker()
        if status == .demo, let product = products.first(where: { $0.id == id }) {
            applyProductSelections(demoSelections, product: product)
        }
        celebration = nil
        refresh()
    }

    private func updateProductNotifications(_ api: FestappAPI, occasion: FestappOccasion) async throws {
        if productCatalogueAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
            let catalogue = try await api.registrationProducts(for: occasion.id)
            try Task.checkCancellation()
            products = catalogue
            productCatalogueAt = Date()
            productStatus = nil
        }
        guard let requested = productID else { return }
        guard let product = products.first(where: { $0.id == requested }) else {
            if productStatus == nil { productStatus = "Vybraný produkt už není dostupný. Vyberte jiný produkt." }
            return
        }
        let selections = try await api.selections(for: occasion.id, productID: product.id)
        try Task.checkCancellation()
        guard productID == requested else { return }
        productStatus = nil
        applyProductSelections(selections, product: product)
    }

    private func applyProductSelections(_ selections: [Int64], product: RegistrationProduct) {
        let change = productTracker.update(selections.map { Participant(id: String($0), createdAt: "") })
        guard !change.arrivals.isEmpty else { return }
        celebrate(count: change.arrivals.count, names: [], product: product.title)
    }

    func chooseForm(_ id: Int64) {
        guard forms.contains(where: { $0.id == id }), let occasion = selectedOccasion else { return }
        settings.set(String(id), forKey: "capacityForm.\(occasion.id)")
        formID = id
        loadTarget()
    }

    func setTarget(_ value: Int?) {
        guard let form = selectedForm, let capacity = form.capacity else { return }
        let value = capacity.effectiveTarget(value)
        if let occasion = selectedOccasion {
            settings.set(value, forKey: targetKey(occasionID: occasion.id, formID: form.id))
        }
        target = value
    }

    private func updateForms(_ forms: [RegistrationForm], occasionID: Int64?) {
        self.forms = forms
        let savedForm = occasionID.flatMap { settings.string(forKey: "capacityForm.\($0)") }.flatMap { Int64($0) }
        formID = forms.first(where: { $0.id == savedForm })?.id ?? (forms.count == 1 ? forms.first?.id : nil)
        loadTarget()
        capacityState = .current
    }

    private func loadTarget() {
        guard let occasion = selectedOccasion, let formID else { target = nil; return }
        target = settings.object(forKey: targetKey(occasionID: occasion.id, formID: formID)) as? Int
    }

    private func targetKey(occasionID: Int64, formID: Int64) -> String {
        "capacityTarget.\(occasionID).\(formID)"
    }

    private func markCapacityStale() {
        if capacityState == .current || capacityState == .stale { capacityState = .stale }
        else { capacityState = .unavailable }
    }

    private func showDisconnected(message: String? = nil) {
        status = .disconnected
        title = "Propojte účet Festapp"
        self.message = message
    }

    private func accountExpired(_ message: String) {
        resetTracking()
        forgetAccount()
        showDisconnected(message: message)
    }

    private func persist(_ api: FestappAPI, eventID: Int64?) async {
        guard let token = await api.refreshCredential(), !Task.isCancelled else { return }
        let credential = SavedConnection(eventID: eventID, refreshToken: token)
        guard credential != saved || settings.bool(forKey: "skipConnectionRestore") else { return }
        do {
            try store.write(credential)
            saved = credential
            settings.removeObject(forKey: "skipConnectionRestore")
            storageNotice = nil
        } catch {
            settings.set(true, forKey: "skipConnectionRestore")
            storageNotice = "Klíčenka je nedostupná. Účet zůstane propojený do ukončení widgetu."
        }
    }

    private func forgetAccount() {
        settings.set(true, forKey: "skipConnectionRestore")
        api = nil
        isConnected = false
        occasions = []
        saved = nil
        canRetryRestore = false
        do {
            try store.clear()
            storageNotice = nil
        } catch {
            storageNotice = error.localizedDescription
        }
    }

    private func apply(_ participants: [Participant]) {
        let change = tracker.update(participants)
        count = change.count
        lastUpdate = Date()
        guard !change.arrivals.isEmpty, productID == nil else { return }
        celebrate(count: change.arrivals.count, names: showNames ? change.arrivals.prefix(3).compactMap(\.name) : [])
    }

    private func celebrate(count: Int, names: [String], product: String? = nil) {
        celebrationTimeout?.cancel()
        celebration = Celebration(count: count, names: names, product: product)
        celebrationTimeout = Task {
            do { try await Task.sleep(for: .seconds(7)) }
            catch { return }
            celebration = nil
        }
    }

    private func resetTracking() {
        work?.cancel()
        work = nil
        refreshSleep?.cancel()
        refreshSleep = nil
        celebrationTimeout?.cancel()
        tracker = SnapshotTracker()
        count = nil
        rosterRestricted = false
        forms = []
        formID = nil
        target = nil
        productID = nil
        products = []
        productStatus = nil
        productTracker = SnapshotTracker()
        productCatalogueAt = nil
        capacityState = .idle
        celebration = nil
        lastUpdate = nil
        message = nil
        demoParticipants = []
        demoSelections = []
        selectedOccasion = nil
    }
}
