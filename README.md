# agentgateway agent identity plugin

**Solo Enterprise for agentgateway only.** Native plugins are an Enterprise feature and need a Solo Enterprise for agentgateway licence. Open source agentgateway cannot load them. See [About native plugins](https://docs.solo.io/agentgateway/standalone/latest/documentation/plugins/about/).

## The problem

Several kagent agents can share one ModelConfig. If that configuration uses one API key, the gateway sees the same caller for every agent. Agent Substrate gives each agent session an Actor token, but that token identifies the Actor and its namespace, not the kagent Agent.

This Rust plugin asks kagent which Agent is calling. The gateway can then authorise, rate limit, budget and log each agent separately while the agents continue to share a ModelConfig.

## How it works

1. Set `spec.actorJwt.audiences` on the kagent ModelConfig to `[agw-llm, kagent-agent-info]`. The Agent Substrate egress gateway adds the Actor token to each model request.
2. agentgateway verifies the token with `jwtAuth`. Set `preserveToken: true` so the plugin can still read it.
3. The plugin runs at `postAuthentication`. It sends the same token to kagent's `kagent.api.v1.AgentIdentityService/ResolveAgentIdentity` over gRPC-Web, with an empty request.
4. kagent reads the session's Actor binding and returns the Agent. The caller cannot choose the Agent name.
5. The plugin removes the `Authorization` header and sets metadata for later policies and access logs.

| CEL field | Value |
| --- | --- |
| `agentid.agent` | Agent namespace and name, `<namespace>/<name>` |
| `agentid.uid` | Kubernetes UID of the Agent |
| `agentid.sessionId` | kagent session of the Actor |

Answers are cached against the SHA-256 of the token until the token expires or `cacheMaxSeconds` passes, whichever comes first. Failed lookups are not cached. If a token from the configured issuer cannot be resolved, the plugin returns `403`. This includes a lookup that times out, a malformed reply and a token without the `kagent-agent-info` audience.

Requests without a verified JWT from the configured issuer, such as API-key callers, pass through this plugin without a lookup or identity metadata. Use strict `jwtAuth`, or an authorisation rule requiring `has(agentid.agent)`, if every caller must be an identified agent.

## Requirements

- Docker, to build the Linux shared library.
- Solo Enterprise for agentgateway 2026.12.2 and its licence key, supplied as `ENTERPRISE_AGENTGATEWAY_LICENSE_KEY`.
- Solo Enterprise for kagent 2026.12.2 running on Agent Substrate, with the `AgentIdentityService` lookup API, and a Solo Enterprise for kagent licence.
- Network access from the gateway to the kagent controller's gRPC port (8083 by default), and from the agents to the gateway.

The plugin is pinned to revision `07992e14cd33be696267ae9b5576e5bb7e650465` of [solo-io/agentgateway-plugins](https://github.com/solo-io/agentgateway-plugins). The plugin ABI is only guaranteed for the gateway version the SDK was built for. Rebuild and test the plugin when you change the gateway version. Native plugins run inside the gateway process and are not sandboxed, so load only plugins you trust.

## Build

```sh
./build.sh
```

This runs the unit tests and writes `dist/plugin.so`. The default architecture is `arm64`. For x86_64:

```sh
./build.sh amd64
```

Use the architecture of the gateway. The [official SDK repository](https://github.com/solo-io/agentgateway-plugins) contains more plugin examples.

## Configure kagent

```sh
kubectl apply -f - <<'EOF'
apiVersion: api.kagent.dev/v1alpha3
kind: ModelConfig
metadata:
  name: identity-model
  namespace: kagent
spec:
  provider: OpenAI
  model: lab-model
  openAI:
    baseUrl: http://agent-identity-gateway.agent-identity.svc.cluster.local/v1
  actorJwt:
    audiences: [agw-llm, kagent-agent-info]
    expirationSeconds: 900
EOF
```

Point your agents at this ModelConfig. The HTTP address above is for traffic inside a test cluster. Use TLS when the token crosses a network you do not control.

## Load and configure the gateway

[examples/gateway.yaml](examples/gateway.yaml) is a complete standalone configuration with a mock model backend. Change `llm.models` to your model provider before using it for real traffic. The provider needs its own credential because the plugin removes the Actor token before forwarding the request.

Get the public signing keys of the Agent Substrate issuer from `/openid/v1/jwks` and save them as `jwks.json`. Refresh that file when the issuer rotates its keys.

In Kubernetes, the following retrieves them over verified TLS. It requires the default Agent Substrate issuer.

```sh
kubectl get clustertrustbundle servicedns.podcert.ate.dev:identity:primary-bundle -o jsonpath='{.spec.trustBundle}' > /tmp/agentid-idp-ca.crt
kubectl -n ate-system port-forward svc/idp 18443:443 &
IDP_FORWARD_PID=$!
sleep 2
curl -fsS --retry 5 --retry-connrefused --noproxy '*' --cacert /tmp/agentid-idp-ca.crt --resolve idp.ate-system.svc:18443:127.0.0.1 https://idp.ate-system.svc:18443/openid/v1/jwks -o jwks.json
kill "$IDP_FORWARD_PID"
rm -f /tmp/agentid-idp-ca.crt
```

```sh
mkdir -p plugins/agentid
cp dist/plugin.so plugins/agentid/plugin.so
cp examples/gateway.yaml config.yaml
export ENTERPRISE_AGENTGATEWAY_LICENSE_KEY
docker run --rm --user "$(id -u):$(id -g)" -e ENTERPRISE_AGENTGATEWAY_LICENSE_KEY -e AGW_PLUGIN_PATH=/plugins -v "$PWD/config.yaml:/config/gateway.yaml:ro" -v "$PWD/jwks.json:/config/jwks.json:ro" -v "$PWD/plugins:/plugins:ro" us-docker.pkg.dev/solo-public/enterprise-agentgateway/agentgateway-enterprise:2026.12.2 -f /config/gateway.yaml --validate-only
```

Build a gateway image containing the plugin and load it into kind:

```sh
docker build -f Dockerfile.gateway -t agent-identity-gateway:local .
kind load docker-image agent-identity-gateway:local --name agentid-lab
```

Create the namespace and deploy the gateway:

```sh
kubectl create namespace agent-identity --dry-run=client -o yaml | kubectl apply -f -
kubectl -n agent-identity create secret generic agent-identity-gateway --from-literal=ENTERPRISE_AGENTGATEWAY_LICENSE_KEY="$ENTERPRISE_AGENTGATEWAY_LICENSE_KEY" --from-file=gateway.yaml=config.yaml --from-file=jwks.json=jwks.json --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: agent-identity-gateway
  namespace: agent-identity
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: agent-identity-gateway
  template:
    metadata:
      labels:
        app: agent-identity-gateway
    spec:
      automountServiceAccountToken: false
      securityContext:
        fsGroup: 65532
      containers:
      - name: agentgateway
        image: agent-identity-gateway:local
        imagePullPolicy: Never
        args: ["-f", "/config/gateway.yaml"]
        env:
        - name: ENTERPRISE_AGENTGATEWAY_LICENSE_KEY
          valueFrom:
            secretKeyRef:
              name: agent-identity-gateway
              key: ENTERPRISE_AGENTGATEWAY_LICENSE_KEY
        ports:
        - containerPort: 3000
        volumeMounts:
        - name: gateway
          mountPath: /config/gateway.yaml
          subPath: gateway.yaml
          readOnly: true
        - name: gateway
          mountPath: /config/jwks.json
          subPath: jwks.json
          readOnly: true
      volumes:
      - name: gateway
        secret:
          secretName: agent-identity-gateway
          defaultMode: 0444
---
apiVersion: v1
kind: Service
metadata:
  name: agent-identity-gateway
  namespace: agent-identity
spec:
  selector:
    app: agent-identity-gateway
  ports:
  - port: 80
    targetPort: 3000
EOF
kubectl -n agent-identity rollout status deployment/agent-identity-gateway --timeout=5m
kubectl -n agent-identity logs deployment/agent-identity-gateway | grep 'loaded plugin'
```

The expected log entry contains `loaded plugin` and `name=agentid`. Restart the deployment after changing the Secret, because files mounted with `subPath` do not update automatically.

To use the plugin with the agentgateway Kubernetes control plane instead, package the library as an image and attach it with `EnterpriseAgentgatewayPolicy`, as described in the [Kubernetes deployment guide](https://docs.solo.io/agentgateway/kubernetes/latest/documentation/plugins/deploy/). The deployment above runs the standalone gateway inside the cluster.

### Plugin settings

| Setting | Required | Default | Meaning |
| --- | --- | --- | --- |
| `lookupUrl` | Yes | | Absolute base URL of the kagent controller's gRPC port |
| `issuer` | Yes | | Only tokens from this issuer are resolved |
| `timeoutMs` | No | `3000` | Lookup timeout in milliseconds |
| `cacheMaxSeconds` | No | `3600` | Maximum cache lifetime; the token's expiry still applies |
| `cacheMaxEntries` | No | `4096` | Maximum number of cached answers |

The plugin's `name` sets the CEL prefix. If you rename it, update every `agentid.*` expression. To use the Agent as a budget subject, set:

```yaml
config:
  standardAttributes:
    agent: 'agentid.agent'
```

See [attribute budgets](https://docs.solo.io/agentgateway/standalone/latest/documentation/llm/cost-controls/budget-limits/attribute-budgets/).

## Test

```sh
docker run --rm -v "$PWD:/src" -w /src docker.io/library/rust:1.100.0-bookworm cargo test --release --locked
```

The unit tests cover URL construction, reply decoding, invalid replies, cache expiry and size, callers without a Substrate token, and failed lookups.

To test against a running gateway, send a request with no token:

```sh
kubectl -n agent-identity port-forward svc/agent-identity-gateway 3000:80
```

In another terminal:

```sh
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:3000/v1/chat/completions -H 'content-type: application/json' -d '{"model":"lab-model","messages":[{"role":"user","content":"What is the status of ticket 1042?"}]}'
```

This returns `401`. Then send a message to a kagent agent that uses the ModelConfig and read the gateway log:

```sh
kubectl -n agent-identity logs deployment/agent-identity-gateway --tail=30
```

The access log contains the resolved `agent` as `<namespace>/<name>`.

Walkthrough: [Build an agentgateway plugin: agent identity for kagent](https://mastertheagent.com/solo/agentgateway-agent-identity-kind/).

## Official documentation

- [About native plugins, standalone](https://docs.solo.io/agentgateway/standalone/latest/documentation/plugins/about/)
- [Deploy a plugin, standalone](https://docs.solo.io/agentgateway/standalone/latest/documentation/plugins/deploy/)
- [About native plugins, Kubernetes](https://docs.solo.io/agentgateway/kubernetes/latest/documentation/plugins/about/)
- [Deploy a plugin, Kubernetes](https://docs.solo.io/agentgateway/kubernetes/latest/documentation/plugins/deploy/)
- [kagent runtime identity](https://docs.solo.io/kagent/latest/operations/runtime/identity/)
- [Rust SDK and examples](https://github.com/solo-io/agentgateway-plugins)

## Licence

Copyright 2027 Tom O'Rourke. Licensed under the [Apache License, Version 2.0](LICENSE).
