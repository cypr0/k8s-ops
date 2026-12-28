---
machine:
  certSANs:
    - 127.0.0.1
    - {{ .Data.vip }}
    - k8s.{{ .Data.clusterDomain }}
---
apiVersion: v1alpha1
kind: KubeNetworkConfig
podSubnets:
  - 10.42.0.0/16
serviceSubnets:
  - 10.43.0.0/16
