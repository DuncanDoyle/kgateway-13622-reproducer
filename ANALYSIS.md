# Root Cause Analysis: kgateway Control Plane Crash (Issue #13622)

**Issue:** [kgateway-dev/kgateway#13622](https://github.com/kgateway-dev/kgateway/issues/13622)
**Affected version:** kgateway v2.2.1
**Symptom:** Applying a `TrafficPolicy` without a `sectionName` that targets an `HTTPRoute` containing a `RequestRedirect` filter causes a nil pointer dereference panic in the kgateway control plane, resulting in a crash loop.

---

## The Panic

```
panic: runtime error: invalid memory address or nil pointer dereference
[signal SIGSEGV: segmentation violation code=0x1 addr=0x0 pc=0x2ae5f84]

goroutine 220 [running]:
github.com/kgateway-dev/kgateway/v2/pkg/kgateway/extensions2/plugins/trafficpolicy.(*trafficPolicyPluginGwPass).handlePerRoutePolicies(...)
        .../trafficpolicy/traffic_policy_plugin.go:688 +0xf4
github.com/kgateway-dev/kgateway/v2/pkg/kgateway/extensions2/plugins/trafficpolicy.(*trafficPolicyPluginGwPass).ApplyForRoute(...)
        .../trafficpolicy/traffic_policy_plugin.go:387 +0x98
```

Line 688 of `traffic_policy_plugin.go` is:

```go
action.IdleTimeout = spec.timeouts.routeStreamIdleTimeout
```

---

## The Defective Code

`handlePerRoutePolicies` in
`pkg/kgateway/extensions2/plugins/trafficpolicy/traffic_policy_plugin.go` (v2.2.1, lines 667–704):

```go
func (p *trafficPolicyPluginGwPass) handlePerRoutePolicies(
    spec trafficPolicySpecIr,
    out *envoyroutev3.Route,
) {
    // A parent route rule with a delegated backend will not have RouteAction set
    if out.GetAction() == nil {  // (1) guards only against a completely absent action
        return
    }

    action := out.GetRoute()     // (2) returns nil if action is NOT a RouteAction

    if spec.autoHostRewrite != nil && ... {
        if action.GetHostRewriteSpecifier() == nil { // would crash here if autoHostRewrite is set
            ...
        }
    }

    if spec.timeouts != nil {
        action.IdleTimeout = ...  // (3) CRASH — action is nil
        ...
    }
    ...
}
```

The Envoy `Route` proto uses a `oneof action` field with four possible variants:

| Variant | Go type | Returned by |
|---|---|---|
| Forward | `*Route_Route` | `GetRoute()` |
| Redirect | `*Route_Redirect` | `GetRedirect()` |
| Direct response | `*Route_DirectResponse` | `GetDirectResponse()` |
| Filter action | `*Route_FilterAction` | `GetFilterAction()` |

`GetAction()` returns a non-nil interface value as long as **any** variant is set.
`GetRoute()` returns a non-nil `*RouteAction` **only** when the variant is `Route_Route`.

The nil guard at step (1) prevents the crash for routes with no action at all (e.g., delegating parent routes), but does **not** prevent it for routes with a non-forwarding action such as `Route_Redirect`. As a result, `action` at step (2) is nil whenever the route is a redirect, and the write at step (3) dereferences that nil pointer.

---

## How a Redirect Action Ends Up on the Route

When kgateway translates an `HTTPRoute`, each rule is processed by
`envoyRoutes()` in `pkg/kgateway/translator/irtranslator/route.go`:

```go
func (h *httpRouteConfigurationTranslator) envoyRoutes(...) *envoyroutev3.Route {
    out := h.initRoutes(in, generatedName)   // (A) out.Action is nil

    if len(in.Backends) == 1 {
        out.Action = h.translateRouteAction(...)  // (B) sets Route_Route — only if backends exist
    } else if len(in.Backends) > 0 {
        out.Action = h.translateRouteAction(...)
    }

    routeProcessingErr := h.runRoutePlugins(in, out, ...)  // (C) plugins run HERE
    ...
}
```

For a rule with a `RequestRedirect` filter and **no backends**, step (B) is skipped
and `out.Action` remains nil going into step (C).

Inside `runRoutePlugins`, the **builtin plugin** processes the `RequestRedirect` filter
via `requestRedirectIr.apply()` in `pkg/krtcollections/builtin.go`:

```go
func (r *requestRedirectIr) apply(outputRoute *envoyroutev3.Route, ...) {
    outputRoute.Action = &envoyroutev3.Route_Redirect{
        Redirect: r.Redir,
    }
}
```

After this call, `out.GetAction()` is non-nil (a `Route_Redirect`), but `out.GetRoute()` returns nil.

The TrafficPolicy plugin runs next and calls `handlePerRoutePolicies`, which hits the crash.

---

## Why `sectionName` Absence is the Trigger

The difference lies in how the `PolicyIndex` attaches policies to the IR.

### With `sectionName: some-rule`

`TargetRefsToPolicyRefsWithSectionName` stores the policy with `PolicyRef.SectionName = "some-rule"`.
It is indexed under key `{..., SectionName: "some-rule"}`.

In `transformRules()` (`pkg/krtcollections/policy.go`, lines 1313–1346), each named rule
fetches only policies that explicitly target it:

```go
if r.Name != nil {
    policies = ToAttachedPolicies(
        h.policies.GetTargetingPolicies(kctx, src, string(*r.Name), srcLabels),
        opts...,
    )
}
```

The policy is stored in the `AttachedPolicies` of that specific `HttpRouteRuleIR`. It is only applied to the Envoy routes generated from that one rule. If that rule has a backend (not a redirect), `GetRoute()` returns a valid `RouteAction` and there is no crash.

### Without `sectionName`

`PolicyRef.SectionName = ""`. The policy is **not** found by the per-rule lookup above.
Instead, it is found by the route-level lookup (lines 1304–1307):

```go
AttachedPolicies: ToAttachedPolicies(
    h.policies.GetTargetingPolicies(kctx, src, "", i.GetLabels()),
    ...
),
```

This assigns the policy to `HttpRouteIR.AttachedPolicies` — the **route-level** collection.

In `runRoutePlugins()` (`pkg/kgateway/translator/irtranslator/route.go`, lines 392–394),
these route-level policies are propagated to **every** rule's processing context:

```go
if in.Parent != nil {
    attachedPolicies.Append(in.Parent.AttachedPolicies)
}
```

So the TrafficPolicy is applied to the Envoy routes of every rule — including redirect rules.
For those, the builtin redirect plugin has already set `Route_Redirect`, making `GetRoute()` return nil and triggering the crash.

### Summary

| | With `sectionName` | Without `sectionName` |
|---|---|---|
| Policy stored in | rule's `AttachedPolicies` | route's `AttachedPolicies` |
| Applied to | that rule only | **every** rule |
| Redirect rule affected? | No | **Yes** → crash |

---

## Plugin Execution Order

Within `runRoutePlugins`, policies are collected in priority order:

```go
attachedPolicies.Append(in.ExtensionRefs, in.AttachedPolicies)  // rule-level (high priority)
if in.Parent != nil {
    attachedPolicies.Append(in.Parent.AttachedPolicies)          // route-level (lower priority)
}
```

`in.ExtensionRefs` contains the builtin plugin entry for the `RequestRedirect` filter.
`in.Parent.AttachedPolicies` contains the TrafficPolicy.

The builtin plugin always executes before the TrafficPolicy plugin, so the redirect action
is already set on the route by the time `handlePerRoutePolicies` is called.

---

## The Fix

Add a nil guard for `action` immediately after `out.GetRoute()`:

```go
// in handlePerRoutePolicies, after line 676
action := out.GetRoute()
if action == nil {
    // The route has a non-forwarding action (e.g. redirect or direct response).
    // Policies that require a RouteAction cannot be applied here.
    return
}
```

This is safe because all the policies handled by `handlePerRoutePolicies`
(timeouts, retry, auto-host-rewrite, URL rewrite) are forwarding-only semantics that
have no meaning on redirect or direct-response routes.

Note that `applyURLRewrite` (called unconditionally at the end of the function) also
operates on the route action and should be reviewed for the same class of bug.

The same gap exists in `main` as of the time of writing — the fix has not yet been merged.

---

## Affected Code Paths

All fields of `trafficPolicySpecIr` accessed via `action` in `handlePerRoutePolicies`
are vulnerable if `action` is nil:

| Line | Field | Condition |
|---|---|---|
| 680 | `action.GetHostRewriteSpecifier()` | `spec.autoHostRewrite != nil` |
| 688 | `action.IdleTimeout` | `spec.timeouts != nil` |
| 691 | `action.GetTimeout()` | `spec.timeouts != nil` |
| 692 | `action.Timeout` | `spec.timeouts != nil && action.GetTimeout() == nil` |
| 698 | `action.GetRetryPolicy()` | `spec.retry != nil` |
| 699 | `action.RetryPolicy` | `spec.retry != nil && action.GetRetryPolicy() == nil` |

The user-reported crash lands on line 688 because their policy sets `timeouts` but not
`autoHostRewrite`. A policy that sets `autoHostRewrite` would crash earlier, on line 680.
