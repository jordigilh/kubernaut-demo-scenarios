#!/bin/sh
set -e

: "${TARGET_RESOURCE_NAME:?TARGET_RESOURCE_NAME is required}"

# Readiness polling for Phase 3 (seconds). Overridable so the offline contract
# test can exercise the not-ready path without waiting two minutes.
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-120}"
VERIFY_INTERVAL="${VERIFY_INTERVAL:-5}"
# How long a Pending claim that already asks for the right storage class is
# given to bind before the run concludes the provisioner is unhealthy.
PVC_BINDING_GRACE="${PVC_BINDING_GRACE:-10}"
case "${VERIFY_TIMEOUT}" in ''|*[!0-9]*) VERIFY_TIMEOUT=120 ;; esac
case "${VERIFY_INTERVAL}" in ''|*[!0-9]*) VERIFY_INTERVAL=5 ;; esac
case "${PVC_BINDING_GRACE}" in ''|*[!0-9]*) PVC_BINDING_GRACE=10 ;; esac
if [ "${VERIFY_INTERVAL}" -lt 1 ]; then
  VERIFY_INTERVAL=5
fi
if [ "${VERIFY_TIMEOUT}" -lt 1 ]; then
  VERIFY_TIMEOUT=120
fi

# When the RCA targets a PVC (e.g. data-kv-store-2), derive the owning
# StatefulSet name. PVC naming convention: <vct>-<sts>-<ordinal>.
if [ "${TARGET_RESOURCE_KIND:-}" = "PersistentVolumeClaim" ]; then
  echo "RCA target is PVC '${TARGET_RESOURCE_NAME}'. Resolving owning StatefulSet..."
  TARGET_PVC="${TARGET_RESOURCE_NAME}"
  STS_NAME=$(kubectl get statefulset -n "${TARGET_RESOURCE_NAMESPACE:-}" -A -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r sts; do
        echo "${TARGET_RESOURCE_NAME}" | grep -q ".*-${sts}-[0-9]*$" && echo "$sts" && break
      done || true)
  if [ -n "${STS_NAME}" ]; then
    echo "Resolved StatefulSet: ${STS_NAME}"
    TARGET_RESOURCE_NAME="${STS_NAME}"
  else
    echo "WARNING: Could not derive StatefulSet from PVC name '${TARGET_PVC}'. Trying as-is."
  fi
fi

if [ -z "${TARGET_RESOURCE_NAMESPACE:-}" ]; then
  echo "TARGET_RESOURCE_NAMESPACE not set. Discovering namespace for StatefulSet ${TARGET_RESOURCE_NAME}..."
  TARGET_RESOURCE_NAMESPACE=$(kubectl get statefulset -A -o jsonpath="{range .items[?(@.metadata.name==\"${TARGET_RESOURCE_NAME}\")]}{.metadata.namespace}{end}" 2>/dev/null || echo "")
  if [ -z "${TARGET_RESOURCE_NAMESPACE}" ]; then
    echo "ERROR: Cannot discover namespace for StatefulSet '${TARGET_RESOURCE_NAME}'"
    exit 1
  fi
  echo "Discovered namespace: ${TARGET_RESOURCE_NAMESPACE}"
fi

PRE_SCALE_ANNOTATION="kubernaut.ai/pre-scale-replicas"

echo "=== Phase 1: Validate ==="
echo "Checking StatefulSet ${TARGET_RESOURCE_NAME} in ${TARGET_RESOURCE_NAMESPACE}..."

