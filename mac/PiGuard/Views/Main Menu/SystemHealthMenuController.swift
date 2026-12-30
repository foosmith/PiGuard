//
//  SystemHealthMenuController.swift
//  PiGuard
//
//  This Source Code Form is subject to the terms of the Mozilla Public
//  License, v. 2.0. If a copy of the MPL was not distributed with this
//  file, You can obtain one at http://mozilla.org/MPL/2.0/.
//

import Cocoa

/// Owns the "System Health" submenu: CPU, memory, temperature, load and uptime
/// of each connected Pi-hole v6 host. AdGuard Home and Pi-hole v5 don't report
/// these. Read-only. All state is confined to the main thread.
final class SystemHealthMenuController: NSObject {
    let menuItem = NSMenuItem(title: "System Health", action: nil, keyEquivalent: "")

    private enum Reading {
        case health(Pihole6API.SystemHealth)
        case unavailable
    }

    private let submenu = NSMenu(title: "System Health")
    private var apis: [String: Pihole6API] = [:]
    /// Latest reading per server. No entry means it hasn't been read yet.
    private var readings: [String: Reading] = [:]
    /// Bumped by reset(), so a fetch started before the connections changed
    /// drops its results.
    private var generation = 0
    private var refreshingGeneration: Int?

    override init() {
        super.init()
        submenu.autoenablesItems = false
        menuItem.submenu = submenu
        menuItem.isHidden = true
    }

    /// Called with the reachable Pi-hole v6 servers whenever the network
    /// overview changes. Never fetches: readings load when the menu opens.
    func update(apis newAPIs: [Pihole6API]) {
        let previousIDs = Set(apis.keys)
        apis = Dictionary(newAPIs.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        menuItem.isHidden = apis.isEmpty
        if Set(apis.keys) != previousIDs {
            readings = readings.filter { apis[$0.key] != nil }
            rebuild()
        }
    }

    /// Forgets everything; called when the user edits the connections.
    func reset() {
        generation += 1
        apis.removeAll()
        readings.removeAll()
        menuItem.isHidden = true
        rebuild()
    }

    /// Re-reads every server. Called when the main menu opens.
    func refresh() {
        guard !apis.isEmpty, refreshingGeneration != generation else { return }
        let generation = self.generation
        refreshingGeneration = generation
        let targets = Array(apis.values)

        Task { @MainActor in
            for api in targets {
                let health = await api.fetchSystemHealth()
                guard generation == self.generation else { return }
                if self.apis[api.identifier] != nil {
                    self.readings[api.identifier] = health.map(Reading.health) ?? .unavailable
                }
            }
            self.refreshingGeneration = nil
            self.rebuild()
        }
    }

    // MARK: - Building the Menu

    private func rebuild() {
        submenu.removeAllItems()
        let servers = apis.values.sorted {
            $0.connection.endpointDisplayName.localizedStandardCompare($1.connection.endpointDisplayName) == .orderedAscending
        }

        var isAnyHot = false
        for (index, api) in servers.enumerated() {
            if index > 0 { submenu.addItem(NSMenuItem.separator()) }
            if servers.count > 1 { addRow(api.connection.endpointDisplayName) }

            switch readings[api.identifier] {
            case .none:
                addRow("Loading\u{2026}")
            case .unavailable:
                addRow("Unavailable")
            case let .health(health):
                isAnyHot = isAnyHot || health.isHot
                let rows = Self.rows(for: health)
                rows.forEach(addRow)
                if rows.isEmpty { addRow("Unavailable") }
            }
        }
        menuItem.title = isAnyHot ? "System Health (High Temperature)" : "System Health"
    }

    private func addRow(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        submenu.addItem(item)
    }

    private static func rows(for health: Pihole6API.SystemHealth) -> [String] {
        var rows: [String] = []
        if let model = health.hostModel { rows.append(model) }
        if let cpu = health.cpuPercent { rows.append(String(format: "CPU: %.0f%%", cpu)) }
        if let memory = health.memoryPercent { rows.append(String(format: "Memory: %.0f%%", memory)) }
        if let temperature = health.temperature {
            let unit = health.temperatureUnit == "K" ? " K" : "\u{00B0}\(health.temperatureUnit)"
            let suffix = health.isHot ? " (high)" : ""
            rows.append(String(format: "Temperature: %.0f", temperature) + unit + suffix)
        }
        if !health.load.isEmpty {
            rows.append("Load: " + health.load.map { String(format: "%.2f", $0) }.joined(separator: "  "))
        }
        if let uptime = health.uptime, let text = uptimeFormatter.string(from: uptime) {
            rows.append("Uptime: \(text)")
        }
        return rows
    }

    private static let uptimeFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter
    }()
}
