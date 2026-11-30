#!/bin/sh
set -e

: "${TARGET_RESOURCE_NAME:?TARGET_RESOURCE_NAME is required}"

# When the RCA targets a PVC (e.g. data-kv-store-2), derive the owning
# StatefulSet name. PVC naming convention: <vct>-<sts>-<ordinal>.
if [ "${TARGET_RESOURCE_KIND:-}" = "PersistentVolumeClaim" ]; then
  echo "RCA target is PVC '${TARGET_RESOURCE_NAME}'. Resolving owning StatefulSet..."
  TARGET_PVC="${TARGET_RESOURCE_NAME}"
  STS_NAME=$(kubectl get statefulset -n "${TARGET_RESOURCE_NAMESPACE:-}" -A -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r sts; do
        echo "${TARGET_RESOURCE_NAME}" | grep -q ".*-${sts}-[0-9]*$" && echo "$sts" && break
      done)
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

echo "=== Phase 1: Validate ==="
echo "Checking StatefulSet ${TARGET_RESOURCE_NAME} in ${TARGET_RESOURCE_NAMESPACE}..."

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
STORAGE_SIZE=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}')
VCT_NAME=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.spec.volumeClaimTemplates[0].metadata.name}')
echo "VolumeClaimTemplate: name=${VCT_NAME}, size=${STORAGE_SIZE}, storageClass=${STORAGE_CLASS:-default}"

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
  echo "ERROR: All PVCs are Bound; no unbound PVC to repair (issue may be different than expected)"
  exit 1
fi
echo "Missing PVC: ${MISSING_PVC}"
echo "Validated: StatefulSet has an unbound PVC causing stuck pod."

echo "=== Phase 2: Action ==="

POD_INDEX=$(echo "${MISSING_PVC}" | grep -o '[0-9]*$' || true)
STUCK_POD=""
if [ -n "${POD_INDEX}" ]; then
  STUCK_POD="${TARGET_RESOURCE_NAME}-${POD_INDEX}"
fi

EXISTING_PHASE=$(kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
  -o jsonpath='{.status.phase}' 2>/dev/null || echo "")

create_pvc() {
  PVC_YAML="/tmp/pvc-${MISSING_PVC}.yaml"
  cat > "${PVC_YAML}" <<PVCEOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${MISSING_PVC}
  namespace: ${TARGET_RESOURCE_NAMESPACE}
  labels:
    app: ${TARGET_RESOURCE_NAME}
spec:
  accessModes:
  - ReadWriteOnce
  resources:
    requests:
      storage: ${STORAGE_SIZE}
PVCEOF
  if [ -n "${STORAGE_CLASS}" ]; then
    echo "  storageClassName: ${STORAGE_CLASS}" >> "${PVC_YAML}"
  fi
  kubectl apply -f "${PVC_YAML}"
  rm -f "${PVC_YAML}"
}

pvc_phase() {
  kubectl get pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo ""
}

if [ -n "${EXISTING_PHASE}" ] && [ "${EXISTING_PHASE}" = "Bound" ]; then
  echo "PVC ${MISSING_PVC} already exists and is Bound (auto-healed by StatefulSet controller)."
  echo "Deleting stuck pod to trigger reschedule..."
  kubectl delete pod "${STUCK_POD}" -n "${TARGET_RESOURCE_NAMESPACE}" --ignore-not-found --grace-period=0
elif [ -n "${POD_INDEX}" ]; then
  # Deterministic replacement (#467): scale below the affected ordinal so the
  # StatefulSet controller cannot recreate the pod (and hold the PVC protection
  # finalizer) while the broken PVC is being replaced.
  echo "PVC ${MISSING_PVC} is ${EXISTING_PHASE:-absent} (not Bound). Replacing it with a healthy PVC."
  ORIGINAL_REPLICAS=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "${DESIRED}")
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
      if ! restore_replicas; then
        echo "ERROR: StatefulSet ${TARGET_RESOURCE_NAME} is left at ${POD_INDEX} replica(s); manual scale to ${ORIGINAL_REPLICAS} required." >&2
      fi
    fi
  }
  trap restore_on_exit EXIT
  trap 'exit 1' INT TERM

  echo "Scaling StatefulSet to ${POD_INDEX} replica(s) to release ${STUCK_POD}..."
  kubectl scale statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    --replicas="${POD_INDEX}"
  kubectl wait --for=delete "pod/${STUCK_POD}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    --timeout=60s 2>/dev/null || true

  if [ -n "${EXISTING_PHASE}" ]; then
    echo "Deleting broken PVC ${MISSING_PVC}..."
    kubectl delete pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      --wait=true --timeout=60s 2>/dev/null || true
    WAITED=0
    while [ -n "$(pvc_phase)" ]; do
      if [ "${WAITED}" -ge 60 ]; then
        echo "ERROR: PVC ${MISSING_PVC} still in $(pvc_phase) state after delete attempt."
        exit 1
      fi
      sleep 2
      WAITED=$((WAITED + 2))
    done
    echo "PVC ${MISSING_PVC} deleted."
  fi

  create_pvc

  if restore_replicas; then
    trap - EXIT INT TERM
  else
    echo "ERROR: Could not restore StatefulSet ${TARGET_RESOURCE_NAME} to ${ORIGINAL_REPLICAS} replica(s); the EXIT trap will retry once more." >&2
    exit 1
  fi
else
  # No ordinal in the PVC name (explicit TARGET_PVC): keep the generic path.
  echo "PVC ${MISSING_PVC} exists but is ${EXISTING_PHASE:-absent} (not Bound)."
  if [ -n "${STUCK_POD}" ]; then
    echo "Deleting stuck pod ${STUCK_POD} to release PVC protection finalizer..."
    kubectl delete pod "${STUCK_POD}" -n "${TARGET_RESOURCE_NAMESPACE}" --ignore-not-found --grace-period=0
    sleep 3
  fi
  if [ -n "${EXISTING_PHASE}" ]; then
    echo "Deleting broken PVC ${MISSING_PVC}..."
    kubectl delete pvc "${MISSING_PVC}" -n "${TARGET_RESOURCE_NAMESPACE}" \
      --wait=true --timeout=60s 2>/dev/null || true
  fi
  create_pvc
fi

echo "Waiting for StatefulSet to reconcile (up to 120s)..."
NEW_READY="0"
ELAPSED=0
while [ "${ELAPSED}" -lt 120 ]; do
  NEW_READY=$(kubectl get statefulset "${TARGET_RESOURCE_NAME}" -n "${TARGET_RESOURCE_NAMESPACE}" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
  if [ "${NEW_READY}" = "${DESIRED}" ]; then
    break
  fi
  sleep 5
  ELAPSED=$((ELAPSED + 5))
done

echo "=== Phase 3: Verify ==="
echo "Replicas: ${NEW_READY}/${DESIRED} ready"

PVC_STATUS=$(pvc_phase)
echo "PVC ${MISSING_PVC} status: ${PVC_STATUS}"

if [ "${NEW_READY}" = "${DESIRED}" ] && [ "${PVC_STATUS}" = "Bound" ]; then
  echo "=== SUCCESS: PVC fixed, all ${DESIRED} StatefulSet replicas ready ==="
else
  echo "WARNING: Not all replicas ready or PVC not Bound (${NEW_READY}/${DESIRED}, PVC ${PVC_STATUS:-absent}). May need more time."
  exit 1
fi