# Recover from a previous attempt that was killed (SIGKILL, evicted node, Job
# deadline) between the scale-down and the restore: the pre-scale replica count
# is recorded on the StatefulSet so it survives the process. Without this, a
# retry would read the reduced spec.replicas as healthy.
RECOVERED=false
PRE_SCALE_REPLICAS=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.metadata.annotations.kubernaut\.ai/pre-scale-replicas}' 2>/dev/null || echo "")
if [ -n "${PRE_SCALE_REPLICAS}" ]; then
  case "${PRE_SCALE_REPLICAS}" in
    ''|*[!0-9]*)
      echo "WARNING: Ignoring unusable ${PRE_SCALE_ANNOTATION} value '${PRE_SCALE_REPLICAS}'."
      kubectl annotate statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
        "${PRE_SCALE_ANNOTATION}-" >/dev/null
      ;;
    *)
      CURRENT_REPLICAS=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
        -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
      if [ "${CURRENT_REPLICAS}" -lt "${PRE_SCALE_REPLICAS}" ]; then
        echo "Found interrupted-run marker: ${PRE_SCALE_ANNOTATION}=${PRE_SCALE_REPLICAS}. Restoring replicas..."
        # --current-replicas makes the update conditional, so a concurrent HPA
        # or operator change fails this call instead of being overwritten.
        kubectl scale statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
          --current-replicas="${CURRENT_REPLICAS}" --replicas="${PRE_SCALE_REPLICAS}"
        RECOVERED=true
      else
        # Someone scaled the StatefulSet past the recorded count (HPA, operator,
        # human). Never shrink it back just because a stale marker says so --
        # but the run is still finishing an interrupted repair, so its readiness
        # must be waited for below.
        echo "Found stale interrupted-run marker (${PRE_SCALE_REPLICAS}) but spec.replicas is already ${CURRENT_REPLICAS}; leaving replicas unchanged."
        RECOVERED=true
      fi
      kubectl annotate statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
        "${PRE_SCALE_ANNOTATION}-" >/dev/null
      ;;
  esac
fi

READY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
DESIRED=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.replicas}')
echo "Replicas: ${READY}/${DESIRED} ready"

if [ "${READY}" = "${DESIRED}" ]; then
  echo "All replicas are ready. No action needed."
  exit 0
fi

STORAGE_CLASS=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.storageClassName}' 2>/dev/null || echo "")
# jsonpath returns "" for both an omitted field and an explicit `""`. The two are
# not equivalent: an explicit "" requests classless storage (static PVs) and must
# be reproduced as-is, while an omitted field means "whatever the cluster
# default is". The template's spec map is the only portable way to tell them
# apart without extra tooling.
VCT_SPEC_FIELDS=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec}' 2>/dev/null || echo "")
STORAGE_CLASS_DECLARED=false
case "${VCT_SPEC_FIELDS}" in
  *storageClassName*) STORAGE_CLASS_DECLARED=true ;;
esac
STORAGE_SIZE=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}')
VCT_NAME=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].metadata.name}')
ACCESS_MODES=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.accessModes}' 2>/dev/null || echo "")
VOLUME_MODE=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.volumeMode}' 2>/dev/null || echo "")
DATASOURCE_REF=false
DATASOURCE_KIND=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSourceRef.kind}' 2>/dev/null || echo "")
DATASOURCE_NAME=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSourceRef.name}' 2>/dev/null || echo "")
DATASOURCE_API_GROUP=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSourceRef.apiGroup}' 2>/dev/null || echo "")
DATASOURCE_NAMESPACE=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSourceRef.namespace}' 2>/dev/null || echo "")
if [ -n "${DATASOURCE_KIND}" ] && [ -n "${DATASOURCE_NAME}" ]; then
  DATASOURCE_REF=true
else
  DATASOURCE_KIND=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSource.kind}' 2>/dev/null || echo "")
  DATASOURCE_NAME=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSource.name}' 2>/dev/null || echo "")
  DATASOURCE_API_GROUP=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.spec.volumeClaimTemplates[0].spec.dataSource.apiGroup}' 2>/dev/null || echo "")
  DATASOURCE_NAMESPACE=""
fi
if [ -z "${ACCESS_MODES}" ] || [ "${ACCESS_MODES}" = "[]" ]; then
  ACCESS_MODES='[ReadWriteOnce]'
