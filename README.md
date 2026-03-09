# Reproducer: kgateway Control Plane Crash (Issue #13622)

Minimal reproducer for [kgateway-dev/kgateway#13622](https://github.com/kgateway-dev/kgateway/issues/13622):
applying a `TrafficPolicy` that targets an `HTTPRoute` **without a `sectionName`** crashes the kgateway control plane with a nil pointer dereference when the route contains a `RequestRedirect` filter.

**Affected version:** kgateway v2.2.1

## Repository Layout

```
install/
  install-kgateway-with-helm.sh   # installs Gateway API CRDs + kgateway v2.2.1 via Helm
  kgateway-helm-values.yaml       # Helm values used during installation
  setup.sh                        # deploys the Gateway, GatewayParameters and HTTPRoute

gateways/
  gw-parameters.yaml              # GatewayParameters (custom envoy log level)
  gw.yaml                         # Gateway (HTTP on port 80, namespace selector)

routes/
  redirect-httproute.yaml         # HTTPRoute with a single RequestRedirect rule

policies/
  crash-policy-tp.yaml            # TrafficPolicy that triggers the crash
```

## Prerequisites

- A running Kubernetes cluster (tested on EKS v1.33)
- `kubectl` configured against that cluster
- `helm` v3
- Sufficient RBAC to create namespaces and install CRDs

## Installation

### 1. Install kgateway

```bash
cd install
./install-kgateway-with-helm.sh
```

This installs:
- Gateway API CRDs (experimental channel, v1.4.0)
- kgateway CRDs and controller (v2.2.1) into the `kgateway-system` namespace

Wait for the controller to be ready before continuing:

```bash
kubectl -n kgateway-system rollout status deployment/kgateway
```

### 2. Deploy the Gateway and HTTPRoute

```bash
cd install
./setup.sh
```

This script:
- Creates the `ingress-gw` namespace
- Applies `GatewayParameters` and the `Gateway`
- Labels the `default` namespace so the gateway accepts routes from it (`shared-gateway-access: "true"`)
- Applies the `HTTPRoute` (`redirect-route` in namespace `default`) — a single rule that issues a 301 redirect to HTTPS for all paths

At this point the control plane is healthy. Verify:

```bash
kubectl -n kgateway-system logs deployment/kgateway
```

## Triggering the Bug

Apply the `TrafficPolicy`:

```bash
kubectl apply -f policies/crash-policy-tp.yaml
```

The `TrafficPolicy` targets the `HTTPRoute` by name **without a `sectionName`**, with a `timeouts` configuration. Within seconds the kgateway pod crashes with:

```
panic: runtime error: invalid memory address or nil pointer dereference
...
github.com/kgateway-dev/kgateway/v2/pkg/kgateway/extensions2/plugins/trafficpolicy.(*trafficPolicyPluginGwPass).handlePerRoutePolicies(...)
        .../trafficpolicy/traffic_policy_plugin.go:688
```

The pod will restart, crash again on the next reconcile, and enter a crash loop as long as the `TrafficPolicy` object exists.

### Confirming the Crash

```bash
kubectl -n kgateway-system logs deployment/kgateway | grep -A 20 "panic:"
# or watch the restart count climb:
kubectl -n kgateway-system get pods -w
```

### Workaround

Add `sectionName` to the `targetRef` so the policy only targets the specific rule you care about:

```yaml
spec:
  targetRefs:
  - group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: redirect-route
    sectionName: redirect-rule   # <-- limits scope to this rule only
  timeouts:
    request: "30s"
```

This avoids attaching the policy to the redirect rule, so `handlePerRoutePolicies` never receives a route with a `RedirectAction`.

## Analysis

When a `TrafficPolicy` has no `sectionName`, it is attached to the `HTTPRoute` as a whole and applied to **every** rule during translation, including rules that generate Envoy `redirect` routes (from `RequestRedirect` filters). The `handlePerRoutePolicies` function guards against a completely missing action (`GetAction() == nil`) but not against a non-forwarding action type. When the action is a `Route_Redirect`, `GetRoute()` returns `nil`, and the subsequent attempt to write `action.IdleTimeout` dereferences that nil pointer.

See [ANALYSIS.md](ANALYSIS.md) for the full code-level analysis.
