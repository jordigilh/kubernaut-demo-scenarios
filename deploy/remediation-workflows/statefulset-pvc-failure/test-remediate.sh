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
# A PVC stuck in Termination stays present for a few polls, as on a real cluster
# while its pvc-protection finalizer clears.
pvc_poll() {
  if [ -f "${STATE}/pvc_polls" ]; then
    polls="$(cat "${STATE}/pvc_polls")"
    polls=$((polls + 1))
    printf '%s' "${polls}" > "${STATE}/pvc_polls"
    if [ "${polls}" -ge "${MOCK_PVC_STUCK_POLLS:-1}" ]; then
      rm -f "${STATE}/pvc_polls"
      rm -f "${STATE}/pvc_data-kv-store-2"
    fi
  fi
}
pvc_phase_of() {
  local f
  f="$(pvc_file "$1")"
  [ -f "${f}" ] || { printf ''; return; }
  if [ -n "${MOCK_BIND_AFTER_POLLS:-}" ] && [ "$1" = "data-kv-store-2" ] \
    && [ "$(cat "${f}")" != "Bound" ]; then
    polls="$(cat "${STATE}/bind_polls" 2>/dev/null || printf '0')"
    polls=$((polls + 1))
    printf '%s' "${polls}" > "${STATE}/bind_polls"
    if [ "${polls}" -gt "${MOCK_BIND_AFTER_POLLS}" ]; then
      printf 'Bound' > "${f}"
    fi
  fi
  cat "${f}"
}

