"""Run local regression tests for the health checks in verify-cluster.sh.

Extract and execute the script's embedded Python validators with synthetic
Kubernetes node and Pod JSON. Cover expected node membership, matching kubelet
versions, node readiness and scheduling taints, required control-plane
components, system Pod health, and streaming large JSON responses.

Uses only the Python standard library and does not connect to Azure or a
Kubernetes cluster. The large-response test starts a local Python subprocess.

Run from the project root:
    python -B -m unittest discover -s tests -p "test_health.py"
"""

import copy
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest
from unittest.mock import patch


SCRIPT = (Path(__file__).resolve().parent.parent / "verify-cluster.sh").read_text()
CHECKS = re.findall(r"python3 -c '\n(.*?)\n'", SCRIPT, re.DOTALL)


class ClusterHealthTests(unittest.TestCase):
    def setUp(self):
        self.nodes = [
            {
                "metadata": {"name": name},
                "spec": {},
                "status": {
                    "nodeInfo": {
                        "kubeletVersion": "v1.36.5",
                        "containerRuntimeVersion": "containerd://2.2.1",
                    },
                    "conditions": [{"type": "Ready", "status": "True"}],
                },
            }
            for name in ("kube-cp", "kube-worker-1", "kube-worker-2", "kube-worker-3")
        ]
        self.pods = [
            {
                "metadata": {
                    "name": f"{component}-kube-cp",
                    "namespace": "kube-system",
                    "labels": {"component": component},
                },
                "status": {
                    "phase": "Running",
                    "conditions": [{"type": "Ready", "status": "True"}],
                },
            }
            for component in ("kube-apiserver", "kube-controller-manager", "kube-scheduler", "etcd")
        ]

    def check_nodes(self, nodes):
        with patch.dict(os.environ, EXPECTED_NODES="4"), patch(
            "sys.stdin", io.StringIO(json.dumps({"items": nodes}))
        ):
            exec(compile(CHECKS[0], "node-health", "exec"), {})

    def check_pods(self, pods):
        with patch("sys.stdin", io.StringIO(json.dumps({"items": pods}))):
            exec(compile(CHECKS[1], "system-pod-health", "exec"), {})

    def test_three_ready_workers(self):
        self.check_nodes(self.nodes)

    def test_missing_worker_and_version_skew_fail(self):
        with self.assertRaisesRegex(AssertionError, "membership"):
            self.check_nodes(self.nodes[:-1])
        nodes = copy.deepcopy(self.nodes)
        nodes[-1]["status"]["nodeInfo"]["kubeletVersion"] = "v1.35.0"
        with self.assertRaisesRegex(AssertionError, "Version skew"):
            self.check_nodes(nodes)

    def test_unready_or_tainted_nodes_fail(self):
        for field, value in (
            ("status", {"nodeInfo": self.nodes[0]["status"]["nodeInfo"], "conditions": []}),
            ("spec", {"taints": [{"effect": "NoSchedule"}]}),
        ):
            with self.subTest(field=field):
                nodes = copy.deepcopy(self.nodes)
                nodes[0][field] = value
                with self.assertRaises(AssertionError):
                    self.check_nodes(nodes)

    def test_healthy_system_pods(self):
        self.check_pods(self.pods)

    def test_large_system_pod_response_streams_without_environment_limits(self):
        pods = copy.deepcopy(self.pods)
        pods[0]["metadata"]["annotations"] = {"large": "x" * 200_000}
        result = subprocess.run(
            [sys.executable, "-c", CHECKS[1]],
            input=json.dumps({"items": pods}),
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_control_plane_component_fails(self):
        with self.assertRaisesRegex(AssertionError, "Missing control-plane"):
            self.check_pods(self.pods[:-1])

    def test_unready_or_failed_system_pod_fails(self):
        for status in (
            {"phase": "Failed"},
            {"phase": "Running", "conditions": [{"type": "Ready", "status": "False"}]},
        ):
            with self.subTest(status=status):
                pods = copy.deepcopy(self.pods)
                pods[0]["status"] = status
                with self.assertRaisesRegex(AssertionError, "(?i)system pod"):
                    self.check_pods(pods)


if __name__ == "__main__":
    unittest.main()
