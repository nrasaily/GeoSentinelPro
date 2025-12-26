import Foundation
import CoreLocation
import Combine

@MainActor
final class GeoVM: NSObject, ObservableObject {
    
    @Published var regions: [GeoRegion] = []
    // MARK: - Region CRUD
    func addRegion(_ r: GeoRegion) {
        regions.append(r)
        presence[r.id] = RegionRuntimeState()
        save()
        Task { await updateMonitoringMode() }
        log("Added region: \(r.name) (\(Int(r.radius)) m).")
    }
    
    func updateRegion(_ r: GeoRegion) {
        guard let idx = regions.firstIndex(where: { $0.id == r.id }) else { return }
        regions[idx] = r
        save()
        Task { await updateMonitoringMode() }
        log("Updated region: \(r.name).")
    }
    
    func deleteRegion(_ id: UUID) {
        if let idx = regions.firstIndex(where: { $0.id == id }) {
            let r = regions.remove(at: idx)
            presence[id] = nil
            save()
            Task { await updateMonitoringMode() }
            log("Deleted region: \(r.name).")
        }
    }
    
    @Published var settings = GeoSettings()
    @Published var authStatusDescription: String = "Unknown"
    @Published var preciseEnabled: Bool = true
    @Published var logs: [LogEntry] = []
    @Published var presence: [UUID: RegionRuntimeState] = [:]
    
    private var timers: [UUID: Task<Void, Never>] = [:] //
    private var exitTimers: [UUID: Task<Void, Never>] = [:]
    private var cancellables: Set<AnyCancellable> = []
    
    private let location = LocationService.shared
    
    
    override init() {
        super.init()
        location.delegate = self
        NotificationCenter.default.addObserver(forName: .gsSnooze15, object: nil, queue: .main) { [weak self] n in
            guard let idStr = n.object as? String, let uuid = UUID(uuidString: idStr) else { return }
            Task { @MainActor in
                self?.snooze(regionID: uuid, minutes: 15)
            }
        }
        NotificationCenter.default.addObserver(forName: .gsDone, object: nil, queue: .main) { [weak self] n in
            guard let idStr = n.object as? String, let uuid = UUID(uuidString: idStr) else { return }
            Task {@MainActor in
                self?.log("DONE tapped for region \(uuid).")
            }
        }
    }
    
    func log(_ message: String) {
        logs.insert(LogEntry(message: message), at: 0)
        Persistence.save(logs, key: StoreKeys.logs)
    }
    
    func snooze(regionID: UUID, minutes: Int){
        var st = state(for: regionID)
        st.snoozedUntil = Calendar.current.date(byAdding: .minute, value: minutes, to: Date())
        setState(st, for: regionID)
        log("Snoozing region \(regionID) for \(minutes) minutes.")
    }
    
//    func snooze(_ id: UUID, minutes: Int) {
//        var s = state(for: id)
//        s.snoozedUntil = 15minutes.addingTimeInterval(minutes)
//        setState(s, for: id)
//    }
    
    func bootstrap() async {
        regions = Persistence.load([GeoRegion].self, key: StoreKeys.regions, default: [])
        settings = Persistence.load(GeoSettings.self, key: StoreKeys.settings, default: GeoSettings())
        presence = Persistence.load([UUID: RegionRuntimeState].self, key: StoreKeys.runtime, default: [:])
        
        await updateMonitoringMode()
        log("Bootstrap complete. Regions: \(regions.count). Mode: \(settings.batteryMode.title).")
        requestAuthIfNeeded()
    }
    
    func requestAuthIfNeeded() {
        location.requestWhenInUse()
    }
    
    func upgradeToAlways() {
        location.requestAlways()
    }
    
    func save() {
        Persistence.save(regions, key: StoreKeys.regions)
        Persistence.save(settings, key: StoreKeys.settings)
        Persistence.save(presence, key: StoreKeys.runtime)
    }
    
    func toggleEnabled(_ id: UUID) {
        guard let idx = regions.firstIndex(where: { $0.id == id }) else { return }
        regions[idx].enabled.toggle()
        save()
        Task { await updateMonitoringMode() }
        log("Toggled \(regions[idx].name) to \(regions[idx].enabled ? "enabled" : "disabled").")
    }
    
    func toggleBatteryMode() {
        settings.batteryMode = settings.batteryMode == .saver ? .highFidelity : .saver
        save()
        Task { await updateMonitoringMode() }
        log("Battery mode: \(settings.batteryMode.title).")
    }
    
    // MARK: - Monitoring Strategy
    func updateMonitoringMode() async {
        // Stop all first
        for r in location.monitoredRegions() {
            if let c = r as? CLCircularRegion { location.stopMonitoring(region: c) }
        }
        location.stopSignificant()
        location.stopVisits()
        
        // Determine which regions to monitor (≤20)
        let enabled = regions.filter { $0.enabled }
        let capped = Array(enabled.prefix(min(settings.maxMonitored, 20)))
        for r in capped {
            let region = CLCircularRegion(center: CLLocationCoordinate2D(latitude: r.latitude, longitude: r.longitude),
                                          radius: clampRadius(r.radius),
                                          identifier: r.id.uuidString)
            region.notifyOnEntry = r.notifyOnEntry
            region.notifyOnExit = r.notifyOnExit
            location.startMonitoring(region: region)
        }
        
        switch settings.batteryMode {
        case .saver:
            location.startSignificant()
            location.startVisits()
        case .highFidelity:
            break
        }
    }
    