ready_replicas() {
  # Readiness follows the fixture: the StatefulSet is ready only when every
  # ordinal below spec.replicas has a Bound claim. A lag counter models the
  # delay between the claim binding and the pod becoming ready.
  replicas="$(cat "${STATE}/sts_replicas")"
  if [ -n "${MOCK_READY_FORCE:-}" ]; then
    printf '%s' "${MOCK_READY_FORCE}"
    return
  fi
  if [ -n "${MOCK_READY_OVERRIDE:-}" ] && [ -f "${STATE}/applied" ]; then
    printf '%s' "${MOCK_READY_OVERRIDE}"
    return
  fi
  ready=0
  i=0
  while [ "${i}" -lt "${replicas}" ]; do
    if [ -f "$(pvc_file "data-kv-store-${i}")" ] \
      && [ "$(cat "$(pvc_file "data-kv-store-${i}")")" = "Bound" ]; then
      ready=$((ready + 1))
    fi
    i=$((i + 1))
  done
  if [ -n "${MOCK_READY_LAG:-}" ] \
    && [ "$(cat "$(pvc_file data-kv-store-2)" 2>/dev/null || true)" = "Bound" ]; then
    lag="$(cat "${STATE}/ready_lag" 2>/dev/null || printf '0')"
    if [ "${lag}" -gt 0 ]; then
      printf '%s' "$((lag - 1))" > "${STATE}/ready_lag"
      printf '%s' "$((ready - 1))"
      return
    fi
  fi
  printf '%s' "${ready}"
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
          *volumeClaimTemplates\[\*\]*metadata.name*)
            printf '%s\n' ${MOCK_VCT_NAMES-data}
            ;;
          *persistentVolumeClaimRetentionPolicy.whenScaled*)
            if [ "${MOCK_RETENTION_READ_FAIL:-false}" = "true" ]; then
              printf '%s\n' 'Error from server: etcdserver: request timed out' >&2
              exit 1
            fi
            printf '%s' "${MOCK_RETENTION_POLICY:-}"
            ;;
          *volumeClaimTemplates\[0\].spec}*)
            printf '%s' "${MOCK_VCT_SPEC_FIELDS:-map[accessModes:[ReadWriteOnce] resources:map[requests:map[storage:100Mi]]]}"
            ;;
          *readyReplicas*) ready_replicas ;;
          *spec.replicas*) cat "${STATE}/sts_replicas" ;;
          *storageClassName*) printf '%s' "${MOCK_STORAGE_CLASS-default}" ;;
          *requests.storage*) printf '100Mi' ;;
          *accessModes*) printf '%s' "${MOCK_ACCESS_MODES:-[ReadWriteOnce]}" ;;
          *volumeMode*) printf '%s' "${MOCK_VOLUME_MODE:-}" ;;
          *dataSourceRef.kind}*) printf '%s' "${MOCK_DS_REF_KIND:-}" ;;
          *dataSourceRef.name}*) printf '%s' "${MOCK_DS_REF_NAME:-}" ;;
          *dataSourceRef.apiGroup}*) printf '%s' "${MOCK_DS_REF_API_GROUP:-}" ;;
          *dataSourceRef.namespace}*) printf '%s' "${MOCK_DS_REF_NAMESPACE:-}" ;;
          *dataSource.kind}*) printf '%s' "${MOCK_DS_KIND:-}" ;;
          *dataSource.name}*) printf '%s' "${MOCK_DS_NAME:-}" ;;
          *dataSource.apiGroup}*) printf '%s' "${MOCK_DS_API_GROUP:-}" ;;
          *metadata.name*) printf 'data' ;;
        esac
        ;;
      storageclass|storageclasses)
        if [ "${MOCK_SC_READ_FAIL:-false}" = "true" ]; then
          printf '%s\n' 'Error from server (Forbidden): storageclasses.storage.k8s.io is forbidden' >&2
          exit 1
        fi
        if [ -n "${MOCK_DEFAULT_SC_MULTI:-}" ]; then
          for sc in ${MOCK_DEFAULT_SC_MULTI}; do
            printf '%s true -\n' "${sc}"
          done
        elif [ -n "${MOCK_DEFAULT_SC:-}" ]; then
          printf '%s true -\n' "${MOCK_DEFAULT_SC}"
        elif [ -n "${MOCK_STORAGE_CLASSES:-}" ]; then
          for sc in ${MOCK_STORAGE_CLASSES}; do
            printf '%s - -\n' "${sc}"
          done
        fi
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
        pvc_poll
        if [ -f "$(pvc_file "${name}")" ]; then
          case "$*" in
            *status.phase*) pvc_phase_of "${name}" ;;
            *storageClassName*)
              cat "${STATE}/pvc_sc_${name}" 2>/dev/null || printf '%s' "${MOCK_STORAGE_CLASS-default}"
              ;;
            *volumeName*) printf '%s' "${MOCK_PVC_VOLUME_NAME:-}" ;;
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
      if [ -n "${MOCK_POD_STUCK_POLLS:-}" ]; then
        # A terminating pod survives the scale-down until the wait polls expire.
        : > "${STATE}/pod_polls"
      else
        rm -f "${STATE}/pod_kv-store-2"
      fi
    fi
    exit 0
    ;;
  wait)
    # wait --for=delete pod/<name> ... -- the target follows the flag.
    target=""
    for arg in "$@"; do
      case "${arg}" in
        pod/*|pvc/*) target="${arg}" ;;
      esac
    done
    case "${target}" in
      pod/*)
        name="${target#pod/}"
        if [ -n "${MOCK_POD_STUCK_POLLS:-}" ] && [ -f "${STATE}/pod_${name}" ]; then
          polls="$(cat "${STATE}/pod_polls" 2>/dev/null || printf '0')"
          polls=$((polls + 1))
          printf '%s' "${polls}" > "${STATE}/pod_polls"
          if [ "${polls}" -ge "${MOCK_POD_STUCK_POLLS}" ]; then
            rm -f "${STATE}/pod_${name}"
          fi
        fi
        [ ! -f "${STATE}/pod_${name}" ] && exit 0
        exit 1
        ;;
    esac
    exit 0
    ;;
  delete)
    res="${1:-}"
    shift || true
    name=""
    case "${res}" in
      pod/*|pvc/*) name="${res#*/}" ;;
      pod|pvc) name="${1:-}" ;;
    esac
    kind="${res%%/*}"
    case "${kind}" in
      pod)
        if [ -n "${MOCK_POD_STUCK_POLLS:-}" ]; then
          : > "${STATE}/pod_polls"
        else
          rm -f "${STATE}/pod_${name}"
        fi
        ;;
      pvc)
        if [ -n "${MOCK_PVC_STUCK_POLLS:-}" ]; then
          printf 'Pending' > "$(pvc_file "${name}")"
          printf '0' > "${STATE}/pvc_polls"
        else
          rm -f "$(pvc_file "${name}")"
        fi
        ;;
    esac
    exit 0
    ;;
  apply)
    file="${2:-}"
    pvc_name="$(awk '/^  name:/ {print $2; exit}' "${file}")"
    if [ "${MOCK_FORBID_PVC_CREATE:-false}" = "true" ] && [ ! -f "$(pvc_file "${pvc_name}")" ]; then
      printf '%s\n' 'Error from server (Forbidden): persistentvolumeclaims is forbidden: cannot create resource "persistentvolumeclaims"' >&2
      exit 1
    fi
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
    # Keep the raw line so tests can tell YAML null (`storageClassName:`) from an
    # empty string (`storageClassName: ""`).
    awk '/^  storageClassName:/ {print; exit}' "${file}" > "${STATE}/applied_sc_line"
    if grep -q '^  storageClassName:' "${file}"; then
      printf 'yes' > "${STATE}/applied_has_sc_key"
    else
      printf 'no' > "${STATE}/applied_has_sc_key"
    fi
    awk '/volumeMode:/ {print $2; exit}' "${file}" > "${STATE}/applied_volume_mode"
    awk '/accessModes:/ {print $2; exit}' "${file}" > "${STATE}/applied_access_modes"
    awk '/^  namespace:/ {print $2; exit}' "${file}" > "${STATE}/applied_namespace"
    awk '/dataSourceRef:/ {print "dataSourceRef"; exit} /dataSource:/ {print "dataSource"; exit}' \
      "${file}" > "${STATE}/applied_datasource_kind"
    awk '/^    kind:|^    name:|^    apiGroup:|^    namespace:/ {print}' "${file}" \
      > "${STATE}/applied_datasource_fields"
    printf '%s' "${MOCK_APPLY_PHASE:-Bound}" > "$(pvc_file "${pvc_name}")"
    : > "${STATE}/applied"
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

