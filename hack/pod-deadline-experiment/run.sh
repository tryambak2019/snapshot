#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# Observe how Pod and Job active deadlines interact on supported Kubernetes
# minors. This intentionally uses only upstream Kubernetes objects: Snapshot
# behavior must not influence the controller evidence this experiment records.

set -euo pipefail

readonly RESULTS_ROOT="${1:-$(pwd)/pod-deadline-results}"
readonly BUSYBOX_IMAGE="docker.io/library/busybox:1.36.1"
readonly SCHEDULING_GATE="nvidia.com/pod-deadline-experiment"

declare -a VERSIONS=(
  "1.32|1.32.11|kindest/node:v1.32.11@sha256:5fc52d52a7b9574015299724bd68f183702956aa4a2116ae75a63cb574b35af8"
  "1.34|1.34.3|kindest/node:v1.34.3@sha256:08497ee19eace7b4b5348db5c6a1591d7752b164530a36f855cb0f2bdcbadd48"
)

required_tools=(curl docker kind jq)
for tool in "${required_tools[@]}"; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "missing required tool: ${tool}" >&2
    exit 1
  fi
done

mkdir -p "${RESULTS_ROOT}"
readonly KUBECTL_DIR="${TMPDIR:-/tmp}/snapshot-pod-deadline-kubectl"
mkdir -p "${KUBECTL_DIR}"

case "$(uname -s)" in
  Darwin) readonly KUBECTL_OS="darwin" ;;
  Linux) readonly KUBECTL_OS="linux" ;;
  *) echo "unsupported host OS: $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  arm64 | aarch64) readonly KUBECTL_ARCH="arm64" ;;
  x86_64 | amd64) readonly KUBECTL_ARCH="amd64" ;;
  *) echo "unsupported host architecture: $(uname -m)" >&2; exit 1 ;;
esac

KUBECTL_BIN=""

cluster_name=""
cleanup() {
  if [[ -n "${cluster_name}" ]]; then
    kind delete cluster --name "${cluster_name}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

now_utc() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

wait_for_pod() {
  local namespace="$1"
  local deadline=$((SECONDS + 30))
  while ((SECONDS < deadline)); do
    if "${KUBECTL_BIN}" get pod -n "${namespace}" -l experiment=pod-deadline \
      -o name 2>/dev/null | grep -q .; then
      return 0
    fi
    sleep 0.2
  done
  echo "timed out waiting for Pod in ${namespace}" >&2
  return 1
}

wait_for_job_failure() {
  local namespace="$1"
  local deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if [[ "$("${KUBECTL_BIN}" get job deadline -n "${namespace}" \
      -o jsonpath='{range .status.conditions[?(@.type=="Failed")]}{.status}{end}' \
      2>/dev/null || true)" == "True" ]]; then
      return 0
    fi
    sleep 0.2
  done
  echo "timed out waiting for Job failure in ${namespace}" >&2
  return 1
}

poll_timeline() {
  local namespace="$1"
  local output="$2"
  while true; do
    "${KUBECTL_BIN}" get jobs,pods -n "${namespace}" -o json 2>/dev/null |
      jq -c --arg observedAt "$(now_utc)" \
        '{observedAt: $observedAt, items: [.items[] | {
          apiVersion, kind, metadata: {
            name: .metadata.name,
            creationTimestamp: .metadata.creationTimestamp,
            deletionTimestamp: .metadata.deletionTimestamp
          }, spec: {
            activeDeadlineSeconds: .spec.activeDeadlineSeconds
          }, status
        }]}' >>"${output}" || true
    sleep 0.25
  done
}

write_summary() {
  local minor="$1"
  local case_name="$2"
  local job_deadline="$3"
  local pod_deadline="$4"
  local release_after="$5"
  local term_delay="$6"
  local case_dir="$7"

  jq -n \
    --arg kubernetesMinor "${minor}" \
    --arg case "${case_name}" \
    --argjson jobDeadlineSeconds "${job_deadline}" \
    --argjson podDeadlineSeconds "${pod_deadline}" \
    --arg releaseAfterSeconds "${release_after}" \
    --argjson terminationDelaySeconds "${term_delay}" \
    --slurpfile job "${case_dir}/job.json" \
    --slurpfile pods "${case_dir}/pods.json" \
    --slurpfile timeline "${case_dir}/timeline.jsonl" \
    '{
      kubernetesMinor: $kubernetesMinor,
      case: $case,
      inputs: {
        jobDeadlineSeconds: $jobDeadlineSeconds,
        podDeadlineSeconds: $podDeadlineSeconds,
        releaseAfterSeconds: $releaseAfterSeconds,
        terminationDelaySeconds: $terminationDelaySeconds
      },
      job: {
        startTime: $job[0].status.startTime,
        conditions: ($job[0].status.conditions // []),
        failed: $job[0].status.failed,
        terminating: $job[0].status.terminating
      },
      pods: [
        $pods[0].items[] | {
          name: .metadata.name,
          deletionTimestamp: .metadata.deletionTimestamp,
          phase: .status.phase,
          reason: .status.reason,
          startTime: .status.startTime,
          containerStatuses: .status.containerStatuses
        }
      ],
      lastObservedPods: [
        $timeline
        | map(.items[] | select(.kind == "Pod"))
        | last
        | select(. != null)
        | {
            name: .metadata.name,
            deletionTimestamp: .metadata.deletionTimestamp,
            phase: .status.phase,
            reason: .status.reason,
            startTime: .status.startTime,
            containerStatuses: .status.containerStatuses
          }
      ]
    }' >"${case_dir}/summary.json"
}

