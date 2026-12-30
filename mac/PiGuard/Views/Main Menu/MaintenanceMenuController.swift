//
//  MaintenanceMenuController.swift
//  PiGuard
//
//  This Source Code Form is subject to the terms of the Mozilla Public
//  License, v. 2.0. If a copy of the MPL was not distributed with this
//  file, You can obtain one at http://mozilla.org/MPL/2.0/.
//

import Cocoa
import UniformTypeIdentifiers

/// Owns the "Maintenance" submenu for Pi-hole v6 servers: Teleporter backup,
/// restart DNS and flush network table. Each action applies to one server, so
/// with several servers each gets its own submenu. All state is confined to
/// the main thread.
final class MaintenanceMenuController: NSObject {
    let menuItem = NSMenuItem(title: "Maintenance", action: nil, keyEquivalent: "")

    private let submenu = NSMenu(title: "Maintenance")
    private var apis: [String: Pihole6API] = [:]
    /// Servers with an action running; their items are disabled meanwhile.
    private var busyIDs: Set<String> = []

    override init() {
        super.init()
        submenu.autoenablesItems = false
        menuItem.submenu = submenu
        menuItem.isHidden = true
    }

    /// Called with the reachable, manageable Pi-hole v6 servers whenever the
    /// network overview changes. Rebuilds only when the set of servers does.
    func update(apis newAPIs: [Pihole6API]) {
        let previousIDs = Set(apis.keys)
        apis = Dictionary(newAPIs.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        menuItem.isHidden = apis.isEmpty
        if Set(apis.keys) != previousIDs { rebuild() }
    }

    /// Called when the user edits the connections.
    func reset() {
        update(apis: [])
    }

    // MARK: - Building the Menu

    private func rebuild() {
        submenu.removeAllItems()
        let servers = apis.values.sorted {
            $0.connection.endpointDisplayName.localizedStandardCompare($1.connection.endpointDisplayName) == .orderedAscending
        }
        if servers.count == 1 {
            addActions(for: servers[0], to: submenu)
            return
        }
        for api in servers {
            let serverMenu = NSMenu(title: api.connection.endpointDisplayName)
            serverMenu.autoenablesItems = false
            addActions(for: api, to: serverMenu)
            let item = NSMenuItem(title: api.connection.endpointDisplayName, action: nil, keyEquivalent: "")
            item.submenu = serverMenu
            submenu.addItem(item)
        }
    }

    private func addActions(for api: Pihole6API, to menu: NSMenu) {
        let actions: [(String, Selector)] = [
            ("Back Up Settings\u{2026}", #selector(backUpAction(_:))),
            ("Restart DNS\u{2026}", #selector(restartDNSAction(_:))),
            ("Flush Network Table\u{2026}", #selector(flushNetworkAction(_:))),
        ]
        for (index, action) in actions.enumerated() {
            let item = NSMenuItem(title: action.0, action: action.1, keyEquivalent: "")
            item.target = self
            item.representedObject = api.identifier
            item.isEnabled = !busyIDs.contains(api.identifier)
            menu.addItem(item)
            if index == 0 { menu.addItem(NSMenuItem.separator()) }
        }
    }

    // MARK: - Actions

    private func api(for sender: NSMenuItem) -> Pihole6API? {
        (sender.representedObject as? String).flatMap { apis[$0] }
    }

    @objc private func backUpAction(_ sender: NSMenuItem) {
        guard let api = api(for: sender) else { return }
        let name = api.connection.endpointDisplayName

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        // An IPv6 address holds colons, which Finder shows as slashes.
        let host = api.connection.hostname.replacingOccurrences(of: ":", with: "-")

        let panel = NSSavePanel()
        panel.title = "Back Up Pi-hole Settings"
        panel.message = "Save a Teleporter backup of \(name). It contains password hashes and other private settings, so keep it somewhere safe."
        panel.nameFieldStringValue = "pi-hole_\(host)_teleporter_\(formatter.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        run(on: api, failureTitle: "Couldn't back up \(name)", forbiddenHint: "Pi-hole refused the export. If PiGuard signs in with an app password, turn on webserver.api.app_sudo in Pi-hole's settings, or make the backup in its web admin.") {
            let archive = try await api.exportTeleporter()
            try archive.write(to: url, options: .atomic)
            // Only this user may read the password hashes inside.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } onSuccess: {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc private func restartDNSAction(_ sender: NSMenuItem) {
        guard let api = api(for: sender) else { return }
        let name = api.connection.endpointDisplayName
        guard confirm(
            "Restart DNS on \(name)?",
            "Devices using this Pi-hole can't look up addresses until it is back, usually within a few seconds.",
            button: "Restart DNS"
        ) else { return }
        run(on: api, failureTitle: "Couldn't restart DNS on \(name)", forbiddenHint: Self.destructiveHint) {
            try await api.restartDNS()
        }
    }

    @objc private func flushNetworkAction(_ sender: NSMenuItem) {
        guard let api = api(for: sender) else { return }
        let name = api.connection.endpointDisplayName
        guard confirm(
            "Flush the network table on \(name)?",
            "This removes every device and address Pi-hole has recorded. Devices reappear as Pi-hole sees them again. The query log is not affected.",
            button: "Flush"
        ) else { return }
        run(on: api, failureTitle: "Couldn't flush the network table on \(name)", forbiddenHint: Self.destructiveHint) {
            try await api.flushNetworkTable()
        }
    }

    private static let destructiveHint = "Pi-hole refused the action. Check that webserver.api.allow_destructive is on in its settings."

    private func run(
        on api: Pihole6API,
        failureTitle: String,
        forbiddenHint: String,
        operation: @escaping () async throws -> Void,
        onSuccess: @escaping () -> Void = {}
    ) {
        guard !busyIDs.contains(api.identifier) else { return }
        busyIDs.insert(api.identifier)
        rebuild()

        Task { @MainActor in
            var failure: Error?
            do {
                try await operation()
            } catch {
                failure = error
            }
            self.busyIDs.remove(api.identifier)
            self.rebuild()

            guard let failure else {
                onSuccess()
                return
            }
            Log.warn("Maintenance: \(failureTitle): \(failure)")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = failureTitle
            if case APIError.forbidden = failure {
                alert.informativeText = forbiddenHint
            } else {
                alert.informativeText = Pihole6API.describe(failure)
            }
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func confirm(_ title: String, _ detail: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
