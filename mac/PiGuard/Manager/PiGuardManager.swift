//
//  PiGuardManager.swift
//  PiGuard
//
//  Created by Brad Root on 5/20/20.
//  Copyright © 2020 Brad Root. All rights reserved.
//
//  This Source Code Form is subject to the terms of the Mozilla Public
//  License, v. 2.0. If a copy of the MPL was not distributed with this
//  file, You can obtain one at http://mozilla.org/MPL/2.0/.

import Foundation
import WidgetKit

protocol PiGuardManagerDelegate: AnyObject {
    func updateNetwork(_ network: PiholeNetworkOverview)
}

class PiGuardManager: NSObject {
    private var piholes: [String: Pihole] = [:]

    private var networkOverview: PiholeNetworkOverview {
        didSet {
            delegate?.updateNetwork(networkOverview)
        }
    }

    private var timer: Timer?
    private var syncTimer: Timer?
    private var updateInterval: TimeInterval
    private var lastSnapshot: WidgetSnapshot?
    private var lastPublishedStatus: PiholeNetworkStatus?
    private var lastWidgetReload: Date?
    private var lastTopListsWereEmpty: Bool = true
    private var cachedTopBlocked: [String] = []
    private var cachedTopQueries: [String] = []
    private var snapshotRequestObserver: Any?
    private let operationQueue: OperationQueue = OperationQueue()
    /// Bumped whenever connections are rebuilt so in-flight polls started
    /// against the previous server set can't write stale servers back.
    private var connectionGeneration: Int = 0
    private let syncQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "com.foosmith.PiGuard.syncQueue"
        return q
    }()

    override init() {
        Log.useEmoji = true

        operationQueue.maxConcurrentOperationCount = 1

        updateInterval = TimeInterval(Preferences.standard.pollingRate)

        networkOverview = PiholeNetworkOverview(
            networkStatus: .initializing,
            canBeManaged: false,
            totalQueriesToday: 0,
            adsBlockedToday: 0,
            adsPercentageToday: 0.0,
            averageBlocklist: 0,
            piholes: [:]
        )
        super.init()

        applyLoggingPreference()

        delegate?.updateNetwork(networkOverview)

        // Respond immediately when the widget extension asks for the current snapshot.
        snapshotRequestObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(WidgetSnapshotStore.snapshotRequestNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, let snapshot = self.lastSnapshot else { return }
            var userInfo: [String: Any]? = nil
            if let data = try? JSONEncoder().encode(snapshot),
               let json = String(data: data, encoding: .utf8) {
                userInfo = ["json": json]
            }
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name(WidgetSnapshotStore.distributedNotificationName),
                object: Bundle.main.bundleIdentifier,
                userInfo: userInfo,
                deliverImmediately: true
            )
        }

        loadConnections()
    }

    // MARK: - Public Variables and Functions

    weak var delegate: PiGuardManagerDelegate?

    let diagnosisMessageMonitor = DiagnosisMessageMonitor()

    let serverUpdateMonitor = ServerUpdateMonitor()

    func loadConnections(_ connections: [PiholeConnectionV4]? = nil) {
        createPiholes(connections ?? Preferences.standard.piholes)
    }

    func updateGravityOnNetwork() {
        Log.debug("Manager: Update Gravity requested")
        NotificationCenter.default.post(name: .piGuardGravityBegan, object: nil)
        let targets = Array(piholes.values)
        Task {
            var updated: [String] = []
            var failures: [String] = []
            for pihole in targets {
                do {
                    if let api6 = pihole.api6 {
                        try await api6.triggerGravityUpdate()
                        Log.debug("Manager: Gravity update finished for \(pihole.identifier)")
                        updated.append(pihole.displayName)
                    } else if let apiAdguard = pihole.apiAdguard {
                        try await apiAdguard.refreshFilters()
                        Log.debug("Manager: Filter refresh finished for \(pihole.identifier)")
                        updated.append(pihole.displayName)
                    }
                } catch {
                    Log.error("Manager: Failed to refresh filters for \(pihole.identifier): \(error)")
                    failures.append("\(pihole.displayName): \(Pihole6API.describe(error))")
                }
            }
            let result = GravityUpdateResult(updated: updated, failures: failures)
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .piGuardGravityEnded,
                    object: nil,
                    userInfo: [GravityUpdateResult.userInfoKey: result]
                )
            }
        }
    }

    func applyLoggingPreference() {
        if Preferences.standard.enableLogging {
            Log.logLevel = .debug
            Log.startFileLogging()
        } else {
            Log.logLevel = .off
            Log.stopFileLogging()
        }
    }

    func setPollingRate(to seconds: Int) {
        let newPollingRate = TimeInterval(seconds)
        if newPollingRate != updateInterval {
            Log.debug("Changed polling rate to: \(seconds)")
            updateInterval = newPollingRate
            startTimer()
        }
    }

    func syncNow() {
        Log.debug("Manager: Sync Now requested")
        NotificationCenter.default.post(name: .piGuardSyncBegan, object: nil)
        let operation = SyncPrimarySecondaryOperation()
        operation.completionBlock = {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .piGuardSyncEnded, object: nil)
            }
        }
        syncQueue.addOperation(operation)
    }

    func restartSyncTimer() {
        syncTimer?.invalidate()
        syncTimer = nil

        guard Preferences.standard.syncEnabled else {
            Log.debug("Manager: Sync disabled, no sync timer started")
            return
        }

        let intervalSeconds = TimeInterval(Preferences.standard.syncIntervalMinutes * 60)
        Log.debug("Manager: Starting sync timer with interval \(Preferences.standard.syncIntervalMinutes) minutes")
        let newTimer = Timer(timeInterval: intervalSeconds, target: self, selector: #selector(timedSync), userInfo: nil, repeats: true)
        newTimer.tolerance = 5.0
        RunLoop.main.add(newTimer, forMode: .common)
        syncTimer = newTimer
    }

    @objc private func timedSync() {
        guard Preferences.standard.syncEnabled else { return }
        Log.debug("Manager: Timed sync triggered")
        syncNow()
    }

    // Enable / Disable Pi-hole(s)

    func toggleNetwork() {
        if networkStatus() == .enabled || networkStatus() == .partiallyEnabled {
            disableNetwork()
        } else if networkStatus() == .disabled {
            enableNetwork()
        }
    }

    func disableNetwork(seconds: Int? = nil) {
        stopTimer()

        let completionOperation = BlockOperation {
            self.updatePiholes()
            self.startTimer()
        }
        piholes.values.forEach { pihole in
            let operation = ChangePiholeStatusOperation(pihole: pihole, status: .disable, seconds: seconds)
            completionOperation.addDependency(operation)
            operationQueue.addOperation(operation)
        }
        operationQueue.addOperation(completionOperation)
    }

    func enableNetwork() {
        stopTimer()

        let completionOperation = BlockOperation {
            self.updatePiholes()
            self.startTimer()
        }
        piholes.values.forEach { pihole in
            let operation = ChangePiholeStatusOperation(pihole: pihole, status: .enable)
            completionOperation.addDependency(operation)
            operationQueue.addOperation(operation)
        }
        operationQueue.addOperation(completionOperation)
    }

    // MARK: - Private Functions

    // MARK: Timer

    private func startTimer() {
        stopTimer()

        let newTimer = Timer(timeInterval: updateInterval, target: self, selector: #selector(updatePiholes), userInfo: nil, repeats: true)
        newTimer.tolerance = 0.2
        RunLoop.main.add(newTimer, forMode: .common)

        timer = newTimer

        Log.debug("Manager: Timer Started")
    }

    private func stopTimer() {
        if let existingTimer = timer {
            Log.debug("Manager: Timer Stopped")
            existingTimer.invalidate()
            timer = nil
        }
    }

    // MARK: Data Updates

    private func createNewNetwork() {
        networkOverview = PiholeNetworkOverview(
            networkStatus: .initializing,
            canBeManaged: false,
            totalQueriesToday: 0,
            adsBlockedToday: 0,
            adsPercentageToday: 0.0,
            averageBlocklist: 0,
            piholes: [:]
        )
    }

    private func createPiholes(_ connections: [PiholeConnectionV4]) {
        Log.debug("Manager: Updating Connections")

        stopTimer()
        connectionGeneration += 1
        operationQueue.cancelAllOperations()
        piholes.removeAll()
        createNewNetwork()

        let activeConnections = connections.filter { $0.isEnabled }
        for connection in activeConnections {
            Log.debug("Manager: Updating Connection: \(connection.hostname)")
            switch connection.backendType {
            case .piholeV6:
                let api = Pihole6API(connection: connection)
                piholes[api.identifier] = Pihole(
                    api: nil,
                    api6: api,
                    apiAdguard: nil,
                    identifier: api.identifier,
                    online: false,
                    summary: nil,
                    canBeManaged: nil,
                    enabled: nil,
                    backendType: .piholeV6
                )
            case .piholeV5:
                let api = PiholeAPI(connection: connection)
                piholes[api.identifier] = Pihole(
                    api: api,
                    api6: nil,
                    apiAdguard: nil,
                    identifier: api.identifier,
                    online: false,
                    summary: nil,
                    canBeManaged: nil,
                    enabled: nil,
                    backendType: .piholeV5
                )
            case .adguardHome:
                let api = AdGuardHomeAPI(connection: connection)
                piholes[api.identifier] = Pihole(
                    api: nil,
                    api6: nil,
                    apiAdguard: api,
                    identifier: api.identifier,
                    online: false,
                    summary: nil,
                    canBeManaged: nil,
                    enabled: nil,
                    backendType: .adguardHome
                )
            }
        }

        updatePiholes()

        startTimer()
    }

    @objc private func updatePiholes() {
        Log.debug("Manager: Updating Pi-holes")

        var legacyOperations: [UpdatePiholeOperation] = []
        var v6Operations: [UpdatePiholeV6Operation] = []
        var adguardOperations: [UpdateAdGuardHomeOperation] = []

        for pihole in piholes.values {
            switch pihole.backendType {
            case .piholeV6:
                Log.debug("Creating operation for \(pihole.identifier)")
                let operation = UpdatePiholeV6Operation(pihole)
                v6Operations.append(operation)
            case .piholeV5:
                Log.debug("Creating operation for \(pihole.identifier)")
                let operation = UpdatePiholeOperation(pihole)
                legacyOperations.append(operation)
            case .adguardHome:
                Log.debug("Creating operation for \(pihole.identifier)")
                let operation = UpdateAdGuardHomeOperation(pihole)
                adguardOperations.append(operation)
            }
        }

        let generation = connectionGeneration
        let completionOperation = BlockOperation { [weak self, legacyOperations, v6Operations, adguardOperations] in
            guard let self else { return }
            // Connections were edited while this poll was running — its
            // results belong to the old server set, so discard them.
            guard generation == self.connectionGeneration else {
                Log.debug("Manager: Discarding poll results from stale connection set")
                return
            }

            let updated: [Pihole] = legacyOperations.map(\.pihole)
                + v6Operations.map(\.pihole)
                + adguardOperations.map(\.pihole)
            for pihole in updated where self.piholes[pihole.identifier] != nil {
                self.piholes[pihole.identifier] = pihole
            }

            self.updateNetworkOverview()
        }

        for operation in legacyOperations {
            completionOperation.addDependency(operation)
            operationQueue.addOperation(operation)
        }
        for operation in v6Operations {
            completionOperation.addDependency(operation)
            operationQueue.addOperation(operation)
        }
        for operation in adguardOperations {
            completionOperation.addDependency(operation)
            operationQueue.addOperation(operation)
        }

        operationQueue.addOperation(completionOperation)
    }

    private func updateNetworkOverview() {
        Log.debug("Updating Network Overview")

        let newOverview = PiholeNetworkOverview(
            networkStatus: networkStatus(),
            canBeManaged: canManage(),
            totalQueriesToday: networkTotalQueries(),
            adsBlockedToday: networkBlockedQueries(),
            adsPercentageToday: networkPercentageBlocked(),
            averageBlocklist: networkBlocklist(),
            piholes: piholes
        )
        networkOverview = newOverview

        publishSnapshot(for: newOverview)
        refreshTopListsSnapshot(for: Array(newOverview.piholes.values))
        diagnosisMessageMonitor.checkIfDue(piholes: Array(newOverview.piholes.values))
        serverUpdateMonitor.checkIfDue(piholes: Array(newOverview.piholes.values))
    }

    private func publishSnapshot(for overview: PiholeNetworkOverview) {
        let snapshot = WidgetSnapshot(
            from: overview,
            topBlocked: cachedTopBlocked,
            topQueries: cachedTopQueries
        )
        lastSnapshot = snapshot
        WidgetSnapshotStore.write(snapshot)
        Log.debug("publishSnapshot: wrote snapshot, status=\(overview.networkStatus)")

        // Broadcast via distributed notification as a fallback so the widget
        // extension can cache the data even if it cannot read the App Group file.
        if let data = try? JSONEncoder().encode(snapshot),
           let json = String(data: data, encoding: .utf8) {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name(WidgetSnapshotStore.distributedNotificationName),
                object: Bundle.main.bundleIdentifier,
                userInfo: ["json": json],
                deliverImmediately: true
            )
            Log.debug("publishSnapshot: posted DistributedNotification (\(json.count) bytes)")
        }

        // Only ask WidgetKit to reload on meaningful changes to avoid exhausting
        // the widget's refresh budget (called every 3 s otherwise). A periodic
        // fallback also reloads at least every 15 min so the widget can't get
        // stuck showing a stale entry when the status holds steady (e.g. after
        // recovering from an offline period without a further status change).
        let currentStatus = overview.networkStatus
        let topListsNowEmpty = snapshot.topBlocked.isEmpty && snapshot.topQueries.isEmpty
        let topListsJustPopulated = lastTopListsWereEmpty && !topListsNowEmpty
        let periodicReloadDue = lastWidgetReload.map { Date().timeIntervalSince($0) >= 900 } ?? true

        if currentStatus != lastPublishedStatus || topListsJustPopulated || periodicReloadDue {
            Log.debug("publishSnapshot: reloading widget — status=\(currentStatus) topListsJustPopulated=\(topListsJustPopulated) periodic=\(periodicReloadDue)")
            lastPublishedStatus = currentStatus
            lastTopListsWereEmpty = topListsNowEmpty
            lastWidgetReload = Date()
            WidgetCenter.shared.reloadAllTimelines()
        } else {
            lastTopListsWereEmpty = topListsNowEmpty
        }
    }

    private func refreshTopListsSnapshot(for piholes: [Pihole]) {
        Task { [weak self] in
            guard let self else { return }

            async let topBlocked = self.fetchTopBlocked(from: piholes)
            async let topQueries = self.fetchTopQueries(from: piholes)

            self.cachedTopBlocked = await topBlocked
            self.cachedTopQueries = await topQueries
            self.publishSnapshot(for: self.networkOverview)
        }
    }

    private func fetchTopBlocked(from piholes: [Pihole]) async -> [String] {
        var countsByDomain: [String: Int] = [:]

        await withTaskGroup(of: [TopItem].self) { group in
            for pihole in piholes {
                group.addTask {
                    if let api = pihole.api {
                        return await api.fetchTopBlocked()
                    }
                    if let api6 = pihole.api6 {
                        return await api6.fetchTopBlocked()
                    }
                    if let apiAdguard = pihole.apiAdguard {
                        return await apiAdguard.fetchTopBlocked()
                    }
                    return []
                }
            }

            for await items in group {
                for item in items {
                    countsByDomain[item.name, default: 0] += item.count
                }
            }
        }

        return countsByDomain
            .sorted {
                if $0.value == $1.value {
                    return $0.key < $1.key
                }
                return $0.value > $1.value
            }
            .prefix(5)
            .map(\.key)
    }

    private func fetchTopQueries(from piholes: [Pihole]) async -> [String] {
        var countsByDomain: [String: Int] = [:]

        await withTaskGroup(of: [TopItem].self) { group in
            for pihole in piholes {
                group.addTask {
                    if let api = pihole.api {
                        return await api.fetchTopQueries()
                    }
                    if let api6 = pihole.api6 {
                        return await api6.fetchTopQueries()
                    }
                    if let apiAdguard = pihole.apiAdguard {
                        return await apiAdguard.fetchTopQueries()
                    }
                    return []
                }
            }

            for await items in group {
                for item in items {
                    countsByDomain[item.name, default: 0] += item.count
                }
            }
        }

        return countsByDomain
            .sorted {
                if $0.value == $1.value {
                    return $0.key < $1.key
                }
                return $0.value > $1.value
            }
            .prefix(5)
            .map(\.key)
    }

    private func networkTotalQueries() -> Int {
        var queries: Int = 0
        piholes.values.forEach {
            queries += $0.summary?.dnsQueriesToday ?? 0
        }
        return queries
    }

    private func networkBlockedQueries() -> Int {
        var queries: Int = 0
        piholes.values.forEach {
            queries += $0.summary?.adsBlockedToday ?? 0
        }
        return queries
    }

    private func networkPercentageBlocked() -> Double {
        let totalQueries = networkTotalQueries()
        let blockedQueries = networkBlockedQueries()
        if totalQueries == 0 {
            return 0.0
        }
        return Double(blockedQueries) / Double(totalQueries) * 100.0
    }

    private func networkBlocklist() -> Int {
        var blocklistCounts: [Int] = []
        piholes.values.forEach {
            blocklistCounts.append($0.summary?.domainsBeingBlocked ?? 0)
        }
        return blocklistCounts.average()
    }

    private func networkStatus() -> PiholeNetworkStatus {
        var summaries: [PiholeAPISummary] = []
        piholes.values.forEach {
            if let summary = $0.summary { summaries.append(summary) }
        }

        if piholes.isEmpty {
            return .noneSet
        } else if summaries.isEmpty {
            return .offline
        } else if summaries.count < piholes.count {
            return .partiallyOffline
        }

        var status = Set<String>()
        summaries.forEach {
            status.insert($0.status)
        }
        if status.count == 1 {
            guard let statusString = status.first else { return .offline }
            if statusString == "enabled" {
                return .enabled
            } else {
                return .disabled
            }
        } else {
            return .partiallyEnabled
        }
    }

    private func canManage() -> Bool {
        for pihole in piholes.values where pihole.canBeManaged ?? false {
            return true
        }

        return false
    }
}
