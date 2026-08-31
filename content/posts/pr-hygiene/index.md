+++
date = '2026-08-22T12:02:02+01:00'
draft = false
title = 'GitHub PR Hygiene, Measured with OpenTelemetry'
showTableOfContents = true
tags = ["opentelemetry", "observability", "kubernetes", "github"]
showHero = true
heroStyle = "background"
layoutBackgroundHeaderSpace = false
+++

## The Problem

Yes, I run Renovate to automatically update my repository dependencies. Yes, PR's stay open longer then they should. (I do have auto-merge for a few components and ran a n8n workflow that merges all minor/patch updates every Sunday so it ain't that bad).

**The problem is the major updates**. These ones don't auto-merge. Renovate keeps bumping the version on the same PR until you merge it. Leave it open long enough and you're no longer merging v2 to v3 — you're merging v2 to v4, skipping whatever broke in between. That, combined with random experimental branches, means things could pile up fast.

I wanted a monitoring solution that answered two questions instantly:

- *What PR's / Branches are currently open?*
- *How long has it been open?*

And yes, an AI agent could also do the job but that would imply me setting up more stuff and I still don't trust AI enough to merge major updates.

---

## Prerequisites

- **OpenTelemetry Operator** - Make use of the Collector CR
- **Prometheus** - for metrics scraping
- **Grafana** - for dashboard visualization
- **External Secrets Operator** - for GitHub App token generation

---

## Step 1 - Setup ESO to authenticate with Github

1. Register a Github app , make sure to save your **App ID**
2. Generate a Private Key and store it in a secret

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: your-app-pem
spec:
  refreshInterval: 5m0s
  # Assuming you already have your Secret Store configured
  # If not refer to ESO docs
  secretStoreRef:
    kind: ClusterSecretStore
    name: your-secret-store
  target:
    name: your-app-pem
  data:
    - secretKey: private_key_pem
      remoteRef:
        key: /github/your-app-pem
```

3. Set Permissions for the Github App. For this setup, `Pull Requests` and `Contents` at the Repository Level should have `Read` permissions
4. Install the App on your repository/org of choice and retrieve the **Installation ID** (usually sitting in the URL)
5. Setup the remaining manifests

```yaml
apiVersion: generators.external-secrets.io/v1alpha1
kind: GithubAccessToken
metadata:
  name: your-app-auth-token
spec:
  appID: "your-app-id"
  installID: "your-installation-id"
  auth:
    privateKey:
      secretRef:
        name: your-app-pem
        key: private_key_pem
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: github-token
spec:
  # Expiration time of a token is 60m
  # Any value below 60 is valid here
  refreshInterval: 30m
  target:
    name: github-token
    creationPolicy: Owner
    deletionPolicy: "Delete"
  dataFrom:
    - sourceRef:
        generatorRef:
          apiVersion: generators.external-secrets.io/v1alpha1
          kind: GithubAccessToken
          name: your-app-auth-token
```

The `GithubAccessToken` generator mints a short-lived GitHub App token, and the ExternalSecret refreshes it into a Kubernetes secret every 30 minutes. No need for PAT's here

---

## Step 2 - Setup the Collector

> [!IMPORTANT]
> If you are using the OpenTelemetry Operator, make sure the default collector image is overridden to use the contrib distribution. The GitHub receiver is not part of the core build.
>
> ```yaml
> # opentelemetry-operator Helm values
> values:
>   manager:
>     collectorImage:
>       repository: ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib
>       tag: 0.159.0@sha256:4f4276c07cee9055f2ab630a86330243f85e208c388ee697bea2a44dab896c3f
> ```

Now deploy the collector. A few things worth noting in the config:

- `collection_interval: 300s` — polling every 5 minutes keeps you well within GitHub's rate limits
- `search_query` — scopes the scraper to a specific repo; remove it to track the whole org

```yaml
apiVersion: opentelemetry.io/v1beta1
kind: OpenTelemetryCollector
metadata:
  name: otel-github
