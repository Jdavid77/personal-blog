+++
date = '2026-08-22T23:34:01+01:00'
draft = false
title = 'Tailscale: Your Real Domain, From Anywhere'
showTableOfContents = true
tags = ["tailscale", "kubernetes", "networking", "dns"]
showHero = true
heroStyle = "background"
layoutBackgroundHeaderSpace = false
+++

If you are like me — someone who loves Tailscale but refuses to accept `bat-triceratops.ts.net` as a legitimate way to access my own Kubernetes services — this might be the solution for you. No MagicDNS hacks, no per-service Tailscale nodes. Just your real domain, working identically as if you were on your LAN.

---

## Prerequisites

- **Flux CD** - GitOps operator (adapt to Argo if needed, or use plain manifests)
- **Cilium** - CNI with L2 announcement support (MetalLB works too)
- **Envoy Gateway** - Kubernetes Gateway API implementation (any other implementation works too)
- **ExternalDNS** - watches HTTPRoutes, writes DNS records automatically
- **PiHole** - local DNS server (any ExternalDNS compatible resolver works)
- **Cert-manager** - issues SSL certificates (you need a domain for this)
- **Tailscale Operator** - manages the subnet router Connector in-cluster

---

## Why no MagicDNS?

Tailscale's MagicDNS assigns hostnames to Tailscale nodes - machines running the Tailscale agent. It doesn't integrate with your internal DNS server or know about records ExternalDNS wrote into PiHole. You'd end up maintaining two sets of names: Tailscale's for remote access, yours for local.

The setup below has no such split. The same hostname that works on your LAN works over Tailscale, resolved by the same PiHole instance, pointing at the same gateway.

---

## Step 1 - Enable Cilium L2 announcements

L2 Announcements makes LoadBalancer Services reachable on the local network by responding to ARP requests for their IPs. Without it, Cilium's IPAM can assign a Service an IP from the LB pool, but nothing on the LAN will know where to send packets destined for that address.

Enable it at install time:

```bash
helm install cilium oci://quay.io/cilium/charts/cilium --version 1.20.0 \
  --namespace kube-system \
  --set l2announcements.enabled=true \
  --set kubeProxyReplacement=true \
  --set k8sServiceHost=${API_SERVER_IP} \
  --set k8sServicePort=${API_SERVER_PORT}
```

Then define an IP pool for Cilium to allocate from, and an announcement policy that controls which Services are eligible:

```yaml
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: lb-pool
spec:
  blocks:
    # adapt it to your network
    - cidr: "192.168.1.240/29" # .240 – .247
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: l2-policy
spec:
  loadBalancerIPs: true
  externalIPs: true
  # Only announce Services that explicitly opt in via this label.
  # Without a selector, every LoadBalancer Service gets announced.
  serviceSelector:
    matchLabels:
      cilium.l2.announce: "true"
```

---

## Step 2 - Deploy ExternalDNS

ExternalDNS watches your cluster for Services and Gateway `HTTPRoutes`, then creates the corresponding DNS records in PiHole. Every time you add an `HTTPRoute`, the DNS entry appears automatically.

Make sure PiHole is already running on your network before applying this.

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: external-dns
  namespace: flux-system
spec:
  interval: 1h
  url: https://kubernetes-sigs.github.io/external-dns/
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: external-dns-pihole
  namespace: network
spec:
  interval: 30m
  chart:
    spec:
      chart: external-dns
      version: "1.20.0"
      sourceRef:
        kind: HelmRepository
        name: external-dns
        namespace: flux-system
      interval: 12h
  values:
    provider:
      name: pihole

    env:
      - name: &name EXTERNAL_DNS_PIHOLE_PASSWORD
        valueFrom:
          secretKeyRef:
            # Make sure to create a secret containing the
            # server's admin dashboard password
            name: external-dns-pihole
            key: *name
      - name: EXTERNAL_DNS_PIHOLE_API_VERSION
        value: "6"
      # Skip TLS verification if PiHole is on plain HTTP internally
      - name: EXTERNAL_DNS_PIHOLE_TLS_SKIP_VERIFY
        value: "true"

    extraArgs:
      - --pihole-server=http://your-pihole-ip

    # Watch both Services and Gateway HTTPRoutes for hostnames
    sources:
      - service
      - gateway-httproute

    domainFilters: ["your-domain.com"]
    registry: noop
    # sync will delete records that no longer have a corresponding resource
    policy: sync