assert_between() { # <log> <start> <end> <pattern>
  local log="$1" start end
  start="$(line_of "${log}" "$2")"
  end="$(line_of "${log}" "$3")"
  awk -v s="${start}" -v e="${end}" -v pat="$4" \
    'NR > s && NR < e && index($0, pat) {found=1} END {exit !found}' "${log}" \
    || fail "expected '$4' between '$2' and '$3'"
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
[ -z "$(line_of "${state}/actions.log" "kubectl apply")" ] \
  || fail "healthy fixture mutated a PVC"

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
assert_order "${log}" "--replicas=2" "wait --for=delete pod/kv-store-2"
assert_order "${log}" "wait --for=delete pod/kv-store-2" "delete pvc data-kv-store-2"
assert_order "${log}" "delete pvc data-kv-store-2" "apply"
assert_order "${log}" "apply" "--replicas=3"
# The wait loop between deleting and recreating is what turns a Terminating
# claim into a clean wait instead of an apply-over.
assert_between "${log}" "delete pvc data-kv-store-2" "apply" "kubectl get pvc data-kv-store-2"
grep -q '^apply create$' "${log}" \
  || fail "recreated PVC was applied as a patch instead of a create"
[ -f "${state}/annotation_prescale" ] \
  && fail "pre-scale annotation was not removed after a successful restore"
[ "$(cat "${state}/applied_storage_class")" = "default" ] \
  || fail "recreated PVC did not get the volumeClaimTemplate storage class"
[ "$(cat "${state}/applied_has_sc_key")" = "yes" ] \
  || fail "recreated PVC omitted its storage class"
[ "$(cat "${state}/applied_access_modes")" = "[ReadWriteOnce]" ] \
  || fail "recreated PVC did not copy the volumeClaimTemplate accessModes"
[ "$(cat "${state}/applied_namespace")" = "demo-keystore" ] \
  || fail "recreated PVC did not carry its namespace"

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

# 4. The claim is recreated with the template's volumeMode, data source and an
#    unset storage class (the fixture's own VCT declares none).
state="${TMP_DIR}/template-shape"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" \
  MOCK_STORAGE_CLASS='' \
  MOCK_DEFAULT_SC=standard \
  MOCK_VOLUME_MODE=Block \
  MOCK_DS_REF_KIND=VolumeSnapshot \
  MOCK_DS_REF_NAME=snap-1 \
  MOCK_DS_REF_API_GROUP=snapshot.storage.k8s.io \
  MOCK_DS_REF_NAMESPACE=snap-ns 2>&1)" || fail "template-shape case exited non-zero: ${out}"
[ -z "$(cat "${state}/applied_storage_class")" ] \
  || fail "an unset template storage class was replaced with a value"
[ "$(cat "${state}/applied_has_sc_key")" = "no" ] \
  || fail "an unset template storage class was emitted as an empty storageClassName (disables dynamic provisioning)"
[ "$(cat "${state}/applied_volume_mode")" = "Block" ] \
  || fail "volumeMode was not copied from the volumeClaimTemplate"
[ "$(cat "${state}/applied_datasource_kind")" = "dataSourceRef" ] \
  || fail "dataSourceRef was not preserved as dataSourceRef"
grep -q 'kind: VolumeSnapshot' "${state}/applied_datasource_fields" \
  || fail "data source kind was not copied"
grep -q 'apiGroup: snapshot.storage.k8s.io' "${state}/applied_datasource_fields" \
  || fail "data source apiGroup was dropped"
grep -q 'namespace: snap-ns' "${state}/applied_datasource_fields" \
  || fail "data source namespace was dropped"

# 5. Explicit TARGET_PVC overrides ordinal auto-detection.
state="${TMP_DIR}/explicit"
seed_state "${state}" "Pending" 3
printf 'Pending' > "${state}/pvc_data-kv-store-0"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-2 \
  VERIFY_TIMEOUT=2 VERIFY_INTERVAL=1 2>&1)" || rc=$?
