---
# Talos sets this taint itself; it is written out because it must not get lost.
# Until 2026-08 this taint was missing: control-plane nodes (8Gi allocatable
# each) were running
# arbitrary app workloads alongside kube-apiserver/etcd/scheduler with no
# taint to keep them apart. kube-apiserver alone uses 2-4Gi RSS per CP node
# (75d of accumulated CRD/webhook/watch-cache growth); combined with
# workload memory *limits* overcommitted to 137-160% of allocatable, this
# caused recurring cgroup-level OOM kills and node-wide reclaim stalls that
# cascaded into probe timeouts across every namespace (2026-08-15 incident —
# see barman-cloud/CNPG symptom that started the investigation). falco
# and alloy already exclude themselves from
# control-plane via nodeAffinity for the same reason (see
# kubernetes/apps/security/falco/app/helmrelease-falco.yaml); this is the
# cluster-wide version of that same fix via the standard
# node-role.kubernetes.io/control-plane:NoSchedule taint. Talos only applies
# this taint at boot, so it takes a rolling reboot of the 3 control-plane
# nodes to actually take effect on already-running nodes.
apiVersion: v1alpha1
kind: KubeNodeConfig
taints:
  node-role.kubernetes.io/control-plane: NoSchedule
---
# Cilium is the CNI, CoreDNS comes from Flux (kubernetes/apps/kube-system).
# Without these two documents Talos deploys Flannel and its own CoreDNS.
apiVersion: v1alpha1
kind: KubeFlannelCNIConfig
$patch: delete
---
apiVersion: v1alpha1
kind: KubeCoreDNSConfig
enabled: false
---
apiVersion: v1alpha1
kind: EtcdMemberConfig
extraArgs:
  listen-metrics-urls: http://0.0.0.0:2381
advertisedSubnets:
  - 192.168.10.0/24
---
apiVersion: v1alpha1
kind: KubeAdmissionControlConfig
name: PodSecurity
# PodSecurity: enforce stays "privileged" (no blocking) — Kyverno owns
# actual pod-security enforcement. audit/warn run at "restricted" for
# free, non-blocking visibility (audit log + kubectl warnings) until
# Kyverno policies are proven out. See kubernetes/apps/security/kyverno.
configuration:
  apiVersion: pod-security.admission.config.k8s.io/v1alpha1
  kind: PodSecurityConfiguration
  defaults:
    enforce: privileged
    enforce-version: latest
    audit: restricted
    audit-version: latest
    warn: restricted
    warn-version: latest
  exemptions:
    usernames: []
    runtimeClasses: []
    # kube-system is added by Talos automatically — listing it here
    # too causes a duplicate entry in the rendered config.
    namespaces:
      - falco
      - monitoring
      - logging
---
apiVersion: v1alpha1
kind: KubeAPIServerConfig
extraArgs:
  # https://kubernetes.io/docs/tasks/extend-kubernetes/configure-aggregation-layer/
  enable-aggregator-routing: true
# Requests only, no limits — same reasoning as the cilium-agent resources
# block (kubernetes/apps/kube-system/cilium/app/helmrelease.yaml): these
# static pods ran completely unaccounted for in kubelet's own bookkeeping
# (confirmed live 2026-08-15: kube-apiserver alone uses 2-4Gi RSS per CP
# node with zero request), which was a real contributor to the CP
# memory-overcommit/OOM-kill incident this session investigated (see
# project memory). A limit here risks throttling/OOM-killing the apiserver
# itself under a load spike — exactly the failure mode being fixed —
# so this only gives the scheduler/kubelet accurate accounting.
resources:
  requests:
    cpu: 250m
    memory: 2Gi
---
# Talos 1.14 rejects `oidc-*` kube-apiserver extraArgs outright ("use
# KubeAuthenticationConfig") — the old --oidc-* flags are now expressed as a
# literal Kubernetes AuthenticationConfiguration document instead.
# CIS 3.1.1: OIDC via Authentik, additive to the existing client-cert
# admin auth (Talos' generated admin kubeconfig keeps working as a
# break-glass fallback — this does not replace or disable it).
# See kubernetes/apps/security/authentik/app/blueprints/08-kubernetes-oidc.yaml
apiVersion: v1alpha1
kind: KubeAuthenticationConfig
configuration:
  apiVersion: apiserver.config.k8s.io/v1
  kind: AuthenticationConfiguration
  # CIS 1.2.1: this document replaces Talos' default AuthenticationConfiguration
  # as a whole, and that default is also where anonymous access is narrowed.
  # Without this block kube-apiserver falls back to its own default (anonymous
  # on for every path): /api answered 403 as system:anonymous and /version 200.
  # These are exactly Talos' default conditions (pkg/machinery/config/types/k8s/
  # authentication.go): only the health endpoints stay reachable without a
  # credential. Talos passes no --anonymous-auth flag alongside this file.
  anonymous:
    enabled: true
    conditions:
      - path: /livez
      - path: /readyz
      - path: /healthz
  jwt:
    - issuer:
        url: https://id.{{ .Data.clusterDomain }}/application/o/kubernetes/
        audiences:
          - kubernetes
      claimMappings:
        username:
          claim: preferred_username
          prefix: "oidc:"
        groups:
          claim: groups
          prefix: "oidc:"
---
apiVersion: v1alpha1
kind: KubeControllerManagerConfig
extraArgs:
  bind-address: 0.0.0.0
resources:
  requests:
    cpu: 100m
    memory: 256Mi
---
apiVersion: v1alpha1
kind: KubeProxyConfig
enabled: false
---
apiVersion: v1alpha1
kind: KubeSchedulerConfig
extraArgs:
  bind-address: 0.0.0.0
resources:
  requests:
    cpu: 100m
    memory: 128Mi
