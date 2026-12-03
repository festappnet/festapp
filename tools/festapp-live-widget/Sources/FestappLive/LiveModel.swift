import FestappLiveCore
import SwiftUI

@MainActor
final class LiveModel: ObservableObject {
    enum Status: Equatable {
        case demo, authorizing, connecting, chooseOccasion, live, stale, disconnected
    }

    enum CapacityState: Equatable { case idle, current, stale, unavailable }

    struct Celebration: Identifiable, Equatable {
        struct Detail: Equatable {
            let name: String?
            let product: String?

            var text: String? {
                let components = [name, product.map { "Extra produkt · \($0)" }].compactMap { $0 }
                return components.isEmpty ? nil : components.joined(separator: " · ")
            }
        }

        let id: UUID
        let count: Int
        let details: [Detail]
        let hasTickets: Bool

        var headline: String {
            if hasTickets {
                if count == 1 { return "Byla objednána nová vstupenka" }
                if (2...4).contains(count) { return "Byly objednány \(count) nové vstupenky" }
                return "Bylo objednáno \(count) nových vstupenek"
            }
            if count == 1 { return "Byl přihlášen nový účastník" }
            if (2...4).contains(count) { return "Přibyli \(count) noví účastníci" }
            return "Přibylo \(count) nových účastníků"
        }

        init(id: UUID = UUID(), count: Int, details: [Detail] = [], hasTickets: Bool = false) {
            self.id = id
            self.count = count
            self.details = details
            self.hasTickets = hasTickets
        }
    }