case "${out}" in
  *"Missing PVC: data-kv-store-2"*) ;;
  *) fail "explicit TARGET_PVC was not used: ${out}" ;;
esac
# Without TARGET_PVC the ordinal loop would have selected data-kv-store-0.
case "${out}" in
  *"Missing PVC: data-kv-store-0"*) fail "TARGET_PVC was overridden by auto-detection: ${out}" ;;
esac
[ "$(cat "${state}/pvc_data-kv-store-0")" = "Pending" ] \
  || fail "TARGET_PVC run modified the auto-detected sibling PVC"
# The sibling is still unbound, so the run must NOT claim success -- and must
# name the sibling rather than a bare warning.
[ "${rc}" -ne 0 ] || fail "an unready StatefulSet was reported as success"
case "${out}" in
  *"Another claim of this StatefulSet is also not Bound: data-kv-store-0"*) ;;
  *) fail "the still-unbound sibling was not named: ${out}" ;;
esac

# 6. Runner RBAC: a forbidden scale must fail loudly and not touch the PVC.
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

# 7. A failing restore must fail the script, not exit 0 with the workload scaled down.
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

# 8. A recreated PVC that stays Pending must not be reported as success.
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

# 9. Readiness alone must not be enough: replicas ready while the PVC is Pending
#    still fails, isolating the PVC Bound leg of the verdict.
state="${TMP_DIR}/ready-but-unbound"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_APPLY_PHASE=Pending MOCK_READY_OVERRIDE=3 \
  VERIFY_TIMEOUT=5 VERIFY_INTERVAL=1 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "ready replicas with an unbound PVC were reported as success"
case "${out}" in
  *SUCCESS*) fail "SUCCESS printed with an unbound PVC: ${out}" ;;
esac
case "${out}" in
  *"PVC not Bound"*) ;;
  *) fail "the PVC Bound verdict leg is not enforced: ${out}" ;;
esac

# 10. An ordinal outside the StatefulSet's range must not grow the replica count.
for ordinal in 3 7; do
  state="${TMP_DIR}/ordinal-${ordinal}"
  seed_state "${state}" "Pending" 3
  rc=0
  out="$(run_remediate "${state}" "TARGET_PVC=data-kv-store-${ordinal}" 2>&1)" || rc=$?
  [ "${rc}" -ne 0 ] || fail "out-of-range ordinal ${ordinal} was accepted"
  case "${out}" in
    *"outside the StatefulSet"*) ;;
    *) fail "out-of-range ordinal ${ordinal} was not rejected explicitly: ${out}" ;;
  esac
  [ -z "$(line_of "${state}/actions.log" "kubectl scale")" ] \
    || fail "out-of-range ordinal ${ordinal} scaled the StatefulSet"
done

# 11. A leading zero would name a pod that never exists.
state="${TMP_DIR}/leading-zero"
seed_state "${state}" "Pending" 3
rc=0
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-07 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a leading-zero ordinal was accepted"
case "${out}" in
  *"non-canonical ordinal"*) ;;
  *) fail "leading-zero ordinal was not rejected explicitly: ${out}" ;;
esac

# 12. A PVC name outside the convention must be refused before any mutation.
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

# 13. Same effective StorageClass as the template, no volumeName, still Pending =
#     provisioner problem; refuse instead of recreating the same claim. The
#     scenario's own template declares no storage class, so the cluster default
#     is what the claim ends up with.
state="${TMP_DIR}/same-storage-class"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'standard' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_DEFAULT_SC=standard PVC_BINDING_GRACE=0 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a provisioner-side Pending PVC was treated as remediable"
case "${out}" in
  *"did not bind within"*) ;;
  *) fail "provisioner diagnosis was not reported: ${out}" ;;
esac
case "${out}" in
  *"pod can be scheduled"*) ;;
  *) fail "the diagnosis does not mention pod schedulability (WaitForFirstConsumer): ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl delete")" ] \
  || fail "the PVC was deleted although recreating it would not help"