fi
VCT_COUNT=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{range .spec.volumeClaimTemplates[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
  | awk 'NF' | wc -l | tr -d ' ')
if [ "${VCT_COUNT}" -ne 1 ]; then
  echo "ERROR: StatefulSet ${TARGET_RESOURCE_NAME} has ${VCT_COUNT} volumeClaimTemplates; exactly one template is supported."
  exit 1
fi
# With no storage class on the template, admission assigns the cluster default,
# so that is what a Pending claim must be compared against. Only resolved when
# the template declares none.
DEFAULT_STORAGE_CLASS=""
DEFAULT_SC_COUNT=0
SC_READABLE=true
if [ "${STORAGE_CLASS_DECLARED}" = "false" ]; then
  if DEFAULT_SC_TABLE=$(kubectl get storageclass -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{" "}{.metadata.annotations.storageclass\.beta\.kubernetes\.io/is-default-class}{"\n"}{end}' 2>/dev/null); then
    DEFAULT_SC_COUNT=$(printf '%s\n' "${DEFAULT_SC_TABLE}" | awk '$2 == "true" || $3 == "true"' | wc -l | tr -d ' ')
    if [ "${DEFAULT_SC_COUNT}" -eq 1 ]; then
      DEFAULT_STORAGE_CLASS=$(printf '%s\n' "${DEFAULT_SC_TABLE}" | awk '$2 == "true" || $3 == "true" {print $1; exit}')
    fi
  else
    SC_READABLE=false
    echo "WARNING: Cannot read StorageClasses (RBAC or API error); the provisioner pre-check will be skipped."
  fi
fi
EFFECTIVE_STORAGE_CLASS="${STORAGE_CLASS:-${DEFAULT_STORAGE_CLASS}}"
echo "VolumeClaimTemplate: name=${VCT_NAME}, size=${STORAGE_SIZE}, storageClass=${EFFECTIVE_STORAGE_CLASS:-<none>}, volumeMode=${VOLUME_MODE:-Filesystem}"

PENDING_PODS=$(kubectl get pods -n "${TARGET_RESOURCE_NAMESPACE}" -l "app=${TARGET_RESOURCE_NAME}" \
  --field-selector=status.phase=Pending -o name 2>/dev/null || echo "")

if [ -z "${PENDING_PODS}" ]; then
  echo "No Pending pods found. Issue may be different than expected."
  PENDING_PODS=$(kubectl get pods -n "${TARGET_RESOURCE_NAMESPACE}" -l "app=${TARGET_RESOURCE_NAME}" \
    --field-selector=status.phase!=Running -o name 2>/dev/null || echo "none")
fi
echo "Stuck pods: ${PENDING_PODS}"

if [ -n "${TARGET_PVC:-}" ]; then
  MISSING_PVC="${TARGET_PVC}"
else
  # A broken PVC can be absent *or* present but not Bound (#467). The scenario's
  # injector deliberately leaves a Pending PVC behind, because a deleted PVC is
  # recreated by the StatefulSet controller before a workflow can act on it.
  MISSING_PVC=""
  for i in $(seq 0 $((DESIRED - 1))); do
    PVC_NAME="${VCT_NAME}-${TARGET_RESOURCE_NAME}-${i}"
    PVC_PHASE=$(kubectl get pvc "${PVC_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ -z "${PVC_PHASE}" ] || [ "${PVC_PHASE}" != "Bound" ]; then
      MISSING_PVC="${PVC_NAME}"
      echo "Unbound PVC: ${PVC_NAME} (phase=${PVC_PHASE:-absent})"
      break
    fi
  done
fi

if [ -z "${MISSING_PVC:-}" ]; then
  if [ "${RECOVERED}" = "true" ]; then
    # The previous run was killed after repairing the claim but before restoring
    # replicas. A scale-up is asynchronous, so wait for it instead of walking
    # into the "nothing to repair" path.
    echo "Waiting for the recovered StatefulSet to become ready (up to ${VERIFY_TIMEOUT}s)..."
    ELAPSED=0
    while [ "${ELAPSED}" -lt "${VERIFY_TIMEOUT}" ]; do
      READY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
        -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
      if [ "${READY}" = "${DESIRED}" ]; then
        break
      fi
      sleep "${VERIFY_INTERVAL}"
      ELAPSED=$((ELAPSED + VERIFY_INTERVAL))
    done
    # Read once more: readiness can flip during the final interval.
    READY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    if [ "${READY}" = "${DESIRED}" ]; then
      echo "All replicas are ready. No action needed."
      exit 0
    fi
    echo "ERROR: Recovery restored ${DESIRED} replica(s), but only ${READY} are ready after ${VERIFY_TIMEOUT}s. All PVCs are Bound, so the claim repair already completed; investigate the pod (events, image, application logs) instead of rerunning this workflow."
    exit 1
  fi
  echo "ERROR: All PVCs are Bound; no unbound PVC to repair (issue may be different than expected)"
  exit 1
fi

# The replacement path scales the StatefulSet to the PVC's ordinal, so the name
# must belong to this StatefulSet and the ordinal must exist within it.
EXPECTED_PREFIX="${VCT_NAME}-${TARGET_RESOURCE_NAME}-"
case "${MISSING_PVC}" in
  "${EXPECTED_PREFIX}"*) ;;
  *)
    echo "ERROR: PVC '${MISSING_PVC}' does not follow the StatefulSet naming convention '${EXPECTED_PREFIX}<ordinal>'; refusing to act on ${TARGET_RESOURCE_NAME}."
    exit 1
    ;;
esac
POD_INDEX="${MISSING_PVC#"${EXPECTED_PREFIX}"}"
case "${POD_INDEX}" in
  ''|*[!0-9]*)
    echo "ERROR: Cannot read an ordinal from PVC '${MISSING_PVC}' (suffix '${POD_INDEX}')."
    exit 1
    ;;
  0|[1-9]*) ;;
  *)
    # Reject "07": it would name a pod (kv-store-07) that never exists.
    echo "ERROR: PVC '${MISSING_PVC}' has a non-canonical ordinal '${POD_INDEX}' (leading zero)."
    exit 1
    ;;
