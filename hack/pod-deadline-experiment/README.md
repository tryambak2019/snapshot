<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# Pod and Job Deadline Experiment

This experiment records how a Pod `activeDeadlineSeconds` shorter than its
owning Job's deadline behaves on Kubernetes 1.32 and 1.34. It uses only native
Kubernetes objects so Snapshot controllers cannot affect the observations.

The harness covers a promptly scheduled Pod, delayed and permanently blocked
scheduling, competing timers, short deadlines, and graceful termination. Each
case records the final Job, Pods, events, and a polled resource timeline.

## Run

The host needs curl, Docker, kind, and jq. The harness downloads a kubectl that
matches each server version. The pinned kind node images and workload image
support both arm64 and amd64.

```bash
hack/pod-deadline-experiment/run.sh /tmp/pod-deadline-results
```

The output directory contains a combined `summary.json` and the raw evidence
for each Kubernetes minor and case. Clusters and test namespaces are disposable
and the harness removes them after collecting the evidence.

See [FINDINGS.md](FINDINGS.md) for the December 21, 2026 results and their
implications for issue #695. The host architecture is recorded there as
experimental provenance, not as a condition for choosing the issue scope.