# 14. ...but a stale volumeName means the claim points at a dead PV, which
#     replacement does fix.
state="${TMP_DIR}/stale-volume-name"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'standard' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_DEFAULT_SC=standard \
  MOCK_PVC_VOLUME_NAME=pvc-deadbeef 2>&1)" \
  || fail "a stale volumeName case exited non-zero: ${out}"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "a claim bound to a dead volume was not repaired: ${out}" ;;
esac

# 15. Multi-template StatefulSets are refused with an accurate reason.
state="${TMP_DIR}/multi-template"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
rc=0
out="$(run_remediate "${state}" MOCK_VCT_NAMES='data logs' 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a multi-template StatefulSet was accepted"
case "${out}" in
  *"exactly one template is supported"*) ;;
  *) fail "multi-template refusal was not explicit: ${out}" ;;
esac

# 16. An interrupted run is recovered from the pre-scale annotation, waiting for
#     readiness rather than falling through to "All PVCs are Bound".
state="${TMP_DIR}/interrupted"
seed_state "${state}" "Bound" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf '3' > "${state}/annotation_prescale"
printf '3' > "${state}/ready_lag"
out="$(run_remediate "${state}" MOCK_READY_LAG=3 VERIFY_TIMEOUT=10 VERIFY_INTERVAL=1 2>&1)" \
  || fail "interrupted-run recovery exited non-zero: ${out}"
case "${out}" in
  *"Found interrupted-run marker"*) ;;
  *) fail "interrupted-run marker was not detected: ${out}" ;;
esac
[ "$(cat "${state}/sts_replicas")" = "3" ] \
  || fail "interrupted run did not restore the pre-scale replica count"
[ -f "${state}/annotation_prescale" ] \
  && fail "interrupted-run marker was not cleared after recovery"
case "${out}" in
  *"no unbound PVC to repair"*) fail "recovery fell through to the all-Bound error: ${out}" ;;
esac

# 17. Recovery that never becomes ready must say so, not claim the wrong cause.
state="${TMP_DIR}/recovery-plateau"
seed_state "${state}" "Bound" 2
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf '3' > "${state}/annotation_prescale"
printf '9' > "${state}/ready_lag"
rc=0
out="$(run_remediate "${state}" MOCK_READY_LAG=9 VERIFY_TIMEOUT=2 VERIFY_INTERVAL=1 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a recovery that never became ready exited 0"
case "${out}" in
  *"no unbound PVC to repair"*) fail "recovery reported the wrong cause: ${out}" ;;
esac
case "${out}" in
  *"claim repair already completed"*) ;;
  *) fail "recovery plateau was not diagnosed truthfully: ${out}" ;;
esac

# 18. A stale marker must never shrink a StatefulSet someone else scaled up.
state="${TMP_DIR}/stale-marker"
seed_state "${state}" "Bound" 5
for i in 0 1 2 3 4; do
  printf 'Bound' > "${state}/pvc_data-kv-store-${i}"
done
printf '3' > "${state}/annotation_prescale"
out="$(run_remediate "${state}" 2>&1)" || fail "stale-marker case exited non-zero: ${out}"
case "${out}" in
  *"leaving replicas unchanged"*) ;;
  *) fail "a stale marker was not detected: ${out}" ;;
esac
[ "$(cat "${state}/sts_replicas")" = "5" ] \
  || fail "a stale marker downscaled the StatefulSet"
[ -z "$(line_of "${state}/actions.log" "kubectl scale")" ] \
  || fail "a stale marker triggered a scale call"
[ -f "${state}/annotation_prescale" ] \
  && fail "stale marker was not cleared"

# 19. A garbage marker is ignored and cleared, and never reaches kubectl scale.
state="${TMP_DIR}/garbage-marker"
seed_state "${state}" "Bound" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'abc' > "${state}/annotation_prescale"
out="$(run_remediate "${state}" 2>&1)" || fail "garbage-marker case exited non-zero: ${out}"
case "${out}" in
  *"Ignoring unusable"*) ;;
  *) fail "garbage marker was not rejected: ${out}" ;;
esac
[ -f "${state}/annotation_prescale" ] && fail "garbage marker was not cleared"
[ -z "$(line_of "${state}/actions.log" "kubectl scale")" ] \
  || fail "a garbage marker triggered a scale call"

# 20. A failure after the pre-scale marker is written, where the restore
#     succeeds, must still clear the marker.
state="${TMP_DIR}/trap-restores"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_FORBID_PVC_CREATE=true 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a forbidden PVC create exited 0"
[ "$(cat "${state}/sts_replicas")" = "3" ] \
  || fail "the EXIT trap did not restore replicas"
