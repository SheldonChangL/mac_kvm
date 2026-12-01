import KVMContracts
import KVMCore
import Testing

@Suite("M4-NETIF-002 InterfacePreference")
struct InterfacePreferenceTests {
  @Test(
    "the name rule rejects option-like, dot, empty and over-long names",
    arguments: [
      "-x", ".", "..", "--strict", "--loopback-only", "", "abcdefghijklmnop", "_eth0", "eth 0",
      "eth0/1", "eth0\u{0}", "\u{00E9}th0", "eth0\n", "auto",
    ])
  func rejectsInvalidNames(_ name: String) {
    #expect(InterfaceName(name) == nil)
    #expect(!InterfaceName.isValid(name))
  }

  @Test(
    "the name rule accepts ordinary interface names",
    arguments: ["en0", "eth0", "lo0", "wlan0.1", "enx001122334455", "br-lan_2", "0abc", "Auto"])
  func acceptsValidNames(_ name: String) {
    let parsed = InterfaceName(name)
    #expect(parsed?.rawValue == name)
    #expect(InterfaceName.isValid(name))
  }

  @Test("the byte limit is 15: 15 bytes pass, 16 bytes fail")
  func byteLimitBoundary() {
    #expect(InterfaceName.maximumByteCount == 15)
    #expect(InterfaceName(String(repeating: "a", count: 15)) != nil)
    #expect(InterfaceName(String(repeating: "a", count: 16)) == nil)
    #expect(InterfaceName("a") != nil)
  }

  @Test("auto is reserved and is never a chosen interface")
  func autoIsReserved() {
    #expect(InterfaceName.reservedAutomaticToken == "auto")
    #expect(InterfaceName("auto") == nil)
  }

  @Test("server: --interface=<name> alone is strict; --allow-interface-fallback opts in")
  func serverDefaults() throws {
    let en0 = try #require(InterfaceName("en0"))
    #expect(
      InterfacePreference.commandLine(interface: "en0", modifier: false, end: .server)
        == .success(.named(en0, fallback: false)))
    #expect(
      InterfacePreference.commandLine(interface: "en0", modifier: true, end: .server)
        == .success(.named(en0, fallback: true)))
    #expect(InterfacePreference.named(en0, fallback: false).isStrict)
    #expect(!InterfacePreference.named(en0, fallback: true).isStrict)
  }

  @Test("client: --interface=<name> alone falls back; --strict-interface opts out")
  func clientDefaults() throws {
    let eth0 = try #require(InterfaceName("eth0"))
    #expect(
      InterfacePreference.commandLine(interface: "eth0", modifier: false, end: .client)
        == .success(.named(eth0, fallback: true)))
    #expect(
      InterfacePreference.commandLine(interface: "eth0", modifier: true, end: .client)
        == .success(.named(eth0, fallback: false)))
  }

  @Test("no name and auto both mean automatic, today's behaviour")
  func automaticWithoutName() {
    for end in [InterfaceEnd.server, .client] {
      #expect(
        InterfacePreference.commandLine(interface: nil, modifier: false, end: end)
          == .success(.automatic))
      #expect(
        InterfacePreference.commandLine(interface: "auto", modifier: false, end: end)
          == .success(.automatic))
    }
    #expect(!InterfacePreference.automatic.isStrict)
    #expect(InterfacePreference.automatic.name == nil)
  }

  @Test("a modifier without a named interface is a usage error, including with auto")
  func modifierWithoutName() {
    for end in [InterfaceEnd.server, .client] {
      #expect(
        InterfacePreference.commandLine(interface: nil, modifier: true, end: end)
          == .failure(.modifierWithoutInterface))
      #expect(
        InterfacePreference.commandLine(interface: "auto", modifier: true, end: end)
          == .failure(.modifierWithoutInterface))
    }
  }

  @Test("an invalid name on the command line is a usage error, never automatic")
  func invalidCommandLineName() {
    for name in ["", "-x", "--strict", "..", "abcdefghijklmnop"] {
      #expect(
        InterfacePreference.commandLine(interface: name, modifier: false, end: .client)
          == .failure(.invalidName))
      #expect(
        InterfacePreference.commandLine(interface: name, modifier: true, end: .server)
          == .failure(.invalidName))
    }
  }

  @Test("settings: empty or absent name is automatic; a valid name honours strict")
  func settingsValues() throws {
    let eth0 = try #require(InterfaceName("eth0"))
    #expect(InterfacePreference.settings(interface: nil, strict: false) == .automatic)
    #expect(InterfacePreference.settings(interface: "", strict: false) == .automatic)
    #expect(
      InterfacePreference.settings(interface: "eth0", strict: false)
        == .named(eth0, fallback: true))
    #expect(
      InterfacePreference.settings(interface: "eth0", strict: true)
        == .named(eth0, fallback: false))
  }

  @Test("settings: an invalid, auto-valued or strict-without-name file is invalid")
  func settingsInvalid() {
    #expect(InterfacePreference.settings(interface: "auto", strict: false) == nil)
    #expect(InterfacePreference.settings(interface: "-x", strict: false) == nil)
    #expect(InterfacePreference.settings(interface: "abcdefghijklmnop", strict: false) == nil)
    #expect(InterfacePreference.settings(interface: nil, strict: true) == nil)
    #expect(InterfacePreference.settings(interface: "", strict: true) == nil)
  }

  @Test("settings: a missing strict field makes the file unreadable, whatever the name")
  func settingsMissingStrict() {
    #expect(InterfacePreference.settings(interface: nil, strict: nil) == nil)
    #expect(InterfacePreference.settings(interface: "", strict: nil) == nil)
    #expect(InterfacePreference.settings(interface: "eth0", strict: nil) == nil)
  }

  @Test("a corrupt, refused or invalid settings file means automatic and not strict")
  func unusableSettingsFile() {
    #expect(InterfacePreference.unusableSettingsFile == .automatic)
    #expect(!InterfacePreference.unusableSettingsFile.isStrict)
  }

  @Test("the name is never part of the type's description")
  func descriptionHidesName() throws {
    let name = try #require(InterfaceName("enx001122334455"))
    #expect(!String(describing: name).contains("001122334455"))
    #expect(
      !String(describing: InterfacePreference.named(name, fallback: true)).contains("001122334455"))
    #expect(!String(reflecting: name).contains("001122334455"))
  }
}