run_case() {
  local minor="$1"
  local case_name="$2"
  local job_deadline="$3"
  local pod_deadline="$4"
  local release_after="$5"
  local term_delay="$6"
  local namespace="deadline-${case_name}"
  local case_dir="${RESULTS_ROOT}/kubernetes-${minor}/${case_name}"
  local gate_yaml=""

  mkdir -p "${case_dir}"
  "${KUBECTL_BIN}" create namespace "${namespace}" >/dev/null

  if [[ "${release_after}" != "none" ]]; then
    gate_yaml=$(cat <<EOF
      schedulingGates:
        - name: ${SCHEDULING_GATE}
EOF
)
  fi

  "${KUBECTL_BIN}" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: deadline
  namespace: ${namespace}
  labels:
    experiment: pod-deadline
spec:
  activeDeadlineSeconds: ${job_deadline}
  backoffLimit: 0
  template:
    metadata:
      labels:
        experiment: pod-deadline
    spec:
      activeDeadlineSeconds: ${pod_deadline}
      terminationGracePeriodSeconds: 10
      restartPolicy: Never
${gate_yaml}
      containers:
        - name: sleeper
          image: ${BUSYBOX_IMAGE}
          command:
            - /bin/sh
            - -c
            - |
              trap 'sleep ${term_delay}; exit 0' TERM
              while true; do sleep 1; done
EOF

  wait_for_pod "${namespace}"
  poll_timeline "${namespace}" "${case_dir}/timeline.jsonl" &
  local poll_pid=$!

  if [[ "${release_after}" != "none" && "${release_after}" != "never" ]]; then
    sleep "${release_after}"
    local pod_name
    pod_name=$("${KUBECTL_BIN}" get pod -n "${namespace}" -l experiment=pod-deadline \
      -o jsonpath='{.items[0].metadata.name}')
    "${KUBECTL_BIN}" patch pod "${pod_name}" -n "${namespace}" --type=json \
      -p='[{"op":"remove","path":"/spec/schedulingGates"}]' >/dev/null
  fi

  local outcome="terminal"
  if ! wait_for_job_failure "${namespace}"; then
    outcome="timeout"
  fi
  sleep 2
  kill "${poll_pid}" >/dev/null 2>&1 || true
  wait "${poll_pid}" 2>/dev/null || true

  "${KUBECTL_BIN}" get job deadline -n "${namespace}" -o json >"${case_dir}/job.json"
  "${KUBECTL_BIN}" get pods -n "${namespace}" -l experiment=pod-deadline -o json \
    >"${case_dir}/pods.json"
  "${KUBECTL_BIN}" get events -n "${namespace}" --sort-by=.metadata.creationTimestamp -o json \
    >"${case_dir}/events.json"
  printf '%s\n' "${outcome}" >"${case_dir}/outcome.txt"
  write_summary "${minor}" "${case_name}" "${job_deadline}" "${pod_deadline}" \
    "${release_after}" "${term_delay}" "${case_dir}"

  "${KUBECTL_BIN}" delete namespace "${namespace}" --wait=false >/dev/null
}

for version in "${VERSIONS[@]}"; do
  IFS='|' read -r minor patch_version node_image <<<"${version}"
  cluster_name="deadline-${minor//./-}"
  KUBECTL_BIN="${KUBECTL_DIR}/kubectl-${patch_version}"

  if [[ ! -x "${KUBECTL_BIN}" ]]; then
    curl -fsSLo "${KUBECTL_BIN}" \
      "https://dl.k8s.io/release/v${patch_version}/bin/${KUBECTL_OS}/${KUBECTL_ARCH}/kubectl"
    chmod +x "${KUBECTL_BIN}"
  fi

  kind create cluster --name "${cluster_name}" --image "${node_image}" --wait 90s
  docker pull "${BUSYBOX_IMAGE}" >/dev/null
  kind load docker-image --name "${cluster_name}" "${BUSYBOX_IMAGE}"
  mkdir -p "${RESULTS_ROOT}/kubernetes-${minor}"
  "${KUBECTL_BIN}" version -o json >"${RESULTS_ROOT}/kubernetes-${minor}/version.json"

  # Baseline: the Pod deadline is comfortably earlier than the Job deadline.
  run_case "${minor}" prompt 20 8 none 0
  # Scheduling consumes most of the Job budget before the Pod timer begins.
  run_case "${minor}" slow-scheduling 20 8 14 0
  # The Job deadline arrives while Pod deadline termination is still graceful.
  run_case "${minor}" timer-race 12 8 none 6
  # Both deadlines are deliberately short to expose minimum-budget behavior.
  run_case "${minor}" short-deadlines 4 2 none 0
  # A Pod without status.startTime cannot resolve its own active deadline.
  run_case "${minor}" never-scheduled 8 3 never 0
  # Observe statuses after a nonzero, but non-racing, graceful termination.
  run_case "${minor}" graceful-termination 20 8 none 4

  kind delete cluster --name "${cluster_name}"
  cluster_name=""
done

jq -s '.' "${RESULTS_ROOT}"/kubernetes-*/*/summary.json \
  >"${RESULTS_ROOT}/summary.json"

echo "results written to ${RESULTS_ROOT}"