esac
if [ "${POD_INDEX}" -ge "${DESIRED}" ]; then
  echo "ERROR: PVC '${MISSING_PVC}' has ordinal ${POD_INDEX}, outside the StatefulSet's 0..$((DESIRED - 1)) range."
  exit 1
fi
STUCK_POD="${TARGET_RESOURCE_NAME}-${POD_INDEX}"

echo "Missing PVC: ${MISSING_PVC}"
if [ "${PENDING_PODS}" = "none" ] || [ -z "${PENDING_PODS}" ]; then
  echo "No stuck pod in the namespace; continuing because PVC ${MISSING_PVC} is not Bound and the pod will be recreated after the repair."
fi
echo "Validated: StatefulSet has an unbound PVC causing stuck pod."

echo "=== Phase 2: Action ==="

EXISTING_PHASE=$(kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.status.phase}' 2>/dev/null || echo "")

pvc_phase() {
  kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.status.phase}' 2>/dev/null || printf ''
}

pvc_present() {
  kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" >/dev/null 2>&1
}

create_pvc() {
  # The claim is recreated from the volumeClaimTemplate's fields that matter for
  # binding and mounting. A LabelSelector on the template is intentionally not
  # copied: it would pin the new claim to the old (dead) PV.
  PVC_YAML=$(mktemp 2>/dev/null || echo "/tmp/pvc-${MISSING_PVC}.yaml")
  {
    printf 'apiVersion: v1\nkind: PersistentVolumeClaim\n'
    printf 'metadata:\n  name: %s\n  namespace: %s\n  labels:\n    app: %s\n' \
      "${MISSING_PVC}" "${TARGET_RESOURCE_NAMESPACE}" "${TARGET_RESOURCE_NAME}"
    printf 'spec:\n'
    printf '  accessModes: %s\n' "${ACCESS_MODES}"
    if [ -n "${VOLUME_MODE}" ]; then
      printf '  volumeMode: %s\n' "${VOLUME_MODE}"
    fi
    if [ "${STORAGE_CLASS_DECLARED}" = "true" ]; then
      # Reproduce the template exactly. An explicit "" must be quoted: a bare
      # `storageClassName:` is YAML null, which admission reads as "unset" and
      # replaces with the cluster default -- the opposite of classless.
      if [ -n "${STORAGE_CLASS}" ]; then
        printf '  storageClassName: %s\n' "${STORAGE_CLASS}"
      else
        printf '  storageClassName: ""\n'
      fi
    elif [ -n "${STORAGE_CLASS}" ]; then
      printf '  storageClassName: %s\n' "${STORAGE_CLASS}"
    fi
    printf '  resources:\n    requests:\n      storage: %s\n' "${STORAGE_SIZE}"
    if [ -n "${DATASOURCE_KIND}" ] && [ -n "${DATASOURCE_NAME}" ]; then
      if [ "${DATASOURCE_REF}" = "true" ]; then
        printf '  dataSourceRef:\n    kind: %s\n    name: %s\n' "${DATASOURCE_KIND}" "${DATASOURCE_NAME}"
        if [ -n "${DATASOURCE_API_GROUP}" ]; then
          printf '    apiGroup: %s\n' "${DATASOURCE_API_GROUP}"
        fi
        if [ -n "${DATASOURCE_NAMESPACE}" ]; then
          printf '    namespace: %s\n' "${DATASOURCE_NAMESPACE}"
        fi
      else
        printf '  dataSource:\n    kind: %s\n    name: %s\n' "${DATASOURCE_KIND}" "${DATASOURCE_NAME}"
        if [ -n "${DATASOURCE_API_GROUP}" ]; then
          printf '    apiGroup: %s\n' "${DATASOURCE_API_GROUP}"
        fi
      fi
    fi
  } > "${PVC_YAML}"
  if ! kubectl apply -f "${PVC_YAML}"; then
    rm -f "${PVC_YAML}"
    exit 1
  fi
  rm -f "${PVC_YAML}"
}

