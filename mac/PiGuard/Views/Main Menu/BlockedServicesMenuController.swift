//
//  BlockedServicesMenuController.swift
//  PiGuard
//
//  This Source Code Form is subject to the terms of the Mozilla Public
//  License, v. 2.0. If a copy of the MPL was not distributed with this
//  file, You can obtain one at http://mozilla.org/MPL/2.0/.
//

import Cocoa

/// Owns the "Blocked Services" submenu: one-click blocking of whole services
/// (YouTube, TikTok, Steam, …) from AdGuard Home's catalog. Pi-hole has no
/// equivalent, so the item only appears while an AdGuard Home server is
/// connected. A toggle applies to every connected AdGuard Home server, the
/// same way Disable Blocking applies to every server. All state is confined
/// to the main thread.
final class BlockedServicesMenuController: NSObject {
    let menuItem = NSMenuItem(title: "Blocked Services", action: nil, keyEquivalent: "")

    private let submenu = NSMenu(title: "Blocked Services")

    /// Reachable AdGuard Home servers, keyed by identifier.
    private var apis: [String: AdGuardHomeAPI] = [:]
    /// Catalog per server. Kept until the connections change: a server's
    /// catalog only changes when the server itself is upgraded.
    private var catalogs: [String: [AdGuardHomeAPI.BlockedService]] = [:]
    /// Latest blocked-services setting per server. No entry means the last
    /// read failed, e.g. a server older than v0.107.37.
    private var configs: [String: AdGuardHomeAPI.BlockedServicesConfig] = [:]

    /// Bumped by reset() and apply(), so a fetch that started before the
    /// connections or the setting changed drops its results.
    private var generation = 0
    private var refreshingGeneration: Int?
    private var isApplying = false
    private var hasLoaded = false
    /// What the submenu shows now. A refresh that changes nothing leaves an
    /// open submenu alone instead of rebuilding it under the pointer.
    private var renderedSignature: String?

    /// Display names for AdGuard Home's service group ids. An id missing
    /// here falls back to a title-cased form of the id.
    private static let groupNames: [String: String] = [
        "ai": "AI",
        "cdn": "CDN",
        "dating": "Dating",
        "gambling": "Gambling",
        "gaming": "Gaming",
        "hosting": "Hosting",
        "messenger": "Messengers",
        "music": "Music",
        "privacy": "Privacy",
        "shopping": "Shopping",
        "social_network": "Social Networks",
        "software": "Software",
        "streaming": "Streaming",
    ]

    override init() {
        super.init()
        submenu.autoenablesItems = false
        menuItem.submenu = submenu
        menuItem.toolTip = "Block whole services on your AdGuard Home servers"
        menuItem.isHidden = true
        submenu.addItem(Self.infoItem("Loading\u{2026}"))
    }

    // MARK: - Lifecycle

