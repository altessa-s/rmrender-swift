// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

// A test's own waiting. Copied rather than shared: a helper for making a
// cancellation land at a chosen moment is two dozen lines, and a package that
// depends on another repository's test bundle to run its own suite is a package
// that cannot be checked out on its own.

/// A place two tasks meet: the code under test stops at the gate, and the test
/// lets it through — after learning that it has arrived, if that is what the
/// test is about.
///
/// Written down once rather than per test file, because every copy exists
/// against the same trap: cancel after a delay and hope. A race that may or may
/// not have happened proves nothing, least of all in the tests that check a
/// cancellation arrives at all.
///
/// Deliberately without the deadline `until` carries. What opens a gate is the
/// test itself, so a run parked here is a test that forgot to open it — a
/// mistake in the waiting code, not a condition that never came true.
///
/// The wait to pass is not cancellable on purpose: the tasks held here are the
/// ones the test then cancels, and a gate that let them out on cancellation
/// would release them before the thing under test could happen.
actor Gate {
    /// Whether the gate has been opened.
    private var isOpen = false
    /// The number of tasks that have reached the gate.
    private var arrivals = 0
    /// Tasks parked at the gate.
    private var waitingToPass: [CheckedContinuation<Void, Never>] = []
    /// Tests waiting for a task to arrive.
    private var waitingForArrival: [CheckedContinuation<Void, Never>] = []
    /// Comers waved through before the gate starts stopping anybody — for
    /// work that passes the same place more than once, held at a later pass.
    private var toWaveThrough: Int

    /// Creates a gate that waves `count` arrivals through before it holds any.
    init(wavingThrough count: Int = 0) {
        toWaveThrough = count
    }

    /// Called from the code under test: stop here until the gate opens, and let
    /// the test know something is standing at it.
    func stopHere() async {
        if toWaveThrough > 0 {
            toWaveThrough -= 1
            return
        }

        arrivals += 1

        for watcher in waitingForArrival { watcher.resume() }

        waitingForArrival = []

        guard !isOpen else { return }

        await withCheckedContinuation { waitingToPass.append($0) }
    }

    /// Called from the test: return once somebody is standing at the gate.
    func waitForArrival() async {
        guard arrivals == 0 else { return }

        await withCheckedContinuation { waitingForArrival.append($0) }
    }

    /// Called from the test: let everybody through, those here now and those
    /// arriving later.
    func open() {
        isOpen = true

        for waiter in waitingToPass { waiter.resume() }

        waitingToPass = []
    }
}

/// The jobs of a concurrent run that have finished, for a test that needs one
/// job to finish after another: the late job waits for the early one here
/// instead of sleeping and hoping the scheduler agrees.
///
/// A job waited for must be one that is sure to run while the waiter is in
/// flight — inside the same window. A wait that outlives `deadline` records an
/// issue and lets the waiter go, so a regression fails the test instead of
/// hanging it.
actor FinishOrder {
    /// How long a waiter waits before the wait is called a failure.
    private let deadline: Duration
    /// The jobs that have called `finish`.
    private var finished: Set<Int> = []
    /// Jobs parked until the job they name finishes, each under a token of
    /// its own so that the deadline lets out only its own waiter.
    private var waiting: [Int: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// A ledger whose waits fail after `deadline`.
    init(deadline: Duration = .seconds(10)) {
        self.deadline = deadline
    }

    /// Records `job` as finished and lets through every job waiting for it.
    func finish(_ job: Int) {
        finished.insert(job)

        for waiter in (waiting.removeValue(forKey: job) ?? [:]).values { waiter.resume() }
    }

    /// Returns once `job` has finished, at once if it already has, or at the
    /// deadline with an issue recorded.
    func waitFor(_ job: Int) async {
        guard !finished.contains(job) else { return }

        let token = UUID()
        let deadline = deadline
        Task { [weak self] in
            try? await Task.sleep(for: deadline)
            await self?.expire(token, waitingFor: job)
        }
        await withCheckedContinuation { waiting[job, default: [:]][token] = $0 }
    }

    /// Lets the waiter under `token` go if it is still parked, and records
    /// that `job` never finished in time.
    private func expire(_ token: UUID, waitingFor job: Int) {
        guard let waiter = waiting[job]?.removeValue(forKey: token) else { return }

        Issue.record("job \(job) did not finish within \(deadline)")
        waiter.resume()
    }
}