```

For other DNS providers (CoreDNS, AdGuard, Cloudflare, etc.) refer to the [ExternalDNS provider list](https://kubernetes-sigs.github.io/external-dns/).

---

## Step 3 - Deploy the Gateway

The `Gateway` is the single entry point for all internal traffic. Three controllers interact with it via annotations:

- Cilium LB-IPAM reads `io.cilium/lb-ipam-ips` to pin the assigned IP
- Cilium L2 reads the `cilium.l2.announce` label to know it should ARP-announce that IP
- ExternalDNS reads both `external-dns` annotations to register the hostname in PiHole

The `tls` section references a wildcard certificate Secret for `*.your-domain.com`, issued by cert-manager via DNS-01 challenge. Because the cert comes from Let's Encrypt, remote devices trust it without any CA distribution. If you haven't set this up yet, refer to the [cert-manager DNS-01 docs](https://cert-manager.io/docs/configuration/acme/dns01/) before proceeding.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: internal-gateway
  namespace: network
  annotations:
    # Every time you create an HTTPRoute for an application, ExternalDNS
    # will create a corresponding CNAME record that resolves to the A record
    # created by the hostname annotation below
    external-dns.alpha.kubernetes.io/target: internal.your-domain.com
spec:
  gatewayClassName: envoy
  infrastructure:
    annotations:
      # Pin the LB IP; remove this to let Cilium pick from the pool
      io.cilium/lb-ipam-ips: 192.168.1.245
      # By default the Gateway will create a Service of Type LoadBalancer
      # By adding this annotation
      # ExternalDNS creates: internal.your-domain.com A 192.168.1.245
      external-dns.alpha.kubernetes.io/hostname: internal.your-domain.com
    labels:
      # Opts this Service into CiliumL2AnnouncementPolicy
      cilium.l2.announce: "true"
  listeners:
    - name: web
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Same
    - name: websecure
      protocol: HTTPS
      port: 443
      allowedRoutes:
        namespaces:
          from: All
      tls:
        certificateRefs:
          - kind: Secret
            # Wildcard cert for *.your-domain.com - covers all services
            # without needing a separate certificate per HTTPRoute
            name: your-domain-com-tls
```

Verify the `Gateway` came up with the correct IP and that PiHole has the A record:

```shell
$ kubectl get svc internal-gateway -n network
NAME               TYPE           CLUSTER-IP      EXTERNAL-IP     PORT(S)                      AGE
internal-gateway   LoadBalancer   10.100.107.40   192.168.1.245   80:30731/TCP,443:31444/TCP   156d

$ kubectl get gateway internal-gateway -n network
NAME               CLASS   ADDRESS         PROGRAMMED   AGE
internal-gateway   envoy   192.168.1.245   True         156d

$ dig internal.your-domain.com +short
192.168.1.245
```

---

## Step 4 - Deploy the Tailscale subnet router

Install the Tailscale Operator (out of scope for this post) into your cluster. Once running, create a `Connector` that advertises two IPs to your tailnet: the Gateway IP and your PiHole IP. Both need to be reachable remotely — the first for traffic, the second for DNS.

```yaml
apiVersion: tailscale.com/v1alpha1
kind: Connector
metadata:
  name: home-network
spec:
  hostname: home-network
  subnetRouter:
    advertiseRoutes:
      # Gateway IP - all internal services are reachable through this
      - 192.168.1.245/32
      # PiHole - must be reachable so Tailscale can use it as a DNS server
      - your-pihole-ip/32
```

The `/32` masks are intentional — you're advertising individual host IPs, not your entire home subnet.

After applying, go to the Tailscale admin console → Machines, find `home-network`, and approve the advertised routes. Tailscale requires explicit approval the first time.

Verify the routes are active from any device on your tailnet:

```shell
$ sudo tailscale ping 192.168.1.245
pong from home-network (100.x.x.x) via ...

$ sudo tailscale ping pihole-ip
pong from home-network (100.x.x.x) via ...
```

---

## Step 5 - Override DNS in Tailscale

PiHole is now reachable over the tailnet, but remote devices won't use it for DNS unless you tell Tailscale to send queries there.

In the Tailscale admin console, navigate to **DNS**:

1. Under **Nameservers**, click **Add nameserver → Custom**
2. Enter your PiHole IP
3. Enable **Override local DNS**

The override toggle is the part people miss. Adding the nameserver without overriding means Tailscale appends it to the resolver list, but your device still prefers its local resolver first.

---

By the end of this, you should have:

- A Tailscale subnet router running in your cluster, advertising your gateway IP and PiHole IP to your tailnet
- PiHole set as the DNS server for all your Tailscale devices, with "Override local DNS" enabled
- Every service exposed via an `HTTPRoute` resolving to its real hostname from anywhere

The setup requires no changes to how your services are deployed. ExternalDNS keeps PiHole up to date automatically, so any new service you add is immediately reachable over Tailscale the moment its `HTTPRoute` is created.

## Useful Resources

- [Tailscale Kubernetes Operator](https://tailscale.com/docs/kubernetes-operator)
- [ExternalDNS PiHole tutorial](https://github.com/kubernetes-sigs/external-dns/blob/master/docs/tutorials/pihole.md)
- [Cilium L2 Announcements](https://docs.cilium.io/en/latest/network/l2-announcements/)
