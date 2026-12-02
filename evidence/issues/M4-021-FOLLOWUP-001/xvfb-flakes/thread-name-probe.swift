import Foundation
// Does `Thread.current.name = x` from inside a fresh Foundation thread read back as x?
// mode "early": named as soon as the thread runs. mode "after-start": named after the parent's
// `start()` has returned (the parent holds `gate` across `start()`).
let afterStart = CommandLine.arguments.count > 1
let lock = NSLock()
let gate = NSLock()
var mismatches = 0
let total = 3000
let group = DispatchGroup()
for _ in 0..<total {
  group.enter()
  let t = Thread {
    if afterStart { gate.lock(); gate.unlock() }
    Thread.current.name = "mackvm-inject"
    let seen = Thread.current.name ?? ""
    if seen != "mackvm-inject" { lock.withLock { mismatches += 1 } }
    group.leave()
  }
  gate.lock()
  t.start()
  gate.unlock()
}
group.wait()
print(afterStart ? "after-start" : "early", "mismatches:", mismatches, "of", total)