# The class a replacement claim would get must be knowable before anything is
# created: an absent claim has no class of its own, so both checks apply to the
# absent case as well as to a Pending one.
if [ "${EXISTING_PHASE}" != "Bound" ] && [ "${STORAGE_CLASS_DECLARED}" = "false" ] && [ "${SC_READABLE}" = "true" ]; then
  if [ "${DEFAULT_SC_COUNT}" -gt 1 ]; then
    echo "ERROR: ${DEFAULT_SC_COUNT} StorageClasses are marked default, so the claim's effective class cannot be determined. Set storageClassName on the volumeClaimTemplate or fix the cluster default before rerunning."
    exit 1
  fi
  if [ -z "${EFFECTIVE_STORAGE_CLASS}" ]; then
    echo "WARNING: The volumeClaimTemplate declares no storageClassName and the cluster has no default StorageClass. The replacement claim will be classless, so it can only bind to a matching static PersistentVolume."
  fi
fi

# A freshly created claim is Pending for a while even on a healthy cluster, so a
# Pending claim that already asks for the right class is only evidence of a
# provisioner fault after a grace period.
if [ "${EXISTING_PHASE}" = "Pending" ]; then
  PVC_STORAGE_CLASS=$(kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.spec.storageClassName}' 2>/dev/null || echo "")
  PVC_VOLUME_NAME=$(kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.spec.volumeName}' 2>/dev/null || echo "")
  if [ "${SC_READABLE}" = "true" ] && [ "${PVC_STORAGE_CLASS}" = "${EFFECTIVE_STORAGE_CLASS}" ] && [ -z "${PVC_VOLUME_NAME}" ]; then
    echo "PVC ${MISSING_PVC} already uses '${EFFECTIVE_STORAGE_CLASS}'; giving it ${PVC_BINDING_GRACE}s to bind before concluding the claim itself is at fault."
    GRACE=0
    while [ "${GRACE}" -lt "${PVC_BINDING_GRACE}" ]; do
      sleep "${VERIFY_INTERVAL}"
      GRACE=$((GRACE + VERIFY_INTERVAL))
      EXISTING_PHASE=$(pvc_phase)
      if [ "${EXISTING_PHASE}" = "Bound" ]; then
        break
      fi
    done
    if [ "${EXISTING_PHASE}" = "Bound" ]; then
      echo "PVC ${MISSING_PVC} bound during the grace window; no repair needed."
    else
      echo "ERROR: PVC ${MISSING_PVC} did not bind within ${PVC_BINDING_GRACE}s although it requests '${EFFECTIVE_STORAGE_CLASS}'. Check the StorageClass provisioner, the claim's events (kubectl describe pvc ${MISSING_PVC} -n ${TARGET_RESOURCE_NAMESPACE}) and whether the pod can be scheduled -- a WaitForFirstConsumer claim only binds once its pod is. Recreating the claim would not help."
      exit 1
    fi
  fi
