import Testing

@testable import MacPlatform

// M4-NETIF-004: `MacKVM serve --interface=<name> [--allow-interface-fallback]`. Every rule
// that makes the command a usage error (exit 64) lives in this pure parser. The name rule
// is injected, as in the catalog; the app passes KVMCore's `InterfaceName.isValid`, which
// these tests imitate with the ADR rule.

private func adrNameRule(_ name: String) -> Bool {
  let bytes = Array(name.utf8)
  guard let first = bytes.first, bytes.count <= 15, name != "auto" else { return false }
  func alphanumeric(_ byte: UInt8) -> Bool {
    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
  }
  return alphanumeric(first)
    && bytes.allSatisfy { alphanumeric($0) || $0 == 46 || $0 == 95 || $0 == 45 }
}

/// Feeds `tokens` through the parser the way the app does; unconsumed tokens are returned.
private func parse(_ tokens: [String], loopbackOnly: Bool = false)
  -> (Result<ServerInterfaceSelection, ServerInterfaceOptionsError>, [String])
{
  var options = ServerInterfaceOptions()
  var rest: [String] = []
  for token in tokens where !options.consume(token) { rest.append(token) }
  return (options.selection(loopbackOnly: loopbackOnly, isValidName: adrNameRule), rest)
}

@Suite("M4-NETIF-004 serve interface options")
struct ServerInterfaceOptionsTests {
  @Test("no interface option keeps today's behaviour")
  func absentIsAutomatic() {
    let (result, rest) = parse(["--client", "x"])
    #expect(result == .success(.automatic))
    #expect(rest == ["--client", "x"])
    #expect(parse([], loopbackOnly: true).0 == .success(.automatic))
  }

  @Test("a name alone is strict; the modifier opts in to fallback, in either order")
  func namedStrictByDefault() {
    #expect(parse(["--interface=en0"]).0 == .success(.named("en0", allowFallback: false)))
    #expect(
      parse(["--interface=en0", "--allow-interface-fallback"]).0
        == .success(.named("en0", allowFallback: true)))
    #expect(
      parse(["--allow-interface-fallback", "--interface=en0"]).0
        == .success(.named("en0", allowFallback: true)))
  }

  @Test("auto means automatic")
  func autoIsAutomatic() {
    #expect(parse(["--interface=auto"]).0 == .success(.automatic))
  }

  @Test("the 15-byte name is accepted and the 16-byte one is a usage error")
  func nameLengthBoundary() {
    let fifteen = String(repeating: "a", count: 15)
    #expect(parse(["--interface=\(fifteen)"]).0 == .success(.named(fifteen, allowFallback: false)))
    #expect(parse(["--interface=\(fifteen)a"]).0 == .failure(.invalidName))
  }

  @Test(
    "a name that fails the rule is a usage error",
    arguments: ["", "-en0", ".", "..", "en 0", "en0/1", "ȩn0", "en0\n"])
  func invalidNames(_ name: String) {
    #expect(parse(["--interface=\(name)"]).0 == .failure(.invalidName))
  }

  @Test("the separate form `--interface <name>` is a usage error")
  func separateForm() {
    #expect(parse(["--interface", "en0"]).0 == .failure(.separateInterfaceValue))
    #expect(parse(["--interface"]).0 == .failure(.separateInterfaceValue))
  }

  @Test("a repeated --interface= is a usage error, even with the same value")
  func repeated() {
    #expect(parse(["--interface=en0", "--interface=en0"]).0 == .failure(.repeatedInterface))
    #expect(parse(["--interface=en0", "--interface=auto"]).0 == .failure(.repeatedInterface))
  }

  @Test("the modifier without a named interface is a usage error, including with auto")
  func modifierWithoutInterface() {
    #expect(parse(["--allow-interface-fallback"]).0 == .failure(.fallbackWithoutInterface))
    #expect(
      parse(["--interface=auto", "--allow-interface-fallback"]).0
        == .failure(.fallbackWithoutInterface))
  }

  @Test("--interface with --loopback-only is a usage error, also for auto")
  func loopbackOnlyExcluded() {
    #expect(
      parse(["--interface=en0"], loopbackOnly: true).0 == .failure(.interfaceWithLoopbackOnly))
    #expect(
      parse(["--interface=auto"], loopbackOnly: true).0 == .failure(.interfaceWithLoopbackOnly))
    #expect(
      parse(["--interface=lo0", "--allow-interface-fallback"], loopbackOnly: true).0
        == .failure(.interfaceWithLoopbackOnly))
  }

  @Test("only the interface options are consumed; look-alikes are left to the caller")
  func consumesOnlyItsOwnTokens() {
    let (_, rest) = parse([
      "--interfaces", "--interface-x=1", "--allow-interface-fallbacks", "--loopback-only",
    ])
    #expect(
      rest == ["--interfaces", "--interface-x=1", "--allow-interface-fallbacks", "--loopback-only"])
  }

  @Test("errors carry no name")
  func errorsCarryNoName() {
    let secret = "enx001122334455"
    let (result, _) = parse(["--interface=\(secret)"], loopbackOnly: true)
    guard case .failure(let error) = result else {
      Issue.record("expected a usage error")
      return
    }
    #expect(!String(describing: error).contains(secret))
    #expect(!String(reflecting: error).contains(secret))
  }
}
