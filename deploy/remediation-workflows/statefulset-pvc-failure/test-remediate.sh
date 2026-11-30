#!/usr/bin/env bash
# Offline regression tests for fix-statefulset-pvc-v1 (#467).
#
# The scenario injector leaves a Pending PVC behind (a deleted PVC is recreated
# by the StatefulSet controller too fast), so the workflow must select a PVC
# that is absent *or* not Bound. These tests drive remediate.sh against a mocked
# kubectl, with no Kubernetes cluster required.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMEDIATE="${SCRIPT_DIR}/remediate.sh"
WORKFLOW="${SCRIPT_DIR}/statefulset-pvc-failure.yaml"
TMP_DIR="$(mktemp -d)"
MOCK_BIN="${TMP_DIR}/bin"
mkdir -p "${MOCK_BIN}"
trap 'rm -rf "${TMP_DIR}"' EXIT

cat > "${MOCK_BIN}/kubectl" <<'MOCK_KUBECTL'
#!/usr/bin/env bash
set -uo pipefail

STATE="${MOCK_STATE:?}"
printf 'kubectl %s\n' "$*" >> "${STATE}/actions.log"

cmd="${1:-}"
shift || true

case "${cmd}" in
  get)
    res="${1:-}"
    shift || true
    case "${res}" in
      statefulset)
        case "$*" in
          *readyReplicas*) cat "${STATE}/sts_ready" ;;
          *spec.replicas*) cat "${STATE}/sts_replicas" ;;
          *storageClassName*) printf '%s' "${MOCK_STORAGE_CLASS:-default}" ;;
          *requests.storage*) printf '100Mi' ;;
          *metadata.name*) printf 'data' ;;
        esac
        ;;
      pods)
        if [ -f "${STATE}/pod_kv-store-2" ]; then
          printf 'pod/kv-store-2\n'
        fi
        ;;
      pvc|pvc/*)
        name="${res#pvc/}"
        if [ "${name}" = "pvc" ]; then
          name="${1:-}"
          shift || true
        fi
        if [ -f "${STATE}/pvc_${name}" ]; then
          case "$*" in
            *status.phase*) cat "${STATE}/pvc_${name}" ;;
          esac
        else
          exit 1
        fi
        ;;
    esac
    exit 0
    ;;
  scale)
    if [ "${MOCK_FORBID_SCALE:-false}" = "true" ]; then
      printf '%s\n' 'Error from server (Forbidden): statefulsets.apps "kv-store" is forbidden: User "system:serviceaccount:kubernaut-workflows:fix-statefulset-pvc-v1-runner" cannot update resource "statefulsets/scale" in API group "apps"' >&2
      exit 1
    fi
    replicas="${MOCK_STS_REPLICAS:-3}"
    for arg in "$@"; do
      case "${arg}" in
        --replicas=*) replicas="${arg#--replicas=}" ;;
      esac
    done
    if [ "${replicas}" = "${MOCK_FAIL_RESTORE_TO:-}" ]; then
      printf '%s\n' 'error: unable to scale: the server is currently unable to handle the request' >&2
      exit 1
    fi
    printf '%s' "${replicas}" > "${STATE}/sts_replicas"
    if [ "${replicas}" -ge 3 ]; then
      printf '3' > "${STATE}/sts_ready"
      rm -f "${STATE}/pod_kv-store-2"
    else
      printf '2' > "${STATE}/sts_ready"
      rm -f "${STATE}/pod_kv-store-2"
    fi
    exit 0
    ;;
  wait)
    # --for=delete pod/<name>
    target="${1:-}"
    shift || true
    case "${target}" in
      pod/*)
        name="${target#pod/}"
        [ ! -f "${STATE}/pod_${name}" ] && exit 0
        exit 1
        ;;
    esac
    exit 0
    ;;
  delete)
    res="${1:-}"
    shift || true
    case "${res}" in
      pod/*) rm -f "${STATE}/pod_${res#pod/}" ;;
      pvc/*) rm -f "${STATE}/pvc_${res#pvc/}" ;;
      pod|pvc)
        rm -f "${STATE}/${res}_${1:-}"
        ;;
    esac
    exit 0
    ;;
  apply)
    file="${2:-}"
    pvc_name="$(awk '/^  name:/ {print $2; exit}' "${file}")"
    storage_class="$(awk '/storageClassName:/ {print $2; exit}' "${file}")"
    printf '%s' "${storage_class}" > "${STATE}/applied_storage_class"
    printf 'Bound' > "${STATE}/pvc_${pvc_name}"
    exit 0
    ;;
esac
exit 0
MOCK_KUBECTL
chmod +x "${MOCK_BIN}/kubectl"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# seed_state <case-dir> <pvc2-phase|absent> <ready-replicas>
seed_state() {
  local dir="$1" pvc2="$2" ready="$3"
  mkdir -p "${dir}"
  : > "${dir}/actions.log"
  printf '%s' "${ready}" > "${dir}/sts_ready"
  printf '3' > "${dir}/sts_replicas"
  if [ "${pvc2}" = "absent" ]; then
    : > "${dir}/pod_kv-store-2"
  else
    printf '%s' "${pvc2}" > "${dir}/pvc_data-kv-store-2"
    : > "${dir}/pod_kv-store-2"
  fi
}

run_remediate() {
  local state="$1"
  shift
  PATH="${MOCK_BIN}:${PATH}" MOCK_STATE="${state}" \
    TARGET_RESOURCE_NAME=kv-store \
    TARGET_RESOURCE_KIND=StatefulSet \
    TARGET_RESOURCE_NAMESPACE=demo-keystore \
    env "$@" "${REMEDIATE_SHELL:-sh}" "${REMEDIATE}"
}

log_of() { cat "$1/actions.log"; }

# 1. Healthy fixture: every PVC is Bound -> no-op, nothing mutated.
state="${TMP_DIR}/healthy"
seed_state "${state}" "Bound" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
out="$(run_remediate "${state}" 2>&1)" || fail "healthy fixture exited non-zero: ${out}"
case "${out}" in
  *"All replicas are ready. No action needed."*) ;;
  *) fail "healthy fixture did not short-circuit: ${out}" ;;
esac
if log_of "${state}" | grep -q '^kubectl apply'; then
  fail "healthy fixture mutated a PVC"
fi

# 2. #467 regression: PVC exists but is Pending -> selected, replaced, scaled back.
state="${TMP_DIR}/pending"
seed_state "${state}" "Pending" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
out="$(run_remediate "${state}" 2>&1)" || fail "Pending PVC case exited non-zero: ${out}"
case "${out}" in
  *"Unbound PVC: data-kv-store-2 (phase=Pending)"*) ;;
  *) fail "Pending PVC was not selected: ${out}" ;;
esac
case "${out}" in
  *"Deleting broken PVC data-kv-store-2"*) ;;
  *) fail "Pending branch did not delete the broken PVC: ${out}" ;;
esac
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "Pending PVC case did not converge: ${out}" ;;
esac
[ "$(cat "${state}/applied_storage_class")" = "default" ] \
  || fail "recreated PVC did not get the volumeClaimTemplate storage class"
[ "$(cat "${state}/sts_replicas")" = "3" ] \
  || fail "StatefulSet replicas were not restored"

# 3. Missing PVC: created from the volumeClaimTemplate, then pod rescheduled.
state="${TMP_DIR}/missing"
seed_state "${state}" "absent" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
out="$(run_remediate "${state}" 2>&1)" || fail "missing PVC case exited non-zero: ${out}"
case "${out}" in
  *"Unbound PVC: data-kv-store-2 (phase=absent)"*) ;;
  *) fail "absent PVC was not selected: ${out}" ;;
esac
[ "$(cat "${state}/pvc_data-kv-store-2")" = "Bound" ] \
  || fail "missing PVC was not recreated"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "missing PVC case did not converge: ${out}" ;;
esac

# 4. Explicit TARGET_PVC is honoured over ordinal detection.
state="${TMP_DIR}/explicit"
seed_state "${state}" "Pending" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-2 2>&1)" \
  || fail "explicit TARGET_PVC case exited non-zero: ${out}"
case "${out}" in
  *"Missing PVC: data-kv-store-2"*) ;;
  *) fail "explicit TARGET_PVC was not used: ${out}" ;;
esac

# 5. Runner RBAC must allow the scale subresource: kubectl scale authorizes
#    statefulsets/scale separately from statefulsets.
state="${TMP_DIR}/forbidden-scale"
seed_state "${state}" "Pending" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
rc=0
out="$(run_remediate "${state}" MOCK_FORBID_SCALE=true 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "forbidden scale did not fail the job"
case "${out}" in
  *Forbidden*) ;;
  *) fail "forbidden scale error was not surfaced: ${out}" ;;
esac
case "${out}" in
  *"manual scale to 3 required"*) ;;
  *) fail "a failed restore did not escalate for manual action: ${out}" ;;
esac

# 6. A failing restore must fail the script and say so, not exit 0 with the
#    workload still scaled down.
state="${TMP_DIR}/restore-fails"
seed_state "${state}" "Pending" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
rc=0
out="$(run_remediate "${state}" MOCK_FAIL_RESTORE_TO=3 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a failed replica restore exited 0"
case "${out}" in
  *"Could not restore StatefulSet"*) ;;
  *) fail "failed restore was not reported: ${out}" ;;
esac
case "${out}" in
  *"manual scale to 3 required"*) ;;
  *) fail "failed restore did not escalate for manual action: ${out}" ;;
esac

# 7. Contract guards for the reporter-facing fix.
grep -Fq 'PVC_PHASE' "${REMEDIATE}" || fail "Phase 1 no longer reads .status.phase"
grep -Fq '"${PVC_PHASE}" != "Bound"' "${REMEDIATE}" \
  || fail "Phase 1 no longer accepts non-Bound PVCs"
grep -Fq 'All replicas are ready. No action needed.' "${REMEDIATE}" \
  || fail "healthy early-exit guard was removed"
grep -Fq 'TARGET_RESOURCE_KIND:-}" = "PersistentVolumeClaim"' "${REMEDIATE}" \
  || fail "PVC-target branch was removed"
grep -Fq 'statefulsets/scale' "${WORKFLOW}" \
  || fail "runner ClusterRole does not grant the scale subresource"

echo "PASS: fix-statefulset-pvc-v1 selects non-Bound PVCs and replaces them deterministically"
