// Shared check helpers for the bridge decision harnesses.
//
// This file deliberately has no entry point and no framework imports: each
// harness supplies its own @main, and the declarations extracted from
// bridge/main.swift are compiled into the same executable.

var harnessChecks = 0
var harnessFailures = 0

/// Records one named check and prints PASS/FAIL for it.
func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    harnessChecks += 1
    if condition {
        print("PASS  \(name)")
    } else {
        harnessFailures += 1
        print("FAIL  \(name)\(detail.isEmpty ? "" : " -- \(detail)")")
    }
}

/// Records one named equality check; the failure detail shows both values.
func expectEqual<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    check(name, actual == expected, "expected \(expected), got \(actual)")
}