[ -f "${state}/annotation_prescale" ] \
  && fail "the EXIT trap restored replicas but left the marker behind"

# 21. Verifying tolerates unusable tuning values instead of hanging or skipping.
state="${TMP_DIR}/bad-verify-timeout"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" VERIFY_TIMEOUT=abc 2>&1)" \
  || fail "a non-integer VERIFY_TIMEOUT broke the run: ${out}"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "a non-integer VERIFY_TIMEOUT prevented convergence: ${out}" ;;
esac

state="${TMP_DIR}/bad-verify-interval"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
printf '1' > "${state}/ready_lag"
out="$(run_remediate "${state}" MOCK_READY_LAG=1 VERIFY_INTERVAL=abc VERIFY_TIMEOUT=10 2>&1)" \
  || fail "a non-integer VERIFY_INTERVAL broke the run: ${out}"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "a non-integer VERIFY_INTERVAL prevented convergence: ${out}" ;;
esac

# 21b. A StatefulSet without a volumeClaimTemplate is refused explicitly.
state="${TMP_DIR}/no-template"
seed_state "${state}" "Pending" 3
rc=0
out="$(run_remediate "${state}" MOCK_VCT_NAMES='' 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a StatefulSet without a volumeClaimTemplate was accepted"
case "${out}" in
  *"has 0 volumeClaimTemplates"*) ;;
  *) fail "missing-template refusal was not explicit: ${out}" ;;
esac

# 22. The Phase-3 reconcile wait must really loop, not read readiness once.
state="${TMP_DIR}/phase3-lag"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
printf '2' > "${state}/ready_lag"
out="$(run_remediate "${state}" MOCK_READY_LAG=2 VERIFY_TIMEOUT=10 VERIFY_INTERVAL=1 2>&1)" \
  || fail "Phase 3 gave up while readiness was still converging: ${out}"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "Phase 3 did not wait for readiness: ${out}" ;;
esac

# 23. A claim that binds during the grace window is healthy, not a provisioner
#     fault: no delete, no recreate, just the pod reschedule.
state="${TMP_DIR}/binds-during-grace"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'standard' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_DEFAULT_SC=standard \
  MOCK_BIND_AFTER_POLLS=2 PVC_BINDING_GRACE=4 VERIFY_INTERVAL=1 2>&1)" \
  || fail "a claim that bound during grace failed the run: ${out}"
case "${out}" in
  *"bound during the grace window"*) ;;
  *) fail "grace-window binding was not recognised: ${out}" ;;
esac
case "${out}" in
  *"Deleting broken PVC"*) fail "a claim that bound was still deleted: ${out}" ;;
esac
grep -q 'delete pod kv-store-2' "${state}/actions.log" \
  || fail "the stuck pod was not rescheduled after the claim bound"

# 24. Two default StorageClasses make the effective class unknowable: refuse
#     instead of guessing and deleting a claim that may be fine.
state="${TMP_DIR}/multi-default-sc"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'standard' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_DEFAULT_SC_MULTI='fast standard' 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "an ambiguous default StorageClass was accepted"
case "${out}" in
  *"StorageClasses are marked default"*) ;;
  *) fail "ambiguous default StorageClass was not reported: ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl delete")" ] \
  || fail "an ambiguous default StorageClass led to a delete"

# 25. Readiness is its own verdict leg: Bound claim + unready replicas is not
#     success.
state="${TMP_DIR}/bound-but-unready"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_READY_OVERRIDE=2 VERIFY_TIMEOUT=2 VERIFY_INTERVAL=1 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "unready replicas with a Bound claim were reported as success"
case "${out}" in
  *SUCCESS*) fail "SUCCESS printed while replicas were unready: ${out}" ;;
esac

# 26. A claim that is already Bound but has a stuck pod still gets its pod
#     rescheduled.
state="${TMP_DIR}/bound-reschedule"
seed_state "${state}" "Bound" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
rc=0
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-2 MOCK_READY_FORCE=2 \
  VERIFY_TIMEOUT=2 VERIFY_INTERVAL=1 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "unready replicas were reported as success"
grep -q 'delete pod kv-store-2' "${state}/actions.log" \
  || fail "a Bound claim with a stuck pod did not trigger a reschedule"
case "${out}" in
  *"already exists and is Bound"*) ;;
  *) fail "Bound-target reschedule path was not taken: ${out}" ;;
esac

