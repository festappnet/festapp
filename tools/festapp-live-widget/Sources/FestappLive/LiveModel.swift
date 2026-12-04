import FestappLiveCore
import SwiftUI

@MainActor
final class LiveModel: ObservableObject {
    enum Status: Equatable {
        case demo, authorizing, connecting, live, stale, disconnected

        var showsConnectionCard: Bool { self == .disconnected || self == .authorizing }
    }

    enum CapacityState: Equatable { case idle, current, stale, unavailable }

    struct Celebration: Identifiable, Equatable {
        enum Source { case roster, checkout }

        let id = UUID()
        var name: String?
        let product: String?
        let source: Source
        let hasTickets: Bool
        let ordinal: Int
        var isPreview = false

        var ordinalLabel: String {
            "\(ordinal). " + (hasTickets ? "vstupenka" : "účastník")
        }

        var headline: String {
            if isPreview { return "Náhled oslavy" }
            return hasTickets ? "Byla objednána nová vstupenka" : "Byl přihlášen nový účastník"
        }
    }

    @Published private(set) var status = Status.disconnected
    @Published private(set) var title = "Propojte akci"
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
    @Published var celebrationDisplayID: String {
        didSet { settings.set(celebrationDisplayID, forKey: "celebrationDisplayID") }
    }
    @Published var celebrationDisplays: [CelebrationDisplay] = []

