//
//  VirtHarborTests.swift
//  VirtHarborTests
//
//  Created by k on 07.12.2026.
//

import Foundation
import Testing
@testable import VirtHarbor

struct VirtHarborTests {

    @Test func connectingRequiresAValidHost() {
        #expect(!Connection().valid)
        #expect(Connection(host: "my-kvm").valid)
    }

    @MainActor
    @Test func migratesAndRestoresHostProfiles() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = Connection(host: "work")
        defaults.set(try JSONEncoder().encode(first), forKey: "sshProfile")

        let store = HarborStore(defaults: defaults)
        var profiles = store.profiles
        let firstID = try #require(profiles.activeID)
        #expect(store.connection == first)
        #expect(defaults.data(forKey: "sshHostProfiles") != nil)
        profiles.save(Connection(host: "home"), editing: nil)
        let secondID = try #require(profiles.activeID)
        let edited = Connection(host: "work", user: "admin")
        profiles.save(edited, editing: firstID)
        #expect(profiles.entries.map(\.id) == [firstID, secondID])
        defaults.set(try JSONEncoder().encode(profiles), forKey: "sshHostProfiles")
        let restored = HarborStore(defaults: defaults)
        #expect(restored.connection == edited)
        #expect(restored.profiles.entries.last?.connection.host == "home")
    }
}