# 27. No default StorageClass and no class on the claim: it can never bind, and
#     the message must say that rather than blame a provisioner.
state="${TMP_DIR}/no-default-sc"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf '' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' PVC_BINDING_GRACE=0 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a claim that can never bind was accepted"
case "${out}" in
  *"no default StorageClass"*) ;;
  *) fail "missing default StorageClass was not diagnosed: ${out}" ;;
esac

# 27b. StorageClasses unreadable (RBAC/API): warn and skip the pre-check
#      instead of blaming the claim.
state="${TMP_DIR}/sc-unreadable"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'standard' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_SC_READ_FAIL=true 2>&1)" \
  || fail "an unreadable StorageClass list broke the run: ${out}"
case "${out}" in
  *"Cannot read StorageClasses"*) ;;
  *) fail "unreadable StorageClasses were not reported: ${out}" ;;
esac
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "the repair did not proceed with the pre-check skipped: ${out}" ;;
esac

# 27d. Unreadable StorageClasses must not turn into a claim refusal when the
#      claim's class is empty too.
state="${TMP_DIR}/sc-unreadable-empty-class"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf '' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_SC_READ_FAIL=true 2>&1)" \
  || fail "an unreadable StorageClass list refused an empty-class claim: ${out}"
case "${out}" in
  *"Cannot read StorageClasses"*) ;;
  *) fail "unreadable StorageClasses were not reported: ${out}" ;;
esac
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "an empty-class claim was not repaired when the pre-check was skipped: ${out}" ;;
esac

# 27c. A second unbound claim is named in the verdict instead of a bare warning.
state="${TMP_DIR}/second-unbound"
seed_state "${state}" "Pending" 3
printf 'Pending' > "${state}/pvc_data-kv-store-0"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-2 MOCK_READY_OVERRIDE=2 \
  VERIFY_TIMEOUT=2 VERIFY_INTERVAL=1 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "an unready StatefulSet was reported as success"
case "${out}" in
  *"Another claim of this StatefulSet is also not Bound: data-kv-store-0"*) ;;
  *) fail "the second unbound claim was not named: ${out}" ;;
esac

# 30. An absent claim with no default StorageClass is still recreated, but
#     classless (it may bind to a static PV), and the run says so.
state="${TMP_DIR}/absent-no-default-sc"
seed_state "${state}" "absent" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' 2>&1)" \
  || fail "an absent claim with no default class failed the run: ${out}"
case "${out}" in
  *"matching static PersistentVolume"*) ;;
  *) fail "the classless warning was not reported: ${out}" ;;
esac
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "the absent claim was not recreated: ${out}" ;;
esac
[ "$(cat "${state}/applied_has_sc_key")" = "no" ] \
  || fail "a classless replacement emitted a storageClassName key"

# 31. A claim that is Terminating for a few polls still gets replaced once it is
#     gone, rather than being applied over.
state="${TMP_DIR}/terminating-pvc"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
printf '1' > "${state}/pod_polls"
out="$(run_remediate "${state}" MOCK_PVC_STUCK_POLLS=2 MOCK_POD_STUCK_POLLS=2 2>&1)" \
  || fail "a slow-deleting pod/PVC failed the run: ${out}"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "a Terminating claim was not waited out: ${out}" ;;
esac
grep -q '^apply create$' "${state}/actions.log" \
  || fail "the replacement was applied over a still-present claim"
# The delay must have been exercised: at least two existence polls.
polls=$(awk '/kubectl get pvc data-kv-store-2/ && !/jsonpath/ {c++} END {print c+0}' "${state}/actions.log")
[ "${polls}" -ge 2 ] || fail "the Terminating claim was not polled (folded: ${polls})"
grep -q 'kubectl delete pvc data-kv-store-2' "${state}/actions.log" \
  || fail "the delete used an unexpected argument form"

# 32. A garbage grace value falls back to the documented default instead of 0.
state="${TMP_DIR}/bad-grace"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'standard' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_DEFAULT_SC=standard \
  MOCK_BIND_AFTER_POLLS=2 PVC_BINDING_GRACE=abc VERIFY_INTERVAL=1 2>&1)" \
  || fail "a garbage grace value failed the run: ${out}"
case "${out}" in
  *"giving it 10s to bind"*) ;;
  *) fail "a garbage PVC_BINDING_GRACE did not fall back to 10s: ${out}" ;;
esac

