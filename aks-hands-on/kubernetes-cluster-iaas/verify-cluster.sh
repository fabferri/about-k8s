#!/usr/bin/env bash
# Verify Kubernetes lab health from the control-plane node using admin.conf.
# Requires EXPECTED_NODES (total nodes, including the control plane), kubectl,
# Python 3, and Helm; CNI_PLUGIN selects cilium (default) or flannel.
# Check API readiness, exact numbered node membership, matching kubelet versions,
# containerd usage, pod scheduling eligibility, and CNI/system component health.
# Deploy a temporary test DaemonSet and Service to verify pods run on every node,
# cluster DNS, Service access, and pod-to-pod HTTP connectivity across nodes.
# Request test namespace deletion on exit; print KUBE_COMMAND_OK only after all
# checks pass. This script creates temporary workloads and requires cluster-admin
# access through /etc/kubernetes/admin.conf.

set -euo pipefail
export HOME="${HOME:-/root}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
: "${EXPECTED_NODES:?Expected node count is required}"
CNI_PLUGIN=${CNI_PLUGIN:-cilium}
case "$CNI_PLUGIN" in
    flannel|cilium) ;;
    *) echo "Unsupported CNI plugin: $CNI_PLUGIN" >&2; exit 1 ;;
esac
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl get --raw='/readyz' >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=600s
kubectl get nodes -o json | EXPECTED_NODES="$EXPECTED_NODES" python3 -c '
import json, os, sys
nodes = json.load(sys.stdin)["items"]
expected = {"kube-cp"} | {f"kube-worker-{i}" for i in range(1, int(os.environ["EXPECTED_NODES"]))}
assert {n["metadata"]["name"] for n in nodes} == expected, "Unexpected node membership"
assert len({n["status"]["nodeInfo"]["kubeletVersion"] for n in nodes}) == 1, "Version skew"
for node in nodes:
    assert node["status"]["nodeInfo"]["containerRuntimeVersion"].startswith("containerd://")
    assert any(c["type"] == "Ready" and c["status"] == "True" for c in node["status"]["conditions"])
    assert not node["spec"].get("unschedulable", False)
    assert not any(t["effect"] in ("NoSchedule", "NoExecute") for t in node["spec"].get("taints", []))
'
case "$CNI_PLUGIN" in
    flannel)
        kubectl -n kube-flannel rollout status daemonset/kube-flannel-ds --timeout=300s
        ;;
    cilium)
        kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
        kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
        cilium status --wait --wait-duration 5m --interactive=false
        ;;
esac
kubectl -n kube-system rollout status daemonset/kube-proxy --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl get pods --all-namespaces -o json | python3 -c '
import json, sys
pods = [p for p in json.load(sys.stdin)["items"]
        if p["metadata"]["namespace"] in ("kube-system", "kube-flannel")]
assert pods, "No Kubernetes system pods found"
required = {"kube-apiserver", "kube-controller-manager", "kube-scheduler", "etcd"}
components = {p["metadata"].get("labels", {}).get("component") for p in pods}
assert required <= components, f"Missing control-plane components: {required - components}"
for pod in pods:
    name = pod["metadata"]["name"]
    assert not pod["metadata"].get("deletionTimestamp"), f"Terminating system pod: {name}"
    if pod["status"]["phase"] == "Succeeded":
        continue
    assert pod["status"]["phase"] == "Running", f"Unhealthy system pod: {name}"
    assert any(c["type"] == "Ready" and c["status"] == "True"
               for c in pod["status"].get("conditions", [])), f"System pod not Ready: {name}"
'
helm version --short
helm list --all-namespaces --output json >/dev/null
namespace="kube-verify-$(date +%s)"
kubectl create namespace "$namespace" >/dev/null
cleanup() { kubectl delete namespace "$namespace" --wait=false >/dev/null; }
trap cleanup EXIT
kubectl -n "$namespace" apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: network-check
spec:
  selector:
    matchLabels:
      app: network-check
  template:
    metadata:
      labels:
        app: network-check
    spec:
      containers:
      - name: check
        image: busybox:1.37
        command: ["sh", "-ec", "mkdir -p /www; hostname > /www/index.html; exec httpd -f -p 8080 -h /www"]
        readinessProbe:
          httpGet:
            port: 8080
        resources:
          requests:
            cpu: 10m
            memory: 16Mi
          limits:
            cpu: 100m
            memory: 64Mi
---
apiVersion: v1
kind: Service
metadata:
  name: network-check
spec:
  selector:
    app: network-check
  ports:
  - port: 80
    targetPort: 8080
EOF
kubectl -n "$namespace" rollout status daemonset/network-check --timeout=300s
pods=$(kubectl -n "$namespace" get pods -l app=network-check -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}')
ips=$(kubectl -n "$namespace" get pods -l app=network-check -o jsonpath='{range .items[*]}{.status.podIP}{" "}{end}')
[[ $(wc -w <<<"$pods") -eq $EXPECTED_NODES ]]
for pod in $pods; do
    kubectl -n "$namespace" exec "$pod" -- nslookup kubernetes.default.svc.cluster.local >/dev/null
    kubectl -n "$namespace" exec "$pod" -- wget -T 10 -qO- "http://network-check.$namespace.svc.cluster.local" >/dev/null
    for ip in $ips; do
        kubectl -n "$namespace" exec "$pod" -- wget -T 10 -qO- "http://$ip:8080" >/dev/null
    done
done
kubectl get nodes -o wide
echo "All nodes, system pods, selected CNI, Helm, control-plane scheduling, DNS, Services and cross-node Pod traffic verified."
echo KUBE_COMMAND_OK