    @Published private(set) var status = Status.demo
    @Published private(set) var title = "Letní slavnost"
    @Published private(set) var count: Int?
    @Published private(set) var checkoutCount: Int?
    @Published private(set) var hasTickets: Bool?
    @Published private(set) var checkoutLastUpdate: Date?
    @Published private(set) var rosterAlerts = false
    @Published var demoHasTickets = false {
        didSet { if status == .demo { hasTickets = demoHasTickets } }
    }
    var visibleCount: Int? { checkoutCount ?? count }
    var visibleLastUpdate: Date? { checkoutCount == nil ? lastUpdate : checkoutLastUpdate }
    var visibleCountTitle: String {
        if checkoutCount != nil && hasTickets == true { return "Objednané vstupenky" }
        if rosterRestricted && checkoutCount == nil { return "Seznam účastníků není zpřístupněn" }
        return "Přihlášení účastníci"
    }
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
    @Published var nameStyle: ParticipantNameStyle {
        didSet {
            guard nameStyle != oldValue else { return }
            settings.set(nameStyle.rawValue, forKey: "participantNameStyle")
            if let celebration {
                self.celebration = Celebration(id: celebration.id, count: celebration.count,
                                               details: celebration.details.map { .init(name: nil, product: $0.product) },
                                               hasTickets: celebration.hasTickets)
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
    private var checkoutTracker = SnapshotTracker()
    private var productCatalogueAt: Date?
    private var work: Task<Void, Never>?
    private var refreshSleep: Task<Void, Never>?
    private var celebrationTimeout: Task<Void, Never>?
    private var demoParticipants: [Participant] = []

    init(settings: UserDefaults = .standard, store: ConnectionStore = ConnectionStore()) {
        self.settings = settings
        self.store = store
        nameStyle = settings.string(forKey: "participantNameStyle").flatMap(ParticipantNameStyle.init(rawValue:)) ?? .hidden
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
        _ = apply(demoParticipants)
        checkoutCount = demoParticipants.count
        hasTickets = demoHasTickets
        updateDemoCapacity()
        products = [RegistrationProduct(id: 1, title: "Bezplatný workshop")]
    }

    func addDemoParticipant() {
        guard status == .demo else { return }
        let demoNames = [("Eliška", "Nováková"), ("Matěj", "Veselý"), ("Tereza", "Dvořáková"), ("Adam", "Procházka")]
        let person = demoNames[(demoParticipants.count - 24) % demoNames.count]
        let name = nameStyle.format(givenName: person.0, surname: person.1)
        demoParticipants.append(Participant(id: "demo-\(demoParticipants.count + 1)", createdAt: "", name: name))
        let change = apply(demoParticipants)
        checkoutCount = demoParticipants.count
        updateDemoCapacity()
        let product = rosterAlerts ? nil : products.first(where: { $0.id == productID })?.title
        celebrate(count: change.arrivals.count, details: [.init(name: name, product: product)], hasTickets: demoHasTickets && !rosterAlerts)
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
        rosterAlerts = settings.bool(forKey: "rosterAlerts.\(occasion.id)")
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
        var rosterChange: SnapshotChange?
        do {
            let style = nameStyle
            let participants = try await api.participants(for: occasion.id, nameStyle: style)
            try Task.checkCancellation()
            rosterRestricted = false
            status = .live
            message = nil
            rosterChange = apply(style == nameStyle ? participants : participants.map { Participant(id: $0.id, createdAt: $0.createdAt) })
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
            let previousCheckoutUpdate = checkoutLastUpdate
            do {
                try await updateCheckoutNotifications(api, occasion: occasion)
                if rosterAlerts, let rosterChange { announceRoster(rosterChange) }
            } catch {
                guard !Task.isCancelled else { return nil }
                let checkoutWasRefreshed = checkoutLastUpdate != previousCheckoutUpdate
                switch error as? FestappFailure {
                case .expired:
                    accountExpired(error.localizedDescription)
                    return nil
                case .permission:
                    if !checkoutWasRefreshed {
                        checkoutCount = nil
                        checkoutLastUpdate = nil
                        hasTickets = nil
                        checkoutTracker = SnapshotTracker()
                    }
                    products = []
                    productStatus = "Objednávky a výběry produktů nejsou zpřístupněné."
                    productCatalogueAt = Date()
                    if (rosterAlerts || !checkoutWasRefreshed), let rosterChange { announceRoster(rosterChange) }
                case .rateLimited(let seconds):
                    productStatus = error.localizedDescription
                    delay = seconds
                    if !checkoutWasRefreshed, checkoutCount != nil { status = .stale; message = error.localizedDescription }
                default:
                    productStatus = "Objednávky se nepodařilo načíst. Widget načtení zopakuje."
                    if !checkoutWasRefreshed, checkoutCount != nil { status = .stale; message = error.localizedDescription }
                }
            }
            await persist(api, eventID: occasion.id)
        }
        return Task.isCancelled ? nil : delay
    }

    func chooseRosterAlerts(_ roster: Bool) {
        guard selectedOccasion != nil || status == .demo else { return }
        rosterAlerts = roster
        if let occasion = selectedOccasion { settings.set(roster, forKey: "rosterAlerts.\(occasion.id)") }
        refresh()
    }

    func chooseExtraProduct(_ id: Int64?) {
        guard selectedOccasion != nil || status == .demo else { return }
        productID = id
        if let occasion = selectedOccasion { settings.set(id.map(String.init), forKey: "celebrationProduct.\(occasion.id)") }
        refresh()
    }

    private func updateCheckoutNotifications(_ api: FestappAPI, occasion: FestappOccasion) async throws {
        if productCatalogueAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
            do {
                products = try await api.registrationProducts(for: occasion.id)
                productCatalogueAt = Date()
                productStatus = nil
            } catch let failure as FestappFailure where failure == .expired {
                throw failure
            } catch {
                try Task.checkCancellation()
                productStatus = "Seznam extra produktů se nepodařilo obnovit."
            }
        }
        let product = products.first(where: { $0.id == productID })
        if !rosterAlerts && productID != nil && product == nil && productStatus == nil {
            productStatus = "Vybraný extra produkt už není dostupný. Vyberte jiný produkt."
        }
        let style = nameStyle
        let requestedProduct = rosterAlerts ? nil : product
        let requestedNameStyle = rosterAlerts ? ParticipantNameStyle.hidden : style
        let snapshot: RegistrationSnapshot
        do {
            snapshot = try await api.registrations(for: occasion.id, productID: requestedProduct?.id, nameStyle: requestedNameStyle)
        } catch let failure as FestappFailure where failure == .permission && requestedProduct != nil {
            snapshot = try await api.registrations(for: occasion.id, nameStyle: requestedNameStyle)
            productCatalogueAt = nil
            productStatus = "Sledovaný extra produkt už není dostupný."
        }
        try Task.checkCancellation()
        checkoutCount = snapshot.selectionIDs.count
        checkoutLastUpdate = Date()
        hasTickets = snapshot.hasTickets
        status = .live
        message = nil
        let change = checkoutTracker.update(snapshot.selectionIDs.map { Participant(id: String($0), createdAt: "") })
        guard !rosterAlerts, !change.arrivals.isEmpty else { return }
        let arrivals = Set(change.arrivals.map(\.id))
        let matching = snapshot.selections.filter { arrivals.contains(String($0.id)) }
        let activeProduct = requestedProduct?.id == productID ? requestedProduct : nil
        let details = matching.map { selection in
            Celebration.Detail(name: style == nameStyle ? selection.displayName : nil,
                               product: selection.selectedProduct ? activeProduct?.title : nil)
        }
        celebrate(count: matching.count, details: details, hasTickets: snapshot.hasTickets)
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

    private func apply(_ participants: [Participant]) -> SnapshotChange {
        let change = tracker.update(participants)
        count = change.count
        lastUpdate = Date()
        return change
    }

    private func announceRoster(_ change: SnapshotChange) {
        guard !change.arrivals.isEmpty else { return }
        celebrate(count: change.arrivals.count, details: change.arrivals.map { .init(name: $0.name, product: nil) })
    }

    private func celebrate(count: Int, details: [Celebration.Detail], hasTickets: Bool = false) {
        celebrationTimeout?.cancel()
        let extras = details.filter { $0.product != nil }
        let named = details.filter { $0.product == nil && $0.name != nil }
        celebration = Celebration(count: count, details: Array((extras + named).prefix(3)), hasTickets: hasTickets)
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
        rosterAlerts = false
        checkoutTracker = SnapshotTracker()
        checkoutCount = nil
        checkoutLastUpdate = nil
        hasTickets = nil
        forms = []
        formID = nil
        target = nil
        productID = nil
        products = []
        productStatus = nil
        productCatalogueAt = nil
        capacityState = .idle
        celebration = nil
        lastUpdate = nil
        message = nil
        demoParticipants = []
        selectedOccasion = nil
    }
}