    /// Called with the reachable AdGuard Home servers whenever the network
    /// overview changes. Cheap: it never fetches more than once.
    func update(apis newAPIs: [AdGuardHomeAPI]) {
        apis = Dictionary(newAPIs.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        configs = configs.filter { apis[$0.key] != nil }
        menuItem.isHidden = apis.isEmpty

        // Load once up front so the first open of the menu has data.
        if !apis.isEmpty, !hasLoaded {
            refresh()
        }
    }

    /// Forgets everything; called when the user edits the connections.
    func reset() {
        generation += 1
        apis.removeAll()
        catalogs.removeAll()
        configs.removeAll()
        hasLoaded = false
        renderedSignature = nil
        menuItem.isHidden = true
        menuItem.title = "Blocked Services"
        submenu.removeAllItems()
        submenu.addItem(Self.infoItem("Loading\u{2026}"))
    }

    /// Re-reads each server's setting. Called when the main menu opens, so
    /// a change made in the web admin shows up.
    func refresh() {
        guard !apis.isEmpty, refreshingGeneration != generation, !isApplying else { return }
        let generation = self.generation
        refreshingGeneration = generation
        let targets = Array(apis.values)
        let needCatalog = targets.filter { catalogs[$0.identifier] == nil }

        Task { @MainActor in
            var newCatalogs: [String: [AdGuardHomeAPI.BlockedService]] = [:]
            for api in needCatalog {
                if let catalog = await api.fetchBlockedServicesCatalog() {
                    newCatalogs[api.identifier] = catalog
                }
            }
            var newConfigs: [String: AdGuardHomeAPI.BlockedServicesConfig] = [:]
            for api in targets {
                if let config = await api.fetchBlockedServicesConfig() {
                    newConfigs[api.identifier] = config
                }
            }

            if self.refreshingGeneration == generation {
                self.refreshingGeneration = nil
            }
            guard generation == self.generation else { return }
            self.catalogs.merge(newCatalogs) { _, new in new }
            // A server dropped from `apis` while the fetch ran stays dropped.
            self.configs = newConfigs.filter { self.apis[$0.key] != nil }
            self.hasLoaded = true
            self.rebuild()
        }
    }

    // MARK: - Building the Menu

    private func rebuild() {
        let serverIDs = apis.keys.sorted()
        let readableIDs = serverIDs.filter { configs[$0] != nil }

        // Servers on the same AdGuard Home version share one catalog; the
        // union covers mixed versions.
        var servicesByID: [String: AdGuardHomeAPI.BlockedService] = [:]
        for serverID in serverIDs {
            for service in catalogs[serverID] ?? [] where servicesByID[service.id] == nil {
                servicesByID[service.id] = service
            }
        }

        // How many readable servers block each service.
        var blockCounts: [String: Int] = [:]
        for serverID in readableIDs {
            for serviceID in Set(configs[serverID]?.ids ?? []) {
                blockCounts[serviceID, default: 0] += 1
            }
        }
        let hasPauseSchedule = readableIDs.contains { configs[$0]?.hasPauseSchedule == true }

        let signature = [
            serverIDs.joined(separator: ","),
            readableIDs.map { "\($0)=\((configs[$0]?.ids ?? []).sorted().joined(separator: ","))" }.joined(separator: ";"),
            "\(servicesByID.count)",
            "\(hasPauseSchedule)",
        ].joined(separator: "|")
        guard signature != renderedSignature else { return }
        renderedSignature = signature

        submenu.removeAllItems()

        guard !readableIDs.isEmpty else {
            menuItem.title = "Blocked Services"
            let item = Self.infoItem("Unavailable")
            item.toolTip = "Couldn't read the blocked services setting. This needs AdGuard Home v0.107.37 or later."
            submenu.addItem(item)
            return
        }

        func name(of serviceID: String) -> String {
            servicesByID[serviceID]?.name ?? serviceID
        }

        func state(of serviceID: String) -> NSControl.StateValue {
            let count = blockCounts[serviceID] ?? 0
            if count == 0 { return .off }
            return count == readableIDs.count ? .on : .mixed
        }

        // Currently blocked, for one-click unblocking without digging
        // through the categories.
        let blockedIDs = blockCounts.keys.sorted {
            name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending
        }
        menuItem.title = blockedIDs.isEmpty ? "Blocked Services" : "Blocked Services (\(blockedIDs.count))"

        if blockedIDs.isEmpty {
            submenu.addItem(Self.infoItem("No services blocked"))
        } else {
            for serviceID in blockedIDs {
                submenu.addItem(serviceItem(id: serviceID, name: name(of: serviceID), state: state(of: serviceID)))
            }
        }

        submenu.addItem(NSMenuItem.separator())

        // The full catalog, one submenu per category. Servers older than
        // v0.107.68 report no categories, so everything lands in one list.
        let services = Array(servicesByID.values)
        if services.isEmpty {
            submenu.addItem(Self.infoItem("Service list unavailable"))
        } else {
            let groups = Dictionary(grouping: services) { $0.groupID ?? "" }
            let hasCategories = groups.keys.contains { !$0.isEmpty }
            let orderedGroups = groups.keys.sorted { lhs, rhs in
                // Uncategorized services go last.
                if lhs.isEmpty != rhs.isEmpty { return rhs.isEmpty }
                return Self.groupName(lhs).localizedStandardCompare(Self.groupName(rhs)) == .orderedAscending
            }

            for groupID in orderedGroups {
                let members = (groups[groupID] ?? []).sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                let blockedInGroup = members.filter { blockCounts[$0.id] != nil }.count
                var title = hasCategories ? (groupID.isEmpty ? "Other" : Self.groupName(groupID)) : "All Services"
                if blockedInGroup > 0 {
                    title += " (\(blockedInGroup))"
                }

                let groupMenu = NSMenu(title: title)
                groupMenu.autoenablesItems = false
                for service in members {
                    groupMenu.addItem(serviceItem(id: service.id, name: service.name, state: state(of: service.id)))
                }
                let groupItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                groupItem.submenu = groupMenu
                submenu.addItem(groupItem)
            }
        }

        submenu.addItem(NSMenuItem.separator())

        let unblockAll = NSMenuItem(title: "Unblock All\u{2026}", action: #selector(unblockAllAction(_:)), keyEquivalent: "")
        unblockAll.target = self
        unblockAll.isEnabled = !blockedIDs.isEmpty && !isApplying
        submenu.addItem(unblockAll)

        if hasPauseSchedule {
            let item = Self.infoItem("Pause schedule set in web admin")
            item.toolTip = "AdGuard Home stops blocking these services at the scheduled times. PiGuard leaves the schedule as it is."
            submenu.addItem(item)
        }

        let unreadable = serverIDs.filter { configs[$0] == nil }.compactMap { apis[$0]?.connection.endpointDisplayName }
        if !unreadable.isEmpty {
            let item = Self.infoItem("Unavailable on \(unreadable.joined(separator: ", "))")
            item.toolTip = "Changes here skip these servers. Reading the setting needs AdGuard Home v0.107.37 or later."
            submenu.addItem(item)
        }
    }

    private func serviceItem(id: String, name: String, state: NSControl.StateValue) -> NSMenuItem {
        let item = NSMenuItem(title: name, action: #selector(toggleServiceAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = id
        item.state = state
        item.isEnabled = !isApplying
        if state == .mixed {
            item.toolTip = "Blocked on some servers. Choose it to block it on all of them."
        }
        return item
    }

    private static func groupName(_ groupID: String) -> String {
        if let name = groupNames[groupID] { return name }
        return groupID.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: - Actions

    @objc private func toggleServiceAction(_ sender: NSMenuItem) {
        guard let serviceID = sender.representedObject as? String else { return }
        // A partly blocked service (mixed) gets blocked everywhere.
        let block = sender.state != .on
        let verb = block ? "block" : "unblock"
        apply(description: "\(verb) \(sender.title)") { ids in
            if block {
                return ids.contains(serviceID) ? ids : ids + [serviceID]
            }
            return ids.filter { $0 != serviceID }
        }
    }

    @objc private func unblockAllAction(_: NSMenuItem) {
        let targets = apis.values.filter { configs[$0.identifier] != nil }
        guard !targets.isEmpty else { return }
        let serverNames = targets.map(\.connection.endpointDisplayName).sorted().joined(separator: ", ")

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unblock all services?"
        alert.informativeText = "This clears the blocked services list on: \(serverNames). To block them again, you'll need to select each one."
        alert.addButton(withTitle: "Unblock All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        apply(description: "unblock all services") { _ in [] }
    }

    /// Writes the change to every server whose setting could be read; a
    /// server that couldn't be read would only fail again.
    private func apply(description: String, _ transform: @escaping ([String]) -> [String]) {
        guard !isApplying else { return }
        let targets = apis.values.filter { configs[$0.identifier] != nil }
        guard !targets.isEmpty else { return }
        isApplying = true
        // A refresh still in flight may have read the old setting. Drop its
        // results, and let the refresh after the write run.
        generation += 1
        let generation = self.generation
        Log.info("Blocked services: \(description) on \(targets.count) server(s)")

        Task { @MainActor in
            var failed: [String] = []
            for api in targets {
                let success = await api.updateBlockedServices(transform)
                if !success {
                    failed.append(api.connection.endpointDisplayName)
                }
            }

            self.isApplying = false
            // Also needed after reset(): refreshes are skipped while applying.
            self.refresh()
            guard generation == self.generation else { return }

            if !failed.isEmpty {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Couldn't \(description)"
                alert.informativeText = "\(failed.joined(separator: ", ")) didn't accept the change. Check that the server is reachable, or make the change in its web admin."
                alert.runModal()
            }
        }
    }
}
