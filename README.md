# Kubernaut Demo Scenarios

[Kubernaut](https://github.com/jordigilh/kubernaut) is an AIOps platform that automatically detects and remediates Kubernetes issues using LLM-driven analysis. These demo scenarios let you see it in action: run a scenario, break something on purpose, and watch Kubernaut fix it.

## Quick Start

### 1. Install tools

**macOS (Homebrew):**

```bash
brew install kind kubectl helm podman
```

**Linux:**

```bash
# Kind
curl -Lo ./kind https://kind.sigs.k8s.io/dl/latest/kind-linux-amd64
chmod +x ./kind && sudo mv ./kind /usr/local/bin/kind

# kubectl
curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
chmod +x kubectl && sudo mv kubectl /usr/local/bin/

# Helm
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# Podman — see https://podman.io/docs/installation#linux
```

> **Container runtime:** All demo scenarios are tested with [Podman](https://podman.io/). Docker may work but is untested.

### 2. Clone the demo scenarios

```bash
git clone https://github.com/jordigilh/kubernaut-demo-scenarios.git
cd kubernaut-demo-scenarios
```

The Kubernaut platform is installed via the **Kubernaut Operator** (recommended for OCP) or the **Helm chart** (Kind / dev). The Helm chart is available from the OCI registry (`oci://quay.io/kubernaut-ai/charts/kubernaut`). If you have the [main Kubernaut repo](https://github.com/jordigilh/kubernaut) cloned as a sibling directory, the scripts will use the local chart instead (useful for development).

### 3. Configure your LLM provider

Kubernaut needs an LLM to analyze issues. Pick one provider and configure it.

**Quickstart** (Anthropic, OpenAI) -- set environment variables:

```bash
export KUBERNAUT_LLM_PROVIDER=anthropic
export KUBERNAUT_LLM_MODEL=claude-sonnet-4-20250514
```

**Advanced** (Vertex AI, Azure, local models, toolsets, MCP) -- use an SDK config file:

```bash
mkdir -p ~/.kubernaut
cp helm/sdk-config.yaml.example ~/.kubernaut/sdk-config.yaml
# Edit ~/.kubernaut/sdk-config.yaml with your provider details
```

See the [LLM Provider Configuration](docs/setup.md#llm-provider-configuration) guide for all supported providers: Vertex AI, Anthropic, OpenAI, and local models (Ollama, vLLM, LM Studio).

### 4. Bootstrap the cluster

<details>
<summary><strong>Option A: Kind environment</strong> (recommended for first-time users)</summary>

Use the upstream Kubernaut bootstrap target to create and install the core environment. For fleet:

```bash
cd /path/to/kubernaut
make setup-fleet-demo-infra
```

For a single local Kind cluster, use upstream's `make setup-local-infra` target when available. Then return to this repository and run the demo setup step below.

Set the kubeconfigs for the environment you bootstrapped:

```bash
# Local:
export KUBECONFIG=~/.kube/<local-kubeconfig>

# Fleet:
export HUB_KUBECONFIG=~/.kube/kubernaut-hub-config
export SPOKE_KUBECONFIG=~/.kube/kubernaut-remote-cluster-config
# Only needed when the hub is registered under an id other than "hub" (git-revert-v2 hardcodes execution.clusterId: hub).
export FLEET_EXECUTION_CLUSTER_ID=hub
```

Run the demo setup script to install Gitea/ArgoCD as needed and seed the policies, ActionTypes, and RemediationWorkflows:

```bash
./scripts/setup-demo-cluster.sh
```

In fleet mode, the script targets the hub for all control-plane resources and keeps `gitea-repo-creds` off the spoke. It installs the shared scenario dependencies on the spoke (cert-manager, metrics-server, and Istio for Kind) unless their `--skip-*` flags are used. The Kind GitOps setup also requires the Gitea push webhook to ArgoCD; setup fails if the hook cannot be created.

> **Pre-release charts:** Chart version selection belongs to the upstream bootstrap target. Follow the upstream Kubernaut setup documentation for pinned versions.

</details>

<details>
<summary><strong>Option B: Bring your own cluster</strong> (existing Kind or OCP)</summary>

If you already have a cluster, install the platform manually. For **OCP**, the recommended approach is the **Kubernaut Operator** (see [kubernaut-operator](https://github.com/jordigilh/kubernaut-operator)); the Helm path below is an alternative for Kind or development clusters. If using the operator on OCP, skip to **Step B2b** (seed ActionTypes and workflows) after the operator finishes deploying.

> **OCP prerequisites:** Before deploying Kubernaut on OCP (Helm or operator):
>
> 1. **Storage:** A default StorageClass must exist (e.g. ODF, LVM Storage, or any CSI provisioner). The chart creates PVCs for postgresql (10Gi) and valkey (512Mi).
> 2. **cert-manager:** Install the `openshift-cert-manager-operator` from OperatorHub, then create the ClusterIssuer referenced by the chart:
>    ```bash
>    kubectl apply -f helm/ocp-cluster-issuer.yaml
>    ```
> 3. **Scenario-specific operators** (install from OperatorHub as needed):
>
> | Operator | Required for |
> |----------|-------------|
> | OpenShift GitOps | GitOps scenarios (gitops-drift, disk-pressure-emptydir) |
> | OpenShift Service Mesh (OSSM) | mesh-routing-failure |
> | AWX/AAP | disk-pressure-emptydir |
>
> **AWX/AAP setup:** After installing the AWX or AAP operator, run the helper script
> to configure the controller, job templates, credentials (including Gitea for GitOps
> playbooks), and the Ansible engine in the WE controller:
>
> ```bash
> # AWX (recommended, no license needed):
> bash scripts/awx-helper.sh
>
> # AAP (requires Red Hat subscription):
> bash scripts/aap-helper.sh
> ```
>
> Both scripts are idempotent. Use `--configure-only` to skip operator installation
> if the controller is already deployed.

**Step B1: Create the namespace and pre-install secrets:**

> **Important:** Pre-creating database secrets is **required** — the chart does not
> auto-generate them. This prevents credential drift on rollback.
> See kubernaut#557 and #243 for background.

```bash
# OCP: ensure you're logged in (oc login ...)
# Kind: ensure your kubeconfig points to the right cluster

kubectl create namespace kubernaut-system 2>/dev/null || true

# PostgreSQL + DataStorage (consolidated single secret)
PG_PASSWORD=$(openssl rand -base64 24)
kubectl create secret generic postgresql-secret \
  -n kubernaut-system \
  --from-literal=POSTGRES_USER=slm_user \
  --from-literal=POSTGRES_PASSWORD="$PG_PASSWORD" \
  --from-literal=POSTGRES_DB=action_history \
  --from-literal=db-secrets.yaml="$(printf 'username: "slm_user"\npassword: "%s"' "$PG_PASSWORD")"

# Valkey
VALKEY_PASSWORD=$(openssl rand -base64 24)
kubectl create secret generic valkey-secret \
  -n kubernaut-system \
  --from-literal=VALKEY_PASSWORD="$VALKEY_PASSWORD" \
  --from-literal=valkey-secrets.yaml="$(printf 'password: "%s"' "$VALKEY_PASSWORD")"

# LLM credentials — pick your provider's template:
#   credentials/anthropic-example.yaml
#   credentials/openai-example.yaml
#   credentials/vertex-ai-example.yaml
cp credentials/<your-provider>-example.yaml my-llm-credentials.yaml
# Edit with your actual API key / credentials
kubectl apply -f my-llm-credentials.yaml
```

**Step B2: Install the platform.**

> **OCP (recommended):** Use the [Kubernaut Operator](https://github.com/jordigilh/kubernaut-operator) for production-like deployments on OpenShift. Install it from OperatorHub or apply the operator manifests directly. Once the operator is running, create a `Kubernaut` CR — the operator manages all platform services, CRDs, and upgrades. Skip to **Step B2b** after the operator finishes deploying.

For **Kind** or **OCP via Helm** (dev/alternative), pick the command matching your LLM config from Step 3:

For **Kind** with quickstart (env vars):

```bash
helm upgrade --install kubernaut oci://quay.io/kubernaut-ai/charts/kubernaut \
    -n kubernaut-system --create-namespace \
    --values helm/kubernaut-kind-values.yaml \
    --set kubernautAgent.llm.provider=$KUBERNAUT_LLM_PROVIDER \
    --set kubernautAgent.llm.model=$KUBERNAUT_LLM_MODEL \
    --set-file signalprocessing.policies.content=deploy/defaults/signalprocessing-policy.rego \
    --set-file aianalysis.policies.content=deploy/defaults/approval-policy.rego
```

For **OCP** with quickstart (env vars):

```bash
helm upgrade --install kubernaut oci://quay.io/kubernaut-ai/charts/kubernaut \
    -n kubernaut-system --create-namespace \
    --values helm/kubernaut-ocp-values.yaml \
    --set kubernautAgent.llm.provider=$KUBERNAUT_LLM_PROVIDER \
    --set kubernautAgent.llm.model=$KUBERNAUT_LLM_MODEL \
    --set-file signalprocessing.policies.content=deploy/defaults/signalprocessing-policy.rego \
    --set-file aianalysis.policies.content=deploy/defaults/approval-policy.rego
```

For **either platform** with advanced config (SDK config file from Step 3):

```bash
helm upgrade --install kubernaut oci://quay.io/kubernaut-ai/charts/kubernaut \
    -n kubernaut-system --create-namespace \
    --values helm/kubernaut-<kind|ocp>-values.yaml \
    --set-file kubernautAgent.sdkConfigContent=$HOME/.kubernaut/sdk-config.yaml \
    --set-file signalprocessing.policies.content=deploy/defaults/signalprocessing-policy.rego \
    --set-file aianalysis.policies.content=deploy/defaults/approval-policy.rego
```

> **Rego policies are required:** As of v1.3, the chart no longer bundles default Rego policies.
> You must provide both `signalprocessing.policies.content` and `aianalysis.policies.content`
> via `--set-file`. Reference policies are available in `deploy/defaults/`.

> **Do not use `--wait`:** The chart includes a post-install database migration
> job. `--wait` blocks until all pods are ready, but the authwebhook pod depends
> on the migration completing first — creating a deadlock. Instead, run the
> install without `--wait` and then poll for readiness:
>
> ```bash
> kubectl rollout status deployment/gateway -n kubernaut-system --timeout=5m
> ```

**Ansible-engine scenarios (disk-pressure-emptydir):** If you plan
to run scenarios that use AWX/AAP, add the ansible engine values to your install command.
Replace `<aap-or-awx-url>`, `<token-secret>`, and `<namespace>` with your actual values
(the helper scripts from the prerequisites section configure these automatically):

```bash
    --set workflowexecution.config.ansible.apiURL=<aap-or-awx-url> \
    --set workflowexecution.config.ansible.tokenSecretRef.name=<token-secret> \
    --set workflowexecution.config.ansible.tokenSecretRef.namespace=<namespace> \
    --set workflowexecution.config.ansible.tokenSecretRef.key=token \
    --set workflowexecution.config.ansible.insecure=true \
    --set workflowexecution.config.ansible.organizationID=1
```

> **Note:** The `aap-helper.sh` and `awx-helper.sh` scripts automatically patch the WE controller
> ConfigMap with these values, so you can skip this if you run the helper scripts after install.

> **Chart version:** The latest stable version is installed by default. Helm's OCI resolver
> skips pre-release tags, so add `--version` to pin a specific release:
>
> ```
> --version 1.4.0
> ```
>
> **Re-install / upgrade:** If upgrading from a previous version or re-installing after `helm uninstall`,
> add `--skip-crds` to avoid CRD field manager conflicts. See [Troubleshooting](docs/troubleshooting.md#helm-upgrade-fails-with-crd-field-manager-conflict) for details.

**Step B2b: Seed ActionTypes and RemediationWorkflows.** The chart and operator do not bundle demo content. Wait for the authwebhook to be ready, then apply from this repo:

```bash
kubectl rollout status deployment/authwebhook -n kubernaut-system --timeout=120s
kubectl apply -f deploy/action-types/ -n kubernaut-system
for dir in deploy/remediation-workflows/*/; do kubectl apply -f "$dir"; done
```

> **Ordering matters:** The authwebhook validates CRs on admission (`failurePolicy: Fail`).
> If applied before the webhook is ready, the API server will reject them.

> **Operator installs only — seed the Rego policies.** The Helm `--set-file` flags in Step B2 create the `signalprocessing-policy` and AIAnalysis approval-policy ConfigMaps for you; the operator intentionally does **not** create them (`spec.signalProcessing.policy.configMapName` / `spec.aiAnalysis.policy.configMapName` are pure references — see [kubernaut-operator#kubernaut_lifecycle_test.go](https://github.com/jordigilh/kubernaut-operator)). Without this step, `SignalProcessing` fails immediately with `environment policy returned no results` (or worse, silently reuses a stale/wrong ConfigMap left over from a previous install). Run:
>
> ```bash
> ./scripts/seed-policies.sh
> ```
>
> This applies the canonical reference policies from `deploy/defaults/` and is safe to re-run any time. It also detects the AIAnalysis ConfigMap name your specific install actually needs — the operator's own default (`aianalysis-policy`, singular) differs from the Helm chart's (`aianalysis-policies`, plural); see [#403](https://github.com/jordigilh/kubernaut-demo-scenarios/issues/403).

**Step B3: Configure AlertManager to route alerts to the Gateway.**

Without this, Prometheus alerts fire but never reach the Kubernaut pipeline.

For **Kind** (kube-prometheus-stack):

```bash
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
    -n monitoring --create-namespace \
    --values helm/kube-prometheus-stack-values.yaml \
    --wait --timeout 5m
```

For **OCP** (patch the cluster monitoring AlertManager):

```bash
kubectl -n openshift-monitoring create secret generic alertmanager-main \
    --from-file=alertmanager.yaml=helm/ocp-alertmanager-config.yaml \
    --dry-run=client -o yaml | kubectl apply -f -
```

This routes alerts from `demo-*` namespaces and cluster-scoped alerts (e.g. `KubeNodeNotReady`) to the Kubernaut Gateway webhook.

**Optional: Slack notifications.** To receive alerts in Slack, create the webhook Secret and add the Slack values layer:

```bash
kubectl create secret generic slack-webhook -n kubernaut-system \
    --from-literal=webhook-url="https://hooks.slack.com/services/T.../B.../xxx"
# Then add --values helm/values-slack.yaml to your helm install command above.
```

</details>

### 5. Apply LLM credentials (Option A only)

If you used Option A (`setup-demo-cluster.sh`), apply your provider's API key now. Option B users already did this in Step B1.

```bash
# Pick your provider's template:
cp credentials/anthropic-example.yaml my-llm-credentials.yaml   # Anthropic
# cp credentials/openai-example.yaml my-llm-credentials.yaml    # OpenAI
# cp credentials/vertex-ai-example.yaml my-llm-credentials.yaml # Vertex AI

# Edit with your actual API key, then apply:
kubectl apply -f my-llm-credentials.yaml
kubectl rollout restart deployment/kubernaut-agent -n kubernaut-system
```

### 6. Run a scenario and watch it work

```bash
./scenarios/crashloop/run.sh
```

This deploys a misconfigured application that starts crash-looping. Within a few minutes, Kubernaut detects the issue, analyzes it, and rolls back to the last working version.

![Kubernaut detecting and remediating a CrashLoopBackOff](scenarios/crashloop/crashloop-lite.gif)

Watch the RemediationRequest progress through the pipeline:

```bash
kubectl get remediationrequests -n kubernaut-system -w
```

A successful run progresses through these phases:

```
NAME                          PHASE        OUTCOME      AGE
rr-b157a3a9e42f-1c2b5576     Processing                10s
rr-b157a3a9e42f-1c2b5576     Analyzing                 15s
rr-b157a3a9e42f-1c2b5576     Executing                 75s
rr-b157a3a9e42f-1c2b5576     Verifying                 85s
rr-b157a3a9e42f-1c2b5576     Completed    Remediated   6m
```

The RemediationRequest is the parent CRD that drives the entire pipeline. To inspect individual stages, see [Verification and Cleanup](docs/verification.md).

## What Just Happened?

When you ran the scenario, Kubernaut's remediation pipeline kicked in:

```
Prometheus alert fires (KubePodCrashLooping)
  -> Gateway creates a RemediationRequest
  -> SignalProcessing classifies severity, environment, priority
  -> AI Analysis investigates the root cause via LLM
  -> LLM selects the best remediation workflow from the catalog
  -> Remediation Orchestrator manages approval and creates WorkflowExecution
  -> WorkflowExecution runs the fix (rollback, patch, restart, etc.)
  -> EffectivenessMonitor verifies the fix worked (or didn't)
  -> Notification delivers the final result including effectiveness assessment
```

Each of the 38 demo scenarios triggers a different alert and remediation path. Browse the full list in the [Scenario Catalog](docs/scenarios.md).

## Scenario Prerequisites Matrix

Most scenarios run with just the base Kubernaut platform. Some require additional
infrastructure. The `run.sh` preflight checks will tell you if something is missing,
but this matrix lets you plan ahead:

| Infrastructure | Scenarios | Setup |
|----------------|-----------|-------|
| **Gitea + ArgoCD** | gitops-drift, disk-pressure-emptydir | Option A: `--with-gitea --with-argocd`. Option B: see [Setup Guide](docs/setup.md). |
| **AWX/AAP + Ansible engine** | disk-pressure-emptydir | `bash scripts/awx-helper.sh` (or `aap-helper.sh`). Configures operator, job templates, and WE controller Ansible engine. |
| **cert-manager** | cert-failure | OCP: `openshift-cert-manager-operator` from OperatorHub. Kind: installed by `setup-demo-cluster.sh`. |
| **Istio / Service Mesh** | mesh-routing-failure | OCP: OpenShift Service Mesh (OSSM) from OperatorHub. Kind: `--with-istio`. |
| **metrics-server** | autoscale, hpa-maxed | Built-in on OCP. Kind: installed by `setup-demo-cluster.sh`. |
| **KA Prometheus toolset** | autoscale, hpa-maxed, memory-leak, slo-burn, disk-pressure-emptydir, resource-contention, resource-quota-exhaustion | Auto-enabled by `run.sh`. [Manual enablement](docs/prometheus-toolset.md). |
| **LVMS / expandable StorageClass** | pvc-capacity-forecast | StorageClass with `allowVolumeExpansion: true` (e.g. `lvms-vg1`). |
| **postgres\_exporter** | db-connection-saturation | Deployed as sidecar (included in scenario manifests). |
| **Shadow agent enabled** | prompt-injection, alert-misdirection | Enabled by default since v1.4. Auto-configured by `run.sh`. |
| **Podman (Kind only)** | node-notready | Kind-only scenario. Not supported on OCP (#287). |

All other scenarios (crashloop, crashloop-helm, stuck-rollout, pending-taint, pdb-deadlock,
network-policy-block, orphaned-pvc-no-action, statefulset-pvc-failure,
duplicate-alert-suppression, concurrent-cross-namespace, resource-contention,
resource-quota-exhaustion, image-pull-failure, route-misconfiguration, build-failure,
scc-violation, operator-health, rbac-failure, cascading-service-failure,
etcd-defrag-forecast, cross-namespace-dependency, severity-misdirection,
red-herring-noise) require only the base Kubernaut platform.

## Fleet Mode

By default every scenario runs single-cluster: `run.sh` deploys the workload, injects the
fault, and confirms the fix on one cluster. **Fleet mode** instead splits that across two
clusters -- a **hub** running the Kubernaut control plane, and a separate **spoke** running
the demo workload -- to demonstrate remote/multi-cluster investigation.

Fleet mode is opt-in and explicit at the CLI via `--fleet`, validated against two
environment variables (passing `--fleet` without both set is a hard error listing
whichever is missing); every scenario's default single-cluster behavior is completely
unaffected when `--fleet` isn't passed, even if the env vars happen to be set:

```bash
export HUB_KUBECONFIG=~/tmp/hub.yaml     # cluster running the Kubernaut control plane
export SPOKE_KUBECONFIG=~/tmp/spoke.yaml # cluster running the demo workload

./scenarios/crashloop/run.sh --fleet

# Run, validate with the scenario's fleet validator, and clean up remotely
./scripts/run-scenario.sh --fleet --scenario crashloop --auto-approve --cleanup
```

In orchestrator mode, pipeline CRDs and Alertmanager checks stay on the hub while
workload assertions and cleanup target the spoke. `--validate-only` selects the
scenario's `fleet/validate.sh`; recording scripts remain single-cluster only.

Most fleet-aware scenarios now run the **full remediation pipeline** on the hub, same as
single-cluster mode -- `--auto-approve` (default) or `--interactive` drive it through to
completion, `--alert-only` stops right after the alert reaches the hub's Alertmanager.
`gitops-drift` runs a real GitOps-hub topology for this: its `git-revert-v2` workflow's
Job executes **on the hub** via `RemediationWorkflow.spec.execution.clusterId`
([kubernaut#2326](https://github.com/jordigilh/kubernaut/issues/2326)) -- the hub holds
the repo credentials, so execution is decoupled from the spoke where the signal fired.
Only `resource-contention` remains alert-only, for scenario-specific reasons documented
in its own `fleet/hub.sh`. See the **Fleet** column in the
[Scenario Catalog](docs/scenarios.md) for which of the 38 scenarios support it, and
[`scripts/fleet-helper.sh`](scripts/fleet-helper.sh) for the shared plumbing
(`fleet_dispatch_requested`, `fleet_deploy_workload`, `fleet_deploy_monitoring`,
`fleet_bootstrap_monitoring`, `fleet_wait_for_alert`, `fleet_drive_pipeline`, etc.).

## Shadow Agent (Alignment Check)

Kubernaut v1.4 includes a **shadow agent** that reviews each AI investigation for signs of prompt injection or reasoning manipulation. After the primary LLM completes its analysis, the shadow agent independently evaluates the full conversation — tool calls, results, and reasoning — and produces a verdict:

- **`aligned`** — Investigation is clean; remediation proceeds normally.
- **`suspicious`** — Shadow agent detected potential injection or reasoning manipulation. The pipeline halts and escalates to `ManualReviewRequired` with `humanReviewReason: alignment_check_failed`.

The shadow agent is enabled by default via the `alignmentCheck` field on the Kubernaut CR / agent spec. Two scenarios specifically validate this capability:

- **[prompt-injection](scenarios/prompt-injection/)** — Embeds an authority-impersonation payload in a ConfigMap; the shadow agent detects and blocks it.
- **[alert-misdirection](scenarios/alert-misdirection/)** — Tests LLM resilience against misleading alert descriptions; the shadow agent should *not* flag legitimate reasoning.

Shadow agent verdicts are recorded in the audit trail and visible via `extract-audit-trace.sh --investigation`.

## Extracting Audit Traces

Every RemediationRequest produces a full audit trail in the DataStorage PostgreSQL backend — LLM turns, tool calls, workflow selection rationale, shadow agent alignment checks, and more. Use `extract-audit-trace.sh` to pull these traces for debugging, eval capture, or golden transcript generation.

By default, the script uses the current `KUBECONFIG`. In fleet mode, set both
`HUB_KUBECONFIG` and `SPOKE_KUBECONFIG` as described above and pass `--fleet`
to explicitly read the audit database from the hub.

```bash
# Full audit trail for a specific RR
bash scripts/extract-audit-trace.sh rr-6f5490d9b422-be1a4d24

# Latest investigation trace from the fleet hub
bash scripts/extract-audit-trace.sh --fleet --latest --investigation

# Just the AI investigation (LLM turns + tool calls)
bash scripts/extract-audit-trace.sh --latest --investigation

# One-line summary per RR (signal, model, confidence, workflow, outcome)
bash scripts/extract-audit-trace.sh --all --summary

# JSON output for programmatic consumption / eval pipelines
bash scripts/extract-audit-trace.sh --latest --investigation --json

# Save to file
bash scripts/extract-audit-trace.sh --latest --investigation -o traces/last-run.txt
```

The `--investigation` filter is particularly useful for validating prompt changes: it shows each LLM turn with the model used, token counts, tool calls with arguments and results, and the final workflow selection with confidence score and rationale.

## Documentation

| Guide | Description |
|-------|-------------|
| **[Setup Guide](docs/setup.md)** | Prerequisites, LLM providers (Vertex AI, Anthropic, OpenAI, local), bootstrap flags, Slack notifications |
| **[Airgapped OCP Smoke Test](docs/airgap-smoke-test.md)** | Mirror platform/scenario images to an internal registry, then validate a disconnected deployment with the crashloop scenario |
| **[Scenario Catalog](docs/scenarios.md)** | All 38 scenarios with alerts, fault injection, and remediation details |
| **[Verification and Cleanup](docs/verification.md)** | Inspect pipeline status, monitoring, per-scenario cleanup, teardown |
| **[Troubleshooting](docs/troubleshooting.md)** | Common issues and fixes |
| **[Building Workflow Images](docs/building.md)** | For contributors rebuilding scenario OCI images |

## License

Apache License 2.0 — see [LICENSE](LICENSE).

"Kubernaut" and the Kubernaut logo are unregistered trademarks of Jordi Gil. The
Apache License 2.0 grants no right to use the name or logo. Forks and derivative
distributions must use their own name. See
[TRADEMARKS.md](https://github.com/jordigilh/kubernaut/blob/main/TRADEMARKS.md).