    private func clampRadius(_ rad: Double) -> Double {
        if rad < 50 {
            log("Warning: radius \(Int(rad))m is small—GPS jitter may cause noise. Clamped to 50 m.")
            return 50
        }
        if rad > 2000 {
            log("Warning: radius \(Int(rad))m exceeds 2000—clamped to 2000 m.")
            return 2000
        }
        return rad
    }
    
    // MARK: - Event Handling
    private func state(for id: UUID) -> RegionRuntimeState {
        presence[id] ?? RegionRuntimeState()
    }
    private func setState(_ s: RegionRuntimeState, for id: UUID) {
        presence[id] = s
        save()
    }
    
    private func isSnoozed(_ id: UUID) -> Bool {
        if let until = presence[id]?.snoozedUntil { return until > Date() }
        return false
    }
    
    // private var timers: [UUID: Task<Void, Never>] = [:] //
    // @Published var presence: [UUID: RegionRuntimeState]
    func handleEnterRaw(id: UUID) {
        // TODO: Start a dwell timer of `settings.dwellSeconds`.
        timers[id]?.cancel()
        timers.removeValue(forKey: id)
        // Record a RAW ENTER timestamp in `presence[id]`.
        var state = state(for: id)
        state.lastEnterRaw = Date()
        setState(state, for: id)
        // After the delay, call `confirmEnter(id:)` **iff** still inside / not snoozed.
        log("TODO: RAW ENTER received for \(id). Start dwell \(settings.dwellSeconds).")
        timers[id] = Task {
            try? await Task.sleep(nanoseconds: UInt64(settings.dwellSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard !isSnoozed(id) else {
                log("ENTER igmored (snoozed) for \(id).")
                return
            }
        }
        let current = self.state(for: id)
        guard current.presence == .inside else {
            log("Enter cancelled - user left early for \(id).")
            return
        }
        confirmEnter(id: id)
        
    }
    private func confirmEnter(id: UUID) {
        var state = state(for: id)
        state.presence = .inside
        setState(state, for: id)
        log("CONFIRMED ENTER for \(id).")

        if let region = regions.first(where: { $0.id == id }) {}
                
    }
    
    
}
// MARK: - LocationServiceDelegate
extension GeoVM: LocationServiceDelegate {
    func didChangeAuth(status: CLAuthorizationStatus, precise: Bool) {
        preciseEnabled = precise
        // TODO: Reflect `status` in `authStatusDescription` and log changes.
        location.updateBackgroundMode(for: status)
        authStatusDescription = {
            switch status {
            case .authorizedAlways: return "Always"
            case .authorizedWhenInUse: return "WhenInUse"
            case .denied: return "Denied"
            case .restricted: return "Restricted"
            case .notDetermined: return "NotDetermined"
            @unknown default: return "Unknown"
            }
        }()
        log("TODO: Auth changed. Precise=\(precise)")
    }
    
    func didEnter(region: CLRegion) {
        // TODO: Parse UUID from region.identifier and call handleEnterRaw(id:)
        guard let id = UUID(uuidString: region.identifier) else {
            log("Invalid region identifier: \(region.identifier)")
            return
        }
        log("didEnterRegion fired for \(id).")
        handleEnterRaw(id: id)
    }
    
    func didExit(region: CLRegion) {
        // TODO: Parse UUID from region.identifier and call handleExitRaw(id:)
        guard let id = UUID(uuidString: region.identifier) else {
            log("Invalid region identifier: \(region.identifier)")
            return
        }
        log("didExitRegion fired for \(id).")
        handleEnterRaw(id: id)
    }
    
    func didVisit(_ visit: CLVisit) {
        // Optional: Reconcile state using visits in Saver mode
        let arrival = visit.arrivalDate
        let departure = visit.departureDate
        
        let arrivalText = arrival == .distantPast ? "unknown arrival" : "arrived at \(arrival)"
        let departureText = departure == .distantFuture ? "Still present" : " departed at \(departure)"
        log("Visit: Arrival=\(arrivalText), Departure=\(departureText)")
    }
    
    func didUpdateSignificant(_ location: CLLocation) {
        // Optional: In Saver mode, re-center monitored set if the user moved far
        log("Significant location change: lat=\(location.coordinate.latitude), lon=\(location.coordinate.longitude) received.")
        // refresh moniter at saver mode
        if settings.batteryMode == .saver {
            Task {
                await updateMonitoringMode()
            }
        }
    }
    
    func didFail(_ error: Error) {
        //“Core Location errors are captured and logged to the Debug Console to aid debugging and reliability testing.”
        log("Location error: \(error.localizedDescription)")
    }
    
    func didDetermineState(_ state: CLRegionState, for region: CLRegion) {
        // TODO: Update presence[id] based on state (.inside/.outside/.unknown)
        guard let id = UUID(uuidString: region.identifier) else {
            log("didDetermineState: Invalid region identifier: \(region.identifier) for region.")
            return
        }
        var st = self.state(for: id)
        
        switch state {
        case .inside:
            st.presence = .inside
            log("didDetermineState: inside for \(id) is now.")
                
        case .outside:
            st.presence = .outside
            log("didDetermineState: outside for \(id) is now.")
            
        case .unknown:
            st.presence = .unknown
            log("didDetermineState: unknown for \(id) is now.")
            
        @unknown default:
            st.presence = .unknown
            log("didDetermineState: unknown for \(id) is now.")
        
        }
        setState(st, for: id)
            
        
        
    }
    
    

    
}
