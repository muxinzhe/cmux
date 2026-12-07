import Foundation
import Testing
@testable import CmuxFoundation

@Suite("SSH config host discovery")
struct SSHConfigHostDiscoveryTests {
    @Test("discovers concrete aliases and skips wildcards, negations, and Match blocks")
    func concreteAliasesOnly() {
        let config = """
        # Global defaults
        Host *
          User default-user
          Port 2222

        Host prod-web prod-api !prod-legacy *.internal
          HostName %h.example.com
          User deploy

        Match host prod-web
          User match-should-be-ignored

        Host bastion
          HostName 203.0.113.10
          Port 2200
          IdentityFile ~/.ssh/id_bastion
        """

        let discovery = SSHConfigHostDiscovery()
        let hosts = discovery.parseHosts(from: config)

        #expect(hosts.map(\.alias) == ["prod-web", "prod-api", "bastion"])

        #expect(hosts[0].hostName == "prod-web.example.com")
        #expect(hosts[0].user == "default-user")
        #expect(hosts[0].port == 2222)

        #expect(hosts[1].hostName == "prod-api.example.com")
        #expect(hosts[1].user == "default-user")

        #expect(hosts[2].hostName == "203.0.113.10")
        #expect(hosts[2].user == "default-user")
        #expect(hosts[2].port == 2222)
        #expect(hosts[2].identityFile == "~/.ssh/id_bastion")
    }

    @Test("enforces OpenSSH first-value-wins precedence and none sentinel blocking")
    func firstValueWinsAndNoneSentinels() {
        let config = """
        Host app
          HostName 10.0.0.1
          User alice
          Port 2201
          ProxyJump none
          IdentityFile none

        Host app
          HostName 10.0.0.99
          User bob
          Port 2299
          ProxyJump jump-host
          IdentityFile ~/.ssh/id_other

        Host *
          User fallback
          Port 22
          ProxyJump global-jump
        """

        let discovery = SSHConfigHostDiscovery()
        let hosts = discovery.parseHosts(from: config)

        #expect(hosts.count == 1)
        let app = hosts[0]
        #expect(app.alias == "app")
        #expect(app.hostName == "10.0.0.1")
        #expect(app.user == "alice")
        #expect(app.port == 2201)
        #expect(app.proxyJump == nil)
        #expect(app.identityFile == nil)
        #expect(app.displaySummary == "alice@10.0.0.1:2201")
    }

    @Test("expands recursive Include directives with glob sorting and cycle detection")
    func includeExpansionAndCycleSafety() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-ssh-config-\(UUID().uuidString)", isDirectory: true)
        let sshDir = tempRoot.appendingPathComponent(".ssh", isDirectory: true)
        let confD = sshDir.appendingPathComponent("config.d", isDirectory: true)
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let mainConfig = """
        Include config.d/*.conf

        Host main-box
          HostName 192.0.2.1
          User ops
        """
        let firstInclude = """
        Include ../config
        Host alpha
          HostName 198.51.100.1
          User dev
        """
        let secondInclude = """
        Host beta
          HostName 198.51.100.2
          ProxyJump alpha
        """

        try mainConfig.write(to: sshDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try firstInclude.write(to: confD.appendingPathComponent("01-first.conf"), atomically: true, encoding: .utf8)
        try secondInclude.write(to: confD.appendingPathComponent("02-second.conf"), atomically: true, encoding: .utf8)

        let discovery = SSHConfigHostDiscovery(homeDirectory: tempRoot)
        let hosts = discovery.discoverHosts()

        #expect(hosts.map(\.alias) == ["alpha", "beta", "main-box"])
        #expect(hosts[0].hostName == "198.51.100.1")
        #expect(hosts[1].proxyJump == "alpha")
        #expect(hosts[2].user == "ops")
    }

    @Test("matches multi-term search queries across alias, hostname, and user")
    func queryFiltering() {
        let entry = SSHConfigHostEntry(
            alias: "gpu-box",
            hostName: "10.20.30.40",
            user: "ml",
            port: 2222,
            proxyJump: "bastion"
        )
        #expect(entry.matches(query: ""))
        #expect(entry.matches(query: "gpu"))
        #expect(entry.matches(query: "ml 10.20"))
        #expect(entry.matches(query: "bastion"))
        #expect(!entry.matches(query: "prod"))
    }
}