fi

if [ -n "${EXISTING_PHASE}" ] && [ "${EXISTING_PHASE}" = "Bound" ]; then
  echo "PVC ${MISSING_PVC} already exists and is Bound (auto-healed by StatefulSet controller)."
  echo "Deleting stuck pod to trigger reschedule..."
  kubectl delete pod "${STUCK_POD}" -n "${TARGET_RESOURCE_NAMESPACE}" --ignore-not-found --grace-period=0
else
  # Deterministic replacement (#467): scale below the affected ordinal so the
  # StatefulSet controller cannot recreate the pod (and hold the PVC protection
  # finalizer) while the broken PVC is being replaced.
  echo "PVC ${MISSING_PVC} is ${EXISTING_PHASE:-absent} (not Bound). Replacing it with a healthy PVC."

  # Scaling down is how the controller is kept from re-creating the pod on the
  # broken claim, but with whenScaled=Delete it also deletes the claims of the
  # higher ordinals -- which are healthy. Refuse rather than destroy data, and
  # treat a failed read as unknown rather than as "no policy".
  if ! RETENTION_POLICY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      -o jsonpath='{.spec.persistentVolumeClaimRetentionPolicy.whenScaled}' 2>/dev/null); then
    echo "ERROR: Cannot read spec.persistentVolumeClaimRetentionPolicy from StatefulSet ${TARGET_RESOURCE_NAME}, so it is unknown whether scaling down would delete the claims of higher ordinals. Refusing to scale."
    exit 1
  fi
  if [ "${RETENTION_POLICY}" = "Delete" ]; then
    echo "ERROR: StatefulSet ${TARGET_RESOURCE_NAME} has persistentVolumeClaimRetentionPolicy.whenScaled=Delete, so scaling down to release ${STUCK_POD} would delete the claims of higher ordinals. Refusing to scale; change the retention policy or repair the claim manually."
    exit 1
  fi

  ORIGINAL_REPLICAS="${DESIRED}"
  REPLICAS_RESTORED=false
  # The restore must never be silently lost: a failed restore leaves the
  # workload scaled down, and a later invocation would read the reduced count as
  # healthy. Retry a few times, and keep the EXIT trap armed until it succeeds.
  restore_replicas() {
    ATTEMPT=1
    while [ "${ATTEMPT}" -le 3 ]; do
      if kubectl scale statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
        --replicas="${ORIGINAL_REPLICAS}" >/dev/null 2>&1; then
        REPLICAS_RESTORED=true
        return 0
      fi
      echo "WARNING: Failed to restore StatefulSet replicas (attempt ${ATTEMPT}/3)." >&2
      ATTEMPT=$((ATTEMPT + 1))
      if [ "${ATTEMPT}" -le 3 ]; then
        sleep 2
      fi
    done
    return 1
  }
  restore_on_exit() {
    if [ "${REPLICAS_RESTORED}" != "true" ]; then
      if restore_replicas; then
        # Replicas are back: the marker must not survive and later shrink a
        # StatefulSet that someone else has since scaled up.
        kubectl annotate statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
          "${PRE_SCALE_ANNOTATION}-" >/dev/null 2>&1 || true
      else
        echo "ERROR: StatefulSet ${TARGET_RESOURCE_NAME} is left at ${POD_INDEX} replica(s); the ${PRE_SCALE_ANNOTATION} annotation keeps the original count (${ORIGINAL_REPLICAS}) for the next run, but manual scale to ${ORIGINAL_REPLICAS} may be needed." >&2
      fi
    fi
  }
  trap restore_on_exit EXIT
  trap 'exit 1' INT TERM

  # Record the pre-scale count before scaling, so a SIGKILL cannot lose it.
  kubectl annotate statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    "${PRE_SCALE_ANNOTATION}=${ORIGINAL_REPLICAS}" --overwrite >/dev/null

  echo "Scaling StatefulSet to ${POD_INDEX} replica(s) to release ${STUCK_POD}..."
  kubectl scale statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    --replicas="${POD_INDEX}"
  kubectl wait --for=delete "pod/${STUCK_POD}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    --timeout=60s 2>/dev/null || true

  # The phase read in validation can be stale: a claim that was Pending can bind
  # while the pod is being released. Deleting a freshly Bound claim would destroy
  # a healthy volume, so re-read right before acting.
  REPLACE_CLAIM=true
  if [ -n "${EXISTING_PHASE}" ]; then
    EXISTING_PHASE=$(pvc_phase)
    if [ "${EXISTING_PHASE}" = "Bound" ]; then
      echo "PVC ${MISSING_PVC} bound since validation; keeping it and only rescheduling the pod."
      REPLACE_CLAIM=false
    fi
  fi

  if [ "${REPLACE_CLAIM}" = "true" ] && [ -n "${EXISTING_PHASE}" ]; then
    echo "Deleting broken PVC ${MISSING_PVC}..."
    kubectl delete pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      --wait=true --timeout=60s 2>/dev/null || true
    WAITED=0
    while pvc_present; do
      if [ "${WAITED}" -ge 60 ]; then
        echo "ERROR: PVC ${MISSING_PVC} still present after the delete attempt (phase=$(pvc_phase))." >&2
        exit 1
      fi
      sleep 2
      WAITED=$((WAITED + 2))
    done
    echo "PVC ${MISSING_PVC} deleted."
  fi

  if [ "${REPLACE_CLAIM}" = "true" ]; then
    create_pvc
  fi

  if restore_replicas; then
    kubectl annotate statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      "${PRE_SCALE_ANNOTATION}-" >/dev/null
    trap - EXIT INT TERM
  else
    echo "ERROR: Could not restore StatefulSet ${TARGET_RESOURCE_NAME} to ${ORIGINAL_REPLICAS} replica(s); the EXIT trap will retry once more." >&2
    exit 1
  fi
