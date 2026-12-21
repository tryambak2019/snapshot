<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# Pod and Job Deadline Findings

Date: December 21, 2026

This experiment evaluates the proposal to put an active deadline on the source
Pod that expires before the owning SnapshotJob's Kubernetes Job deadline. The
goal is to learn whether the earlier deadline reliably preserves the Pod and
its terminated container statuses for non-target artifact cleanup.

## Environment

- macOS 27.2.1 on arm64
- Docker Desktop engine 29.4.3 on arm64
- kind 0.33.0
- Kubernetes and matching kubectl 1.32.11 and 1.34.3
- Pinned multi-architecture kind node images
- Preloaded `docker.io/library/busybox:1.36.1` workload image

Three independent corrected runs covered six cases on each Kubernetes minor,
for 36 observations. An earlier pilot used a nonexistent workload image and is
excluded. [observations.csv](observations.csv) contains every counted outcome.

## Results

| Case | Job / Pod deadline | Result on 1.32 and 1.34 |
| --- | --- | --- |
| Prompt scheduling | 20s / 8s | Job `BackoffLimitExceeded`; failed Pod retained with Pod reason `DeadlineExceeded` and terminated container status |
| Graceful termination | 20s / 8s, 4s TERM handler | Same as prompt scheduling |
| Slow scheduling | 20s / 8s, scheduling released after 14s | Job `DeadlineExceeded`; Pod absent after Job failure |
| Never scheduled | 8s / 3s | Job `DeadlineExceeded`; Pod absent after Job failure |
| Timer race | 12s / 8s, 6s TERM handler | Job `DeadlineExceeded`; Pod absent after Job failure |
| Short deadlines | 4s / 2s | Usually `BackoffLimitExceeded` with a retained Pod; one 1.32 run produced `DeadlineExceeded` and no retained Pod |

The promptly terminated Pods had phase `Failed`, reason `DeadlineExceeded`, and
a terminated container with reason `Completed` and exit code 0. This is usable
writer-exit evidence. Kubernetes reported the owning Job as
`BackoffLimitExceeded`, however, because `backoffLimit` was zero and the Pod
failure settled before the Job deadline.

Slow scheduling demonstrated that the timers have different origins. The Job
timer was already running while the Pod was held by a scheduling gate. Once the
gate was removed, the Pod ran for only the Job's remaining budget. The Job
deadline deleted it before its own eight-second deadline could settle.

The timer-race case demonstrated that beginning Pod termination before the Job
deadline is insufficient. When graceful termination extended across the Job
deadline, the Job deadline won and the Pod was absent after the terminal Job
condition.

The short-deadline variation on Kubernetes 1.32 is direct evidence that close
timers do not provide a stable Job reason or stable Pod retention. Three
samples are enough to falsify determinism, but not to estimate a production
race probability.

## What the results establish

For a margin `M`, safe settlement before the Job deadline requires:

```text
scheduling delay + Pod termination latency < M
```

Neither term has a finite Kubernetes guarantee. Scheduling can be blocked, and
termination can consume the Pod's grace period or wait on node/runtime failure.
Therefore a fixed earlier Pod deadline is a best-effort optimization, not proof
that writer termination will remain observable.

It also changes the visible failure contract. In the successful common case,
the Job reports `BackoffLimitExceeded`, while Snapshot currently recognizes the
Job's `DeadlineExceeded` reason as the explicit deadline outcome. Preserving
SnapshotJob reason semantics would require additional Pod-aware arbitration,
and that evidence is unavailable in exactly the slow and overlapping cases
where the Job deletes the Pod.

## Main-branch precedent

The observations reinforce, rather than replace, the existing policy:

- [`non_target_artifacts.go`](../../operator/internal/maintenance/non_target_artifacts.go)
  retains artifacts unless every source Pod container is proven stopped. An
  absent Pod is explicitly insufficient proof.
- [`snapshotjob_types.go`](../../api/v1alpha1/snapshotjob_types.go) documents
  the SnapshotJob deadline as the total scheduling, quiesce, and checkpoint
  budget, applied verbatim to the Job. An earlier Pod timer reduces that budget
  when it wins.
- [`controller.go`](../../agent/internal/controller/controller.go) already uses
  a UID-fenced Pod finalizer when Snapshot must preserve a Pod until a node
  operation is settled.
- [`podsnapshot_reconciler.go`](../../operator/internal/controller/podsnapshot_reconciler.go)
  explicitly accepts a bounded orphan risk elsewhere instead of making every
  lifecycle transition atomic.

## Recommendation and decision

Do not accept the Pod deadline as deterministic writer-exit proof. Confidence:
9/10. The formula and observed counterexamples both reject that claim.

Maintainers should choose the issue scope before implementation:

1. If #695 seeks best-effort reclamation, the Pod deadline remains viable only
   with an explicit decision to shorten the effective workload budget, define
   short-deadline behavior, and add Pod-aware failure-reason mapping. Confidence
   in this being a useful but incomplete optimization: 6/10.
2. If #695 requires deterministic preservation of termination evidence, use a
   narrowly scoped, UID-fenced source-Pod finalizer and define an administrative
   release path. This follows the existing restore precedent. Architectural
   confidence: 8/10; this experiment did not test a finalizer implementation.
3. If the bounded storage leak does not justify another lifecycle protocol,
   retain the current fail-closed warning behavior. Consistency with current
   policy: 9/10.

The local Linux/arm64 kind environment is experimental provenance, not a
condition for choosing the issue scope. The controller behavior and observed
counterexamples are sufficient to reject a deterministic guarantee from a
fixed margin.

If maintainers select the best-effort timer option, reproduce the harness on the
repository's Ubuntu/amd64 GitHub runner and exact k3s patch versions before
merging it. That qualification can confirm portability and measure behavior in
the CI environment; it cannot turn the timer into deterministic writer-exit
proof.