spec:
  managementState: managed
  upgradeStrategy: automatic
  mode: deployment
  serviceAccount: otel-github-collector
  ports:
    # Open a port for Prometheus Scraping
    - name: prometheus
      port: 9464
  volumes:
    - name: github-token
      secret:
        secretName: github-token
  volumeMounts:
    - name: github-token
      mountPath: /var/run/secrets/github
      readOnly: true
  config:
    extensions:
      bearertokenauth/github:
        filename: /var/run/secrets/github/token
    receivers:
      github:
        initial_delay: 1s
        # watch out for github rate limit, 300s is a good value here
        collection_interval: 300s
        scrapers:
          scraper:
            timeout: 60s
            github_org: yourorg
            search_query: "repo:yourorg/yourrepo"
            auth:
              authenticator: bearertokenauth/github
            metrics:
              # Metrics I didn't want to track
              # Please adapt to your use case
              vcs.change.time_to_approval:
                enabled: false # time from open to first approval — not tracked
              vcs.ref.lines_delta:
                enabled: false # lines added/removed per branch — not tracked
              vcs.ref.revisions_delta:
                enabled: false # commits ahead/behind base — not tracked
              vcs.repository.count:
                enabled: false # total repo count — not tracked
    processors:
      batch: {}
      memory_limiter:
        check_interval: 5s
        limit_percentage: 80
        spike_limit_percentage: 25
    exporters:
      prometheus:
        endpoint: 0.0.0.0:9464
    service:
      extensions: [bearertokenauth/github]
      pipelines:
        metrics:
          receivers: [github]
          processors: [memory_limiter, batch]
          exporters: [prometheus]
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: otel-github-collector
spec:
  namespaceSelector:
    matchNames:
      - monitoring
  selector:
    matchLabels:
      app.kubernetes.io/name: otel-github-collector
  endpoints:
    - port: prometheus
      path: /metrics
```

The [GitHub receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/receiver/githubreceiver) polls the GitHub API on the configured interval, converts the response into OpenTelemetry metrics, and serves them via the Prometheus exporter for Prometheus to scrape.

GitHub App tokens are short-lived (60 minutes). The *naive fix* is to restart the pod when the secret rotates.

The **actual fix**: mount the secret as a file and point the auth extension at it. Kubernetes syncs mounted secrets automatically, so when ESO rotates the token, the file updates on disk and the collector reads the fresh token on the next collection cycle. **No restart needed.**

```shell
2026-08-22T09:49:55.768Z    info    bearertokenauthextension@v0.159.0/bearertokenauth.go:92    refresh token    {"resource": {"service.instance.id": "335a0377-c84c-440b-a80b-72af313f2f84", "service.name": "otelcol-contrib", "service.version": "0.159.0"}, "otelcol.component.id": "bearertokenauth/github", "otelcol.component.kind": "extension", "filename": "/var/run/secrets/github/token"}

```

---

## Step 3 - Plug-in the Dashboard

My good friend Claude Code came up with a decent visualization dashboard for this:

{{< figure src="dashboard.png" alt="Grafana dashboard showing open PRs, active branches, oldest PR age, and average time to merge" class="post-img" >}}

`Open PR's` turns yellow at 5 and red at 15. The `Oldest open PR` panel and the age columns in both tables share one scale:

- **Green**: under 7 days
- **Yellow**: 7–13 days
- **Orange**: 14–29 days
- **Red**: 30+ days

`Active Branches` and `Avg Time to Merge` stay neutral. They're informational, and there's no target to enforce on either.

At a glance, you know what's open, how long it's been sitting, and what to deal with first.

## Step 4 - Integrate AlertManager

If you want to take this one step further, just set up some rules to get notified. This way you can keep up with your branches before they rot.

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: otel-github-collector
  labels:
    prometheus: kube-prometheus
    role: alert-rules
spec:
  groups:
    - name: github.rules
      rules:
        - alert: GitHubStalePRWarning
          expr: max by (vcs_ref_head_name) (vcs_change_duration_seconds{job="otel-github-collector", vcs_change_state="open"}) > 7 * 86400
          for: 1h
          labels:
            severity: warning
          annotations:
            summary: "PR {{ $labels.vcs_ref_head_name }} has been open for {{ $value | humanizeDuration }}"
        - alert: GitHubStalePRCritical
          expr: max by (vcs_ref_head_name) (vcs_change_duration_seconds{job="otel-github-collector", vcs_change_state="open"}) > 14 * 86400
          for: 1h
          labels:
            severity: critical
          annotations:
            summary: "PR {{ $labels.vcs_ref_head_name }} has been open for {{ $value | humanizeDuration }}"
```

## Useful Resources

- [ESO GithubAccessToken generator](https://external-secrets.io/latest/api/generator/github/)
- [OpenTelemetry GitHub receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/receiver/githubreceiver)
- [Dashboard Gist](https://gist.github.com/Jdavid77/9a879a5994e3294d78c48375c7e12707)