# 33. A Bound claim must not hit the StorageClass refusals, even when the
#     template declares no class and the cluster has no default.
state="${TMP_DIR}/bound-no-default-sc"
seed_state "${state}" "Bound" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
rc=0
out="$(run_remediate "${state}" TARGET_PVC=data-kv-store-2 MOCK_STORAGE_CLASS='' \
  MOCK_READY_FORCE=2 VERIFY_TIMEOUT=2 VERIFY_INTERVAL=1 2>&1)" || rc=$?
case "${out}" in
  *"no default StorageClass"*) fail "a Bound claim was refused for a missing default StorageClass: ${out}" ;;
esac
case "${out}" in
  *"already exists and is Bound"*) ;;
  *) fail "a Bound claim was not handled on the Bound path: ${out}" ;;
esac
grep -q 'delete pod kv-store-2' "${state}/actions.log" \
  || fail "a Bound claim with a stuck pod was not rescheduled"

# 35. whenScaled=Delete makes the scale-down destructive for higher ordinals.
state="${TMP_DIR}/retention-delete"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_RETENTION_POLICY=Delete 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "a destructive retention policy was ignored"
case "${out}" in
  *"whenScaled=Delete"*) ;;
  *) fail "the retention-policy refusal was not reported: ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl scale")" ] \
  || fail "the StatefulSet was scaled with whenScaled=Delete"
[ -z "$(line_of "${state}/actions.log" "kubectl annotate")" ] \
  || fail "the pre-scale marker was written although scaling was refused"

# 36. A claim that binds between validation and the delete must be kept.
state="${TMP_DIR}/binds-before-delete"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_BIND_AFTER_POLLS=2 2>&1)" \
  || fail "a claim that bound before the delete failed the run: ${out}"
case "${out}" in
  *"bound since validation"*) ;;
  *) fail "the late-binding claim was not detected: ${out}" ;;
esac
case "${out}" in
  *"Deleting broken PVC"*) fail "a claim that bound was deleted anyway: ${out}" ;;
esac
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "the run did not converge after the claim bound: ${out}" ;;
esac

# 37. An explicit empty storageClassName (classless/static-PV template) is
#     reproduced verbatim instead of being replaced by the cluster default.
state="${TMP_DIR}/explicit-empty-sc"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
out="$(run_remediate "${state}" MOCK_STORAGE_CLASS='' MOCK_DEFAULT_SC=standard \
  MOCK_VCT_SPEC_FIELDS='map[accessModes:[ReadWriteOnce] resources:map[requests:map[storage:100Mi]] storageClassName:]' 2>&1)" \
  || fail "an explicit empty storageClassName failed the run: ${out}"
[ "$(cat "${state}/applied_has_sc_key")" = "yes" ] \
  || fail "an explicit empty storageClassName was dropped from the replacement"
[ "$(cat "${state}/applied_sc_line")" = '  storageClassName: ""' ] \
  || fail "an explicit empty storageClassName was not rendered as a quoted empty string: '$(cat "${state}/applied_sc_line")'"
[ "$(cat "${state}/applied_storage_class")" = '""' ] \
  || fail "an explicit empty storageClassName was replaced by the cluster default: '$(cat "${state}/applied_storage_class")'"

# 38. A failed retention-policy read must abort before scaling: "unknown" is not
#     "no policy".
state="${TMP_DIR}/retention-unreadable"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
rc=0
out="$(run_remediate "${state}" MOCK_RETENTION_READ_FAIL=true 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || fail "an unreadable retention policy was treated as Retain"
case "${out}" in
  *"retentionPolicy"*"Refusing to scale"*|*"Refusing to scale"*) ;;
  *) fail "the unreadable-policy refusal was not reported: ${out}" ;;
esac
[ -z "$(line_of "${state}/actions.log" "kubectl scale")" ] \
  || fail "the StatefulSet was scaled although the retention policy was unknown"

# 28. Readiness that flips during the final interval must not be missed.
state="${TMP_DIR}/flip-at-deadline"
seed_state "${state}" "Pending" 3
printf 'Bound' > "${state}/pvc_data-kv-store-0"
printf 'Bound' > "${state}/pvc_data-kv-store-1"
printf 'broken-storage-class' > "${state}/pvc_sc_data-kv-store-2"
printf '1' > "${state}/ready_lag"
out="$(run_remediate "${state}" MOCK_READY_LAG=1 VERIFY_TIMEOUT=1 VERIFY_INTERVAL=1 2>&1)" \
  || fail "readiness that flipped at the deadline was reported as failure: ${out}"
case "${out}" in
  *"SUCCESS"*) ;;
  *) fail "the final readiness re-read was missing: ${out}" ;;
esac

# 28. Contract guards for the reporter-facing fix and the runner RBAC.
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