fi

echo "Waiting for StatefulSet to reconcile (up to ${VERIFY_TIMEOUT}s)..."
NEW_READY="0"
ELAPSED=0
while [ "${ELAPSED}" -lt "${VERIFY_TIMEOUT}" ]; do
  NEW_READY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
  if [ "${NEW_READY}" = "${DESIRED}" ]; then
    break
  fi
  sleep "${VERIFY_INTERVAL}"
  ELAPSED=$((ELAPSED + VERIFY_INTERVAL))
done
# Read once more: readiness can flip during the final interval.
NEW_READY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")

echo "=== Phase 3: Verify ==="
echo "Replicas: ${NEW_READY}/${DESIRED} ready"

PVC_STATUS=$(pvc_phase)
echo "PVC ${MISSING_PVC} status: ${PVC_STATUS}"

if [ "${NEW_READY}" = "${DESIRED}" ] && [ "${PVC_STATUS}" = "Bound" ]; then
  echo "=== SUCCESS: PVC fixed, all ${DESIRED} StatefulSet replicas ready ==="
else
  echo "WARNING: Not all replicas ready or PVC not Bound (${NEW_READY}/${DESIRED}, PVC ${PVC_STATUS:-absent}). May need more time."
  # Name any other unbound claim, otherwise the verdict sends the operator after
  # the wrong thing: this run repairs a single ordinal.
  for i in $(seq 0 $((DESIRED - 1))); do
    OTHER_PVC="${VCT_NAME}-${TARGET_RESOURCE_NAME}-${i}"
    if [ "${OTHER_PVC}" = "${MISSING_PVC}" ]; then
      continue
    fi
    OTHER_PHASE=$(kubectl get pvc "${OTHER_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ -z "${OTHER_PHASE}" ] || [ "${OTHER_PHASE}" != "Bound" ]; then
      echo "NOTE: Another claim of this StatefulSet is also not Bound: ${OTHER_PVC} (phase=${OTHER_PHASE:-absent}). A rerun repairs the next one."
    fi
  done
  exit 1
fi
