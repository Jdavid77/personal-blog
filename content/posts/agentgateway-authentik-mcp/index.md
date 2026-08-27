+++
date = '2026-08-26T00:00:00+01:00'
draft = false
title = 'Securing MCP Servers with AgentGateway and Authentik on Kubernetes'
showTableOfContents = true
tags = ["Authentication", "Kubernetes", "MCP", "Terraform", "AgentGateway", "AI"]
showHero = true
heroStyle = "background"
layoutBackgroundHeaderSpace = false
+++

## The Problem

As we all know by now, MCP servers give AI agents access to tools. I do think the case for MCP servers still holds if you want a controlled, observable and secure environment. The issue is authentication. MCP has none built in, so the moment you expose a server outside your cluster, anyone who can reach the endpoint can use it.


Most IdPs don't comply with the MCP auth specification out of the box and don't expose resource and authorization server metadata in a format an MCP client expects.

AgentGateway solves this by sitting between the client and the IdP, handling dynamic client registration on the client's behalf. Your MCP clients register once through the gateway, and the gateway translates everything into a format the IdP understands.

This post covers that setup using **AgentGateway** as the gateway and **Authentik** as the identity provider.

---

## Prerequisites

- [**AgentGateway**](https://agentgateway.dev/): Assuming you already have your Gateway API set up with an SSL certificate attached to it
- [**Authentik**](https://goauthentik.io/): The identity provider for this tutorial. Assuming you already have it installed
- [**kmcp controller**](https://kagent.dev/docs/kmcp/deploy/install-controller/): (Optional) Deploys MCP servers via the `MCPServer` CRD
- **Agentic Harness**: Using Claude Code for this example
- **Terraform**: (Optional) to create the OAuth Resources

Skipping kmcp completely is totally valid here. Helm charts and plain manifests work too.

---

## Step 1: Setup the MCP Server

This tutorial uses a basic [Kubernetes MCP](https://github.com/containers/kubernetes-mcp-server) server. It uses the default `view` ClusterRole to give read-only permissions to a dedicated service account. The `MCPServer` CR manages the lifecycle of the MCP server.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kubernetes-mcp
  namespace: ai
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: kubernetes-mcp-view
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: view
subjects:
  - kind: ServiceAccount
    name: kubernetes-mcp
    namespace: ai
---
apiVersion: kagent.dev/v1alpha1
kind: MCPServer
metadata:
  name: kubernetes-mcp
  namespace: ai
spec:
  transportType: http
  httpTransport:
    targetPort: 8080
    path: /mcp
  deployment:
    image: ghcr.io/containers/kubernetes-mcp-server:v0.0.66
    port: 8080
    serviceAccountName: kubernetes-mcp
    args:
      - --config
      - /etc/kubernetes-mcp-server/config.toml
    # Check configuration file below
    volumeMounts:
      - name: mcp-config
        mountPath: /etc/kubernetes-mcp-server
        readOnly: true
    volumes:
      - name: mcp-config
        configMap:
          name: kubernetes-mcp-config
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop:
          - ALL
      readOnlyRootFilesystem: true
      runAsNonRoot: true
      seccompProfile:
        type: RuntimeDefault
---
# Example configuration for the 
# Kubernetes MCP Server
apiVersion: v1
kind: ConfigMap
metadata:
  name: kubernetes-mcp-config
  namespace: ai
data:
  config.toml: |-
    # Use SA token
    cluster_provider_strategy = "in-cluster"
    disable_destructive = true
    list_output = "table"
    log_level = 2
    port = "8080"
    read_only = true
    stateless = true
```

Apply these manifests and verify everything came up correctly (the CRD creates the `Service` and the `Deployment` automatically):

```shell
$ kubectl get mcpserver kubernetes-mcp -n ai
NAME             READY   AGE
kubernetes-mcp   True    1m

$ kubectl get deployment kubernetes-mcp -n ai
NAME             READY   UP-TO-DATE   AVAILABLE   AGE
kubernetes-mcp   1/1     1            1           1m

$ kubectl get service kubernetes-mcp -n ai
NAME             TYPE        CLUSTER-IP    EXTERNAL-IP   PORT(S)    AGE
kubernetes-mcp   ClusterIP   10.97.46.35   <none>        8080/TCP   1m
```

Verify that the service is configured to use the MCP protocol.

```shell {hl_lines=[14]}
$ kubectl get svc kubernetes-mcp -n ai -oyaml

apiVersion: v1
kind: Service
metadata:
  name: kubernetes-mcp
  namespace: ai
spec:
  ...
  ipFamilies:
  - IPv4
  ipFamilyPolicy: SingleStack
  ports:
  - appProtocol: "kgateway.dev/mcp"
    name: http
    port: 8080
    protocol: TCP
    targetPort: 8080
  selector:
    app.kubernetes.io/instance: kubernetes-mcp
    app.kubernetes.io/name: kubernetes-mcp
  ...

```

> [!TIP]
> If you're not using kmcp, set `appProtocol: agentgateway.dev/mcp` on your Service manually — AgentGateway won't recognize the backend without it.

Then create an `AgentgatewayBackend` to register the MCP server with AgentGateway:

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: mcp
spec:
  mcp:
    targets:
      - name: kubernetes-mcp
        static:
          host: kubernetes-mcp.ai.svc.cluster.local
          port: 8080
          protocol: StreamableHTTP
```

```shell
$ kubectl get agentgatewaybackend -n ai
NAMESPACE    NAME     ACCEPTED   AGE
ai           mcp      True       1m
```

---

## Step 2: Setup Authentik OAuth Provider

We'll use the official Terraform provider to create an OAuth provider, its corresponding application, and the user group. You can create these via the Authentik UI instead if you prefer.

```hcl
# data.tf

# Use default authorization flow created by Authentik during bootstrap
data "authentik_flow" "authorization" {
  slug = "default-provider-authorization-implicit-consent"
}

# Use default invalidation flow created by Authentik during bootstrap
data "authentik_flow" "invalidation" {
  slug = "default-provider-invalidation-flow"
}

# Use default self-signed certificate created by Authentik during bootstrap
data "authentik_certificate_key_pair" "self-signed" {
  name = "authentik Self-signed Certificate"
}

data "authentik_property_mapping_provider_scope" "oauth2" {
  managed_list = [
    "goauthentik.io/providers/oauth2/scope-email",
    "goauthentik.io/providers/oauth2/scope-openid",
    # The profile scope is what puts the groups claim in the token
    "goauthentik.io/providers/oauth2/scope-profile",
  ]
}
```

```hcl
# main.tf

resource "random_id" "client_id" {
  # Random client ID to be used by the provider
  byte_length = 40
}

resource "authentik_provider_oauth2" "agentgateway-mcp" {
  name               = "agentgateway-mcp"
  client_id          = random_id.client_id.dec
  authorization_flow = data.authentik_flow.authorization.id
  invalidation_flow  = data.authentik_flow.invalidation.id
  # MCP clients are public clients that use PKCE, can't use "confidential" here
  client_type        = "public"
  property_mappings  = data.authentik_property_mapping_provider_scope.oauth2.ids
  signing_key        = data.authentik_certificate_key_pair.self-signed.id
  # For this setup let's assume the callback port will be 9999
  # We'll configure it later in the .mcp.json,
  # so we can restrict this to "http://localhost:9999/.*"
  allowed_redirect_uris = [{ matching_mode = "regex", url = "http://localhost:9999/.*" }]
  # Puts the Authentik username in the JWT sub claim, makes logs readable
  sub_mode    = "user_username"
  grant_types = ["authorization_code", "refresh_token", "client_credentials"]
}

resource "authentik_application" "agentgateway-mcp" {
  name              = "agentgateway-mcp"
  slug              = "agentgateway-mcp"
  protocol_provider = authentik_provider_oauth2.agentgateway-mcp.id
  group             = "AI"
  meta_icon         = "<logo-image-url-address-here>"
  meta_description  = "Agentgateway MCP OAuth Application"
}

resource "authentik_group" "mcp" {
  name         = "mcp-users"
  # Add users via UI
  users        = []
  is_superuser = false
}
```

> [!NOTE]
> `client_credentials` isn't needed for the browser login flow. It's for machine-to-machine auth (e.g. service accounts) where there's no user involved. We'll use it later to walk through the token exchange without a browser.

```hcl
# outputs.tf

# Will be needed to configure AgentGatewayPolicy
output "client_id" {
  sensitive = true
  value     = random_id.client_id.dec
}
```

---

## Step 3: Configure the AgentgatewayPolicy

To enforce authentication and authorization for the MCP backend, apply an `AgentgatewayPolicy`. AgentGateway has a native Authentik provider that serves authorization metadata from authentik’s OpenID Connect discovery document. The policy will also validate tokens that Authentik issues

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: mcp-authentik-authn
spec:
  # Target the HTTPRoute we will create later
  targetRefs:
  - group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: mcp
  traffic:
    jwtAuthentication:
      mode: Strict
      providers:
        # Get the issuer url from the Oauth Provider configs in the UI
        # Make sure to use a public domain
        # Using an internal cluster address would result in MCP clients
        # outside of the cluster not being able to connect to Authentik
      - issuer: "https://auth.example.com/application/o/agentgateway-mcp/"
        audiences:
        - "<client-id-from-terraform-output>"
        jwks:
          remote:
            backendRef:
              # Point to Authentik Server Service
              name: authentik-server
              kind: Service
              namespace: security
              port: 80
              # Get this path from the Oauth Provider configs in the UI
            jwksPath: "/application/o/agentgateway-mcp/jwks/"
      mcp:
        provider: Authentik
        clientId: "<client-id-from-terraform-output>"
        resourceMetadata:
          resource: https://mcp.example.com/mcp
          scopesSupported:
          - openid
          - profile
          bearerMethodsSupported:
          - header
    authorization:
      action: Allow
      policy:
        matchExpressions:
        # Only allow users in the "mcp-users" group to access the MCP
        - '"mcp-users" in jwt.groups'
```

Replace `<client-id-from-terraform-output>` with the value from the terraform output. Replace `auth.example.com` and `mcp.example.com` with your actual domains.

---

## Step 4: Setup the HTTPRoute

Create an `HTTPRoute` that points traffic at the `AgentgatewayBackend`:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: mcp
spec:
  # Adapt the parameters to
  # your gateway specification
  parentRefs:
    - name: gateway
      namespace: ai
      sectionName: https
  hostnames:
    - mcp.example.com
  rules:
  - backendRefs:
    - group: agentgateway.dev
      kind: AgentgatewayBackend
      name: mcp
    matches:
    # Main MCP endpoint
    - path:
        type: PathPrefix
        value: /mcp
    # Client fetches resource server metadata to find the authorization
    # server URL. AgentGateway serves this automatically.
    - path:
        type: PathPrefix
        value: /.well-known/oauth-protected-resource/mcp
    # Client fetches authorization server metadata to get the token endpoint,
    # JWKS URI, and the dynamic client registration endpoint. AgentGateway
    # serves this and registers the client with Authentik on the client's behalf.
    - path:
        type: PathPrefix
        value: /.well-known/oauth-authorization-server/mcp
```

> [!WARNING]
> If you're using browser-based MCP clients, make sure to add CORS filters to the route. Refer to the official AgentGateway docs for that.

## How the flow works

When the MCP client connects for the first time:

1. The MCP client POSTs to `/mcp` to initialize the session. AgentGateway has no valid token yet, so it returns a `401` with a `WWW-Authenticate` header pointing at `/.well-known/oauth-protected-resource/mcp`.

   ```shell
   curl -i https://mcp.example.com/mcp -X POST \
     -H "Content-Type: application/json" \
     -d '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}},"id":1}'

   HTTP/2 401
   www-authenticate: Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp"
   content-type: application/json
   date: Wed, 26 Aug 2026 19:06:57 GMT
   content-length: 65

   {"error":"unauthorized","error_description":"JWT token required"}
   ```

1. The client fetches resource metadata at that path. AgentGateway serves it automatically. The response tells the client which authorization server is responsible.

   ```shell
   curl -s https://mcp.example.com/.well-known/oauth-protected-resource/mcp | jq
   {
     "resource": "https://mcp.example.com/mcp",
     "authorization_servers": [
       "https://mcp.example.com/mcp"
     ],
     "mcp_protocol_version": "2025-06-18",
     "resource_type": "mcp-server",
     "bearer_methods_supported": [
       "header"
     ],
     "scopes_supported": [
       "openid",
       "profile"
     ]
   }
   ```

1. It also fetches the authorization server metadata. AgentGateway serves this too. The response includes the token endpoint, JWKS URI, and the dynamic client registration endpoint.

   ```shell
   curl -s https://mcp.example.com/.well-known/oauth-authorization-server/mcp \
     | jq '{issuer, jwks_uri, authorization_endpoint, registration_endpoint}'
   {
     "issuer": "https://auth.example.com/application/o/agentgateway-mcp/",
     "jwks_uri": "https://auth.example.com/application/o/agentgateway-mcp/jwks/",
     "authorization_endpoint": "https://auth.example.com/application/o/authorize/",
     "registration_endpoint": "https://mcp.example.com/.well-known/oauth-authorization-server/mcp/client-registration"
   }
   ```

1. The client registers itself by POSTing to the registration endpoint. AgentGateway forwards this to Authentik and hands the resulting `client_id` back.

   ```shell
   curl -s -X POST https://mcp.example.com/.well-known/oauth-authorization-server/mcp/client-registration \
     -H "Content-Type: application/json" \
     -d '{"client_name":"test-mcp-client","redirect_uris":["http://localhost:9999/callback"]}' \
     | jq -r '.client_id'

   # e.g 
   # 2051528611197305076177514453470682966907521782151600457328389209128896650981937688282404173261494
   ```

1. Normally a browser would open here, the user logs in with a PKCE challenge, and the code gets exchanged for a token. To skip the browser and actually see the exchange, we'll use a service account with the `client credentials` grant instead. Either way the result is a signed JWT with the user's groups.

   ```shell
   #!/bin/bash

   # Create a Service Account 
   # in the Authentik UI 
   # and note its token and username
   # Make sure to add it to the `mcp-users` group

   SA_NAME="<your-service-account-name>"
   SA_TOKEN="<your-service-account-token>"
   CLIENT_ID="<client-id-from-previous-step>"

   TOKEN=$(curl -s -X POST https://auth.example.com/application/o/token/ \
     -d grant_type=client_credentials \
     -d "client_id=${CLIENT_ID}" \
     -d "username=${SA_NAME}" \
     -d "password=${SA_TOKEN}" \
     # Can't forget this bit , otherwise groups wont be added to the token
     -d "scope=openid profile" | jq -r '.access_token')

   # Verify the groups claim is present
   echo "$TOKEN" | cut -d. -f2 | base64 -d 2>/dev/null | jq '{sub, groups}'
   # {
   #   "sub": "test-sa",
   #   "groups": ["mcp-users"]
   # }
   ```

1. The MCP client retries `/mcp` with the token in the `Authorization: Bearer` header. AgentGateway validates the JWT signature against Authentik's JWKS, checks that `"mcp-users" in jwt.groups`, and if both pass, forwards the request to the MCP server.

   ```shell
   curl -i -X POST https://mcp.example.com/mcp \
     -H "authorization: Bearer ${TOKEN}" \
     -H 'content-type: application/json' \
     -H 'accept: application/json, text/event-stream' \
     -d '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1.0"}},"id":1}'

   HTTP/2 200
   content-type: text/event-stream
   cache-control: no-cache
   mcp-session-id: a9UuHUd5pk0bMBUj...
   date: Thu, 27 Aug 2026 13:30:53 GMT

   event: message
   # data formatted for clarity
   data: {
     "jsonrpc": "2.0",
     "id": 1,
     "result": {
       "protocolVersion": "2025-06-18",
       "capabilities": {
         "prompts": { "listChanged": true },
         "resources": { "subscribe": true, "listChanged": true },
         "tools": { "listChanged": true }
       },
       "serverInfo": { "name": "agentgateway", "version": "1.4.1" },
       "instructions": "This server is a gateway to a set of mcp servers. It is responsible for routing requests to the correct server and aggregating the results."
     }
   }
   ```

---

## Testing with Claude Code

Create a `.mcp.json` file in your project directory:

```json
{
  "mcpServers": {
    "test-mcp": {
      "type": "http",
      "url": "https://mcp.example.com/mcp",
      "oauth": {
        // Make sure it matches the port you defined in the callback URL
        "callbackPort": 9999
      }
    }
  }
}
```

Claude Code picks this up automatically when you open a project that contains it. Run `/mcp` and you'll see the server listed as needing authentication:

{{< figure src="mcp-needs-auth.png" alt="test-mcp needs authentication" class="post-img" >}}

Select it to trigger the OAuth flow. A browser tab opens with the Authentik login page:

{{< figure src="authentik-login.png" alt="Authentik login page" class="post-img" >}}

Log in with your Authentik credentials and Claude Code completes the handshake:

{{< figure src="mcp-auth-success.png" alt="Authentication successful" class="post-img" >}}

---

## Useful Resources

- [AgentGateway MCP Auth with Authentik](https://agentgateway.dev/docs/kubernetes/latest/mcp/auth/authentik/#verify-mcp-auth)
- [AgentGateway MCP Auth overview](https://agentgateway.dev/docs/kubernetes/latest/mcp/auth/about/)
- [kmcp MCP Server deployment](https://kagent.dev/docs/kmcp/deploy/server/)