    var selectedForm: RegistrationForm? { forms.first { $0.id == formID } }
    var effectiveTarget: Int? { selectedForm?.capacity?.effectiveTarget(target) }
    @Published private(set) var lastUpdate: Date?
    @Published private(set) var message: String?
    @Published private(set) var storageNotice: String?
    @Published private(set) var celebration: Celebration?
    @Published private(set) var isConnected = false
    @Published private(set) var canRetryRestore = false
    @Published private(set) var selectedOccasion: FestappOccasion?
    @Published var nameStyle: ParticipantNameStyle {
        didSet {
            guard nameStyle != oldValue else { return }
            settings.set(nameStyle.rawValue, forKey: "participantNameStyle")
            celebration?.name = nil
            for index in pendingCelebrations.indices {
                pendingCelebrations[index].name = nil
            }
        }
    }
    @Published var showCelebrationNote: Bool {
        didSet { settings.set(showCelebrationNote, forKey: "showCelebrationNote") }
    }
    @Published var celebrationNote: String {
        didSet {
            let bounded = String(celebrationNote.prefix(120))
            if bounded != celebrationNote { celebrationNote = bounded }
            settings.set(bounded, forKey: "celebrationNote")
        }
    }
    var visibleCelebrationNote: String? {
        guard showCelebrationNote else { return nil }
        let text = celebrationNote.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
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
    private var watch: Task<String, Error>?
    private var refreshRequested = false
    private let celebrationDuration: Duration
    private var pendingCelebrations: ArraySlice<Celebration> = []
    private var celebrationTimeout: Task<Void, Never>?
    private var demoParticipants: [Participant] = []

    init(settings: UserDefaults = .standard, store: ConnectionStore = ConnectionStore(),
         celebrationDuration: Duration = .seconds(6)) {
        self.settings = settings
        self.store = store
        self.celebrationDuration = celebrationDuration
        nameStyle = settings.string(forKey: "participantNameStyle").flatMap(ParticipantNameStyle.init(rawValue:)) ?? .hidden
        showCapacity = settings.object(forKey: "showCapacity") as? Bool ?? true
        showFreePlaces = settings.bool(forKey: "showFreePlaces")
        fullScreenCelebrations = settings.bool(forKey: "fullScreenCelebrations")
        celebrationDisplayID = settings.string(forKey: "celebrationDisplayID") ?? ""
        alwaysOnTop = settings.object(forKey: "alwaysOnTop") as? Bool ?? true
        showCelebrationNote = settings.bool(forKey: "showCelebrationNote")
        celebrationNote = String((settings.string(forKey: "celebrationNote") ?? "").prefix(120))
    }

    func startDemo() {
        guard !isConnected, status == .disconnected || status == .demo, !canRetryRestore else { return }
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
        _ = apply(demoParticipants)
        checkoutCount = demoParticipants.count
        updateDemoCapacity()
        let product = rosterAlerts ? nil : products.first(where: { $0.id == productID })?.title
        enqueueCelebrations([Celebration(name: name, product: product, source: rosterAlerts ? .roster : .checkout,
                                         hasTickets: demoHasTickets && !rosterAlerts, ordinal: demoParticipants.count)])
    }

    func previewCelebration() {
        guard fullScreenCelebrations, celebration == nil else { return }
        let name = nameStyle.format(givenName: "Eliška", surname: "Nováková")
        enqueueCelebrations([Celebration(name: name, product: nil, source: .checkout,
                                         hasTickets: hasTickets == true,
                                         ordinal: (checkoutCount ?? count ?? 24) + 1, isPreview: true)])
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
        guard status == .disconnected || status == .demo, !canRetryRestore else { return }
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
        guard !isConnected, status == .disconnected else { return }
        let credential: SavedConnection
        do {
            guard let stored = try saved ?? (settings.bool(forKey: "skipConnectionRestore") ? nil : store.read()) else { return }
            credential = stored
        } catch {
            storageNotice = "Klíčenka není dostupná. Propojte akci znovu."
            return
        }
        saved = credential
        authenticate(restoring: credential) { api in
            try await api.restore(refreshToken: credential.refreshToken)
        }
    }

    private func authenticate(restoring: SavedConnection?, action: @escaping (FestappAPI) async throws -> Void) {
        resetTracking()
        status = restoring == nil ? .authorizing : .connecting
        title = restoring == nil ? "Vyberte akci na webu" : "Obnovuji připojení"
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
                status = .connecting
                title = "Ověřuji přístup k akci"
                await persist(api, eventID: restoring?.eventID)
                try Task.checkCancellation()
                let occasion = try await api.connectedOccasion()
                try Task.checkCancellation()
                if let expectedID = restoring?.eventID, expectedID != occasion.id {
                    throw FestappFailure.permission
                }
                await persist(api, eventID: occasion.id)
                try Task.checkCancellation()
                track(occasion, api: api)
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? FestappFailure
                if [.expired, .permission].contains(failure) {
                    forgetAccount()
                    showDisconnected(message: error.localizedDescription)
                    if failure == .permission { await revokeConnection(api) }
                } else {
                    await persist(api, eventID: restoring?.eventID)
                    guard !Task.isCancelled else { return }
                    canRetryRestore = saved != nil
                    showDisconnected(message: error.localizedDescription)
                }
            }
        }
    }

    func track(_ occasion: FestappOccasion, api: FestappAPI) {
        self.api = api
        isConnected = true
        title = occasion.title
        selectedOccasion = occasion
        productID = settings.string(forKey: "celebrationProduct.\(occasion.id)").flatMap { Int64($0) }
        rosterAlerts = settings.bool(forKey: "rosterAlerts.\(occasion.id)")
        work = Task { await monitor(api, occasion: occasion) }
    }

    private func monitor(_ api: FestappAPI, occasion: FestappOccasion) async {
        let clock = ContinuousClock()
        var revision: String?
        var reconcileAt = clock.now
        var retryWatchAt = clock.now

        while !Task.isCancelled {
            var observed = revision
            if clock.now >= retryWatchAt, revision == nil || (!refreshRequested && clock.now < reconcileAt) {
                let started = clock.now
                let request = Task { [revision] in try await api.registrationRevision(for: occasion.id, after: revision) }
                watch = request
                let result = await request.result
                guard !Task.isCancelled else { return }
                watch = nil
                await persist(api, eventID: occasion.id)
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let value):
                    observed = value
                    if value == revision, !refreshRequested, clock.now < reconcileAt {
                        // Defend against a server returning immediate identical heartbeats.
                        if clock.now - started < .seconds(1) { await pause(for: .seconds(1)) }
                        continue
                    }
                    if value != revision { productCatalogueAt = nil }
                case .failure(let error):
                    if case .rateLimited(let seconds) = error as? FestappFailure {
                        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    }
                    if !request.isCancelled {
                        retryWatchAt = clock.now.advanced(by: .seconds(60))
                        observed = nil
                    }
                }
            }

            guard !Task.isCancelled else { return }
            refreshRequested = false
            guard let result = await fetchSnapshot(api, occasion: occasion) else { return }
            switch result {
            case .current:
                // The revision was observed before every snapshot that acknowledges it.
                revision = observed
                reconcileAt = clock.now.advanced(by: .seconds(60))
                if revision != nil { continue }
            case .retry:
                revision = nil
                retryWatchAt = clock.now.advanced(by: .seconds(60))
            case .rateLimited(let seconds):
                revision = nil
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                continue
            }
            if !refreshRequested { await pause(for: .seconds(15)) }
        }
    }

    private func pause(for duration: Duration) async {
        refreshSleep = Task { _ = try? await Task.sleep(for: duration) }
        await refreshSleep?.value
    }

    func refresh() {
        guard isConnected else { return }
        refreshRequested = true
        watch?.cancel()
        refreshSleep?.cancel()
    }

    func disconnect() {
        let previous = api ?? FestappAPI()
        let savedToken = saved?.refreshToken
        let stoppedWork = work
        resetTracking()
        forgetAccount()
        showDisconnected()
        Task {
            await stoppedWork?.value
            await revokeConnection(previous, savedRefreshToken: savedToken)
        }
    }

    private func revokeConnection(_ api: FestappAPI, savedRefreshToken: String? = nil) async {
        do { try await api.revoke(savedRefreshToken: savedRefreshToken) }
        catch {
            if !isConnected && status == .disconnected {
                message = "Odvolání přístupu se nepodařilo potvrdit. Přístup můžete odebrat ve správě přístupů na webu."
            }
        }
    }

    private enum SnapshotResult: Equatable { case current, retry, rateLimited(Int) }

    private func fetchSnapshot(_ api: FestappAPI, occasion: FestappOccasion) async -> SnapshotResult? {
        var result = SnapshotResult.current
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
                discardCelebrations(from: .roster)
                status = .live
                message = nil
            case .rateLimited(let seconds):
                result = .rateLimited(seconds)
                status = .stale
                message = error.localizedDescription
            default:
                result = .retry
                status = .stale
                message = error.localizedDescription
            }
        }
        await persist(api, eventID: occasion.id)
        guard !Task.isCancelled else { return nil }
        if case .rateLimited = result {
            markCapacityStale()
            return result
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
                    result = .rateLimited(seconds)
                default:
                    result = .retry
                    markCapacityStale()
                }
            }
        }
        await persist(api, eventID: occasion.id)
        guard !Task.isCancelled else { return nil }
        if case .rateLimited = result { return result }
        let previousCheckoutUpdate = checkoutLastUpdate
        do {
            let catalogueCurrent = try await updateCheckoutNotifications(api, occasion: occasion)
            if !catalogueCurrent { result = .retry }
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
                    discardCelebrations(from: .checkout)
                }
                products = []
                productStatus = "Objednávky a výběry produktů nejsou zpřístupněné."
                productCatalogueAt = Date()
                if (rosterAlerts || !checkoutWasRefreshed), let rosterChange { announceRoster(rosterChange) }
            case .rateLimited(let seconds):
                productStatus = error.localizedDescription
                result = .rateLimited(seconds)
                if !checkoutWasRefreshed, checkoutCount != nil { status = .stale; message = error.localizedDescription }
            default:
                result = .retry
                productStatus = "Objednávky se nepodařilo načíst. Widget načtení zopakuje."
                if !checkoutWasRefreshed, checkoutCount != nil { status = .stale; message = error.localizedDescription }
            }
        }
        await persist(api, eventID: occasion.id)
        return Task.isCancelled ? nil : result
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

    private func updateCheckoutNotifications(_ api: FestappAPI, occasion: FestappOccasion) async throws -> Bool {
        var catalogueCurrent = true
        if productCatalogueAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
            do {
                let catalogue = try await api.registrationProducts(for: occasion.id)
                try Task.checkCancellation()
                products = catalogue
                productCatalogueAt = Date()
                productStatus = nil
            } catch FestappFailure.expired {
                throw FestappFailure.expired
            } catch FestappFailure.rateLimited(let seconds) {
                throw FestappFailure.rateLimited(seconds: seconds)
            } catch {
                try Task.checkCancellation()
                catalogueCurrent = false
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
        guard !rosterAlerts, !change.arrivals.isEmpty else { return catalogueCurrent }
        let arrivals = Set(change.arrivals.map(\.id))
        let activeProduct = requestedProduct?.id == productID ? requestedProduct : nil
        enqueueCelebrations(snapshot.selections.enumerated().compactMap { index, selection in
            guard arrivals.contains(String(selection.id)) else { return nil }
            return Celebration(name: style == nameStyle ? selection.displayName : nil,
                               product: selection.selectedProduct ? activeProduct?.title : nil,
                               source: .checkout, hasTickets: snapshot.hasTickets, ordinal: index + 1)
        })
        return catalogueCurrent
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
        title = "Propojte akci"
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
        saved = credential
        do {
            try store.write(credential)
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
        enqueueCelebrations(change.arrivals.enumerated().map { index, participant in
            Celebration(name: participant.name, product: nil, source: .roster,
                        hasTickets: false, ordinal: change.count - index)
        })
    }

    private func enqueueCelebrations(_ arrivals: [Celebration]) {
        guard !arrivals.isEmpty else { return }
        pendingCelebrations.append(contentsOf: arrivals)
        if celebrationTimeout == nil { presentNextCelebration() }
    }

    private func presentNextCelebration() {
        guard let next = pendingCelebrations.popFirst() else {
            pendingCelebrations = []
            celebrationTimeout = nil
            celebration = nil
            return
        }
        celebration = next
        celebrationTimeout = Task { [weak self, celebrationDuration] in
            do { try await SuspendingClock().sleep(for: celebrationDuration) }
            catch { return }
            self?.presentNextCelebration()
        }
    }

    private func discardCelebrations(from source: Celebration.Source) {
        pendingCelebrations.removeAll { $0.source == source }
        guard celebration?.source == source else { return }
        celebrationTimeout?.cancel()
        presentNextCelebration()
    }

    private func resetTracking() {
        work?.cancel()
        work = nil
        watch?.cancel()
        watch = nil
        refreshRequested = false
        refreshSleep?.cancel()
        refreshSleep = nil
        celebrationTimeout?.cancel()
        celebrationTimeout = nil
        pendingCelebrations = []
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
