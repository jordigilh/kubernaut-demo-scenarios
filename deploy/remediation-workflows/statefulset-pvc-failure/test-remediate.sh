#!/usr/bin/env bash
# Offline regression tests for fix-statefulset-pvc-v1 (#467).
#
# The scenario injector leaves a Pending PVC behind (a deleted PVC is recreated
# by the StatefulSet controller too fast), so the workflow must select a PVC
# that is absent *or* not Bound, then replace it without racing the controller.
# These tests drive remediate.sh against a mocked kubectl, with no Kubernetes
# cluster required.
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

pvc_file() { printf '%s/pvc_%s' "${STATE}" "$1"; }
pvc_phase_of() {
  if [ -f "$(pvc_file "$1")" ]; then cat "$(pvc_file "$1")"; else printf ''; fi
}

case "${cmd}" in
  get)
    res="${1:-}"
    shift || true
    case "${res}" in
      statefulset)
        case "$*" in
          *pre-scale-replicas*)
            cat "${STATE}/annotation_prescale" 2>/dev/null || printf ''
            ;;
          *readyReplicas*)
            # Readiness follows the fixture, not the script's wishes: a 3rd
            # replica only becomes ready once its PVC is Bound.
            replicas="$(cat "${STATE}/sts_replicas")"
            if [ "${replicas}" -ge 3 ] && [ "$(pvc_phase_of data-kv-store-2)" != "Bound" ]; then
              printf '%s' "$((replicas - 1))"
            else
              printf '%s' "${replicas}"
            fi
            ;;
          *spec.replicas*) cat "${STATE}/sts_replicas" ;;
          *storageClassName*) printf '%s' "${MOCK_STORAGE_CLASS:-default}" ;;
          *requests.storage*) printf '100Mi' ;;
          *accessModes*) printf '%s' "${MOCK_ACCESS_MODES:-[ReadWriteOnce]}" ;;
          *volumeMode*) printf '%s' "${MOCK_VOLUME_MODE:-}" ;;
          *dataSourceRef*|*dataSource*) printf '' ;;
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
        if [ -f "$(pvc_file "${name}")" ]; then
          case "$*" in
            *status.phase*) cat "$(pvc_file "${name}")" ;;
            *storageClassName*)
              cat "${STATE}/pvc_sc_${name}" 2>/dev/null || printf '%s' "${MOCK_STORAGE_CLASS:-default}"
              ;;
          esac
        else
          exit 1
        fi
        ;;
    esac
    exit 0
    ;;
  annotate)
    # annotate statefulset NAME -n NS key=value | key- [--overwrite]
    key=""
    for arg in "$@"; do
      case "${arg}" in
        kubernaut.ai/*) key="${arg}" ;;
      esac
    done
    case "${key}" in
      "") ;;
      *-) rm -f "${STATE}/annotation_prescale" ;;
      *=*) printf '%s' "${key#*=}" > "${STATE}/annotation_prescale" ;;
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
    if [ "${replicas}" -le 2 ]; then
      rm -f "${STATE}/pod_kv-store-2"
    fi
    exit 0
    ;;
  wait)
    target="${1:-}"
    case "${target}" in
      pod/*)
        [ ! -f "${STATE}/pod_${target#pod/}" ] && exit 0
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
      pvc/*) rm -f "$(pvc_file "${res#pvc/}")" ;;
      pod|pvc) rm -f "${STATE}/${res}_${1:-}" ;;
    esac
    exit 0
    ;;
  apply)
    file="${2:-}"
    pvc_name="$(awk '/^  name:/ {print $2; exit}' "${file}")"
    # kubectl apply is a POST for an absent object and a PATCH (and therefore
    # a different RBAC verb) for an existing one.
    if [ -f "$(pvc_file "${pvc_name}")" ]; then
      if [ "${MOCK_ALLOW_PVC_PATCH:-false}" != "true" ]; then
        printf '%s\n' 'Error from server (Forbidden): persistentvolumeclaims "'"${pvc_name}"'" is forbidden: cannot patch resource "persistentvolumeclaims"' >&2
        exit 1
      fi
      printf 'apply patch\n' >> "${STATE}/actions.log"
    else
      printf 'apply create\n' >> "${STATE}/actions.log"
    fi
    awk '/storageClassName:/ {print $2; exit}' "${file}" > "${STATE}/applied_storage_class"
    awk '/volumeMode:/ {print $2; exit}' "${file}" > "${STATE}/applied_volume_mode"
    awk '/accessModes:/ {print $2; exit}' "${file}" > "${STATE}/applied_access_modes"
    printf '%s' "${MOCK_APPLY_PHASE:-Bound}" > "$(pvc_file "${pvc_name}")"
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

# seed_state <dir> <pvc2-phase|absent> <replicas>
seed_state() {
  local dir="$1" pvc2="$2" replicas="$3"
  mkdir -p "${dir}"
  : > "${dir}/actions.log"
  printf '%s' "${replicas}" > "${dir}/sts_replicas"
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

line_of() { awk -v pat="$2" 'index($0, pat) {print NR; exit}' "$1"; }

assert_order() { # <log> <first> <second>
  local log="$1" a b
  a="$(line_of "${log}" "$2")"
  b="$(line_of "${log}" "$3")"
  [ -n "${a}" ] || fail "missing expected action: $2"
  [ -n "${b}" ] || fail "missing expected action: $3"
  [ "${a}" -lt "${b}" ] || fail "expected '$2' before '$3' (lines ${a}, ${b})"
}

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
if line_of "${state}/actions.log" "kubectl apply" >/dev/null 2>&1 \
  && [ -n "$(line_of "${state}/actions.log" "kubectl apply")" ]; then
  fail "healthy fixture mutated a PVC"
fi

# 2. #467 regression: PVC exists but is Pending -> replaced, in a safe order.
state="${TMP_DIR}/pending"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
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
# The controller-race fix is the ordering, so the ordering must be asserted.
log="${state}/actions.log"
assert_order "${log}" "kubernaut.ai/pre-scale-replicas=3" "--replicas=2"
assert_order "${log}" "--replicas=2" "delete pvc data-kv-store-2"
assert_order "${log}" "delete pvc data-kv-store-2" "apply"
assert_order "${log}" "apply" "--replicas=3"
grep -q '^apply create$' "${log}" \
  || fail "recreated PVC was applied as a patch instead of a create"
[ -f "${state}/annotation_prescale" ] \
  && fail "pre-scale annotation was not removed after a successful restore"
[ "$(cat "${state}/applied_storage_class")" = "default" ] \
  || fail "recreated PVC did not get the volumeClaimTemplate storage class"
[ "$(cat "${state}/applied_access_modes")" = "[ReadWriteOnce]" ] \
  || fail "recreated PVC did not copy the volumeClaimTemplate accessModes"

# 3. Missing PVC: recreated from the volumeClaimTemplate, then pod rescheduled.
state="${TMP_DIR}/missing"
seed_state "${state}" "absent" 3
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

# 4. Explicit TARGET_PVC overrides ordinal auto-detection.
state="${TMP_DIR}/explicit"
seed_state "${state}" "Pending" 3
printf 'Pending' > "${state}/pvc_data-kv-store-0"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-2 2>&1)" \
  || fail "explicit TARGET_PVC case exited non-zero: ${out}"
case "${out}" in
  *"Missing PVC: data-kv-store-2"*) ;;
  *) fail "explicit TARGET_PVC was not used: ${out}" ;;
esac
# Without TARGET_PVC the ordinal loop would have selected data-kv-store-0.
case "${out}" in
  *"Missing PVC: data-kv-store-0"*) fail "TARGET_PVC was overridden by auto-detection: ${out}" ;;
esac
if [ -f "${state}/pvc_data-kv-store-0" ] && [ "$(cat "${state}/pvc_data-kv-store-0")" != "Pending" ]; then
  fail "TARGET_PVC run modified the auto-detected sibling PVC"
fi

# 5. Runner RBAC: a forbidden scale must fail loudly and not touch the PVC.
state="${TMP_DIR}/forbidden-scale"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_FORBID_SCALE=true 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "forbidden scale did not fail the job"
case "${out}" in
  *Forbidden*) ;;
  *) fail "forbidden scale error was not surfaced: ${out}" ;;
esac
[ "$(cat "${state}/pvc_data-kv-store-2")" = "Pending" ] \
  || fail "PVC was replaced even though scaling failed"
case "${out}" in
  *"annotation keeps the original count"*) ;;
  *) fail "a failed restore did not escalate for manual action: ${out}" ;;
esac

# 6. A failing restore must fail the script, not exit 0 with the workload scaled down.
state="${TMP_DIR}/restore-fails"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_FAIL_RESTORE_TO=3 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a failed replica restore exited 0"
case "${out}" in
  *"Could not restore StatefulSet"*) ;;
  *) fail "failed restore was not reported: ${out}" ;;
esac
[ -f "${state}/annotation_prescale" ] \
  || fail "pre-scale annotation was dropped although replicas were not restored"

# 7. A recreated PVC that stays Pending must not be reported as success.
state="${TMP_DIR}/recreated-pending"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_APPLY_PHASE=Pending VERIFY_TIMEOUT=5 VERIFY_INTERVAL=1 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a PVC that never bound was reported as success"
case "${out}" in
  *SUCCESS*) fail "SUCCESS printed although the PVC is Pending: ${out}" ;;
esac
case "${out}" in
  *"PVC not Bound"*) ;;
  *) fail "unbound PVC was not reported in the verdict: ${out}" ;;
esac

# 8. An ordinal outside the StatefulSet's range must not grow the replica count.
state="${TMP_DIR}/ordinal-out-of-range"
seed_state "${state}" "Pending" 3
rc=0
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-7 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "out-of-range ordinal was accepted"
case "${out}" in
  *"outside the StatefulSet"*) ;;
  *) fail "out-of-range ordinal was not rejected explicitly: ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl scale")" ] \
  || fail "an out-of-range ordinal scaled the StatefulSet"

# 9. A PVC name outside the convention must be refused before any mutation.
state="${TMP_DIR}/foreign-pvc"
seed_state "${state}" "Pending" 3
rc=0
out="$(run_remediate "${state}" TARGET_PVC=mypvc 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a foreign PVC name was accepted"
case "${out}" in
  *"does not follow the StatefulSet naming convention"*) ;;
  *) fail "foreign PVC name was not rejected explicitly: ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl delete")" ] \
  || fail "a foreign PVC name caused a delete"

# 10. Same StorageClass as the template + still Pending = provisioner problem.
state="${TMP_DIR}/same-storage-class"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'default' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a provisioner-side Pending PVC was treated as remediable"
case "${out}" in
  *"provisioner is unhealthy"*) ;;
  *) fail "provisioner diagnosis was not reported: ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl delete")" ] \
  || fail "the PVC was deleted although recreating it would not help"

# 11. An interrupted run is recovered from the pre-scale annotation.
state="${TMP_DIR}/interrupted"
seed_state "${state}" "Bound" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf '3' > "${state}/annotation_prescale"
out="$(run_remediate "${state}" 2>&1)" || fail "interrupted-run recovery exited non-zero: ${out}"
case "${out}" in
  *"Found interrupted-run marker"*) ;;
  *) fail "interrupted-run marker was not detected: ${out}" ;;
esac
[ "$(cat "${state}/sts_replicas")" = "3" ] \
  || fail "interrupted run did not restore the pre-scale replica count"
[ -f "${state}/annotation_prescale" ] \
  && fail "interrupted-run marker was not cleared after recovery"
case "${out}" in
  *"All replicas are ready. No action needed."*) ;;
  *) fail "recovered run did not settle into the healthy path: ${out}" ;;
esac

# 12. Contract guards for the reporter-facing fix and the runner RBAC.
grep -Fq 'PVC_PHASE' "${REMEDIATE}" || fail "Phase 1 no longer reads .status.phase"
# shellcheck disable=SC2016  # the pattern is literal source text, not an expansion
grep -Fq '"${PVC_PHASE}" != "Bound"' "${REMEDIATE}" \
  || fail "Phase 1 no longer accepts non-Bound PVCs"
grep -Fq 'All replicas are ready. No action needed.' "${REMEDIATE}" \
  || fail "healthy early-exit guard was removed"
grep -Fq 'TARGET_RESOURCE_KIND:-}" = "PersistentVolumeClaim"' "${REMEDIATE}" \
  || fail "PVC-target branch was removed"
grep -Fq 'resources: ["statefulsets/scale"]' "${WORKFLOW}" \
  || fail "runner ClusterRole does not grant the scale subresource"
grep -Fq 'verbs: ["get", "update", "patch"]' "${WORKFLOW}" \
  || fail "runner ClusterRole does not allow updating the scale subresource"
awk '/resources: \["persistentvolumeclaims"\]/ {getline; print}' "${WORKFLOW}" \
  | grep -q 'patch' \
  || fail "runner ClusterRole cannot patch a PVC (kubectl apply on an existing claim)"
awk '/resources: \["statefulsets"\]/ {getline; print}' "${WORKFLOW}" \
  | grep -q 'patch' \
  || fail "runner ClusterRole cannot annotate the StatefulSet (pre-scale marker)"

echo "PASS: fix-statefulset-pvc-v1 selects non-Bound PVCs and replaces them deterministically"
