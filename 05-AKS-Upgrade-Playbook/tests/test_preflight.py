import os
import pathlib
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).parents[1]


class UpgradePlaybookTests(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory()
        self.bin_dir = pathlib.Path(self.tempdir.name)
        self.az_log = self.bin_dir / "az.log"
        self.install_stub("az", AZ_STUB)
        self.install_stub("kubectl", KUBECTL_STUB)
        self.install_stub("sleep", "#!/bin/sh\nexit 0\n")
        self.env = os.environ.copy()
        self.env.update({
            "PATH": f"{self.bin_dir}:{os.environ['PATH']}",
            "AZ_LOG": str(self.az_log),
            "AKS_CHANNEL": "stable",
            "KUBECTL_PDB": "",
            "AZ_SYSTEM_SURGE": "33%",
            "AZ_VM_SIZE": "Standard_D4ds_v5",
            "AZ_FAIL_UPGRADES": "",
            "AZ_EMPTY_UPGRADES": "",
            "AZ_FAIL_NODEPOOLS": "",
            "AZ_FAIL_STAGED_POOL_QUERY": "",
            "AZ_FAIL_VERSIONS": "",
            "AZ_FAIL_USAGE": "",
            "KUBECTL_FAIL_METRICS": "",
            "KUBECTL_FAIL_MATCH": "",
            "KUBECTL_WEBHOOK": "",
        })

    def tearDown(self):
        self.tempdir.cleanup()

    def install_stub(self, name, content):
        path = self.bin_dir / name
        path.write_text(content)
        path.chmod(0o755)

    def run_script(self, script, *args):
        return subprocess.run(
            [str(ROOT / "scripts" / script), *args],
            check=False,
            capture_output=True,
            text=True,
            env=self.env,
        )

    def logged_az_calls(self):
        return self.az_log.read_text().splitlines() if self.az_log.exists() else []

    def test_preflight_normalizes_available_patch_versions_to_minors(self):
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("target 1.34.2", result.stdout)
        self.assertNotIn("outside the AKS support window", result.stdout)

    def test_preflight_fails_when_a_pdb_blocks_eviction(self):
        self.env["KUBECTL_PDB"] = "shop\tstrict\t0\t1\n"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("PDB shop/strict (expectedPods=1) allows 0 disruptions", result.stdout)

    def test_preflight_does_not_hide_unavailable_metrics(self):
        self.env["KUBECTL_FAIL_METRICS"] = "1"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("deprecated API status is unknown", result.stdout)

    def test_preflight_does_not_treat_upgrade_query_failure_as_latest(self):
        self.env["AZ_FAIL_UPGRADES"] = "1"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("allowed upgrade paths are unknown", result.stdout)

    def test_preflight_does_not_suggest_current_version_for_empty_upgrades(self):
        self.env["AZ_EMPTY_UPGRADES"] = "1"
        result = self.run_script("preflight.sh", "-g", "rg", "-n", "cluster")
        self.assertEqual(result.returncode, 2)
        self.assertIn("returned no eligible versions", result.stdout)
        self.assertNotIn("Suggested next step", result.stdout)

    def test_preflight_does_not_hide_unavailable_version_list(self):
        self.env["AZ_FAIL_VERSIONS"] = "1"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("support status is unknown", result.stdout)

    def test_preflight_does_not_treat_node_pool_query_failure_as_empty(self):
        self.env["AZ_FAIL_NODEPOOLS"] = "1"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("node-pool readiness is unknown", result.stdout)

    def test_default_max_surge_is_one_node(self):
        self.env["AZ_SYSTEM_SURGE"] = "-"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("pool=system", result.stdout)
        self.assertIn("maxSurge=default maxUnavailable=0 -> surge nodes=1", result.stdout)

    def test_unknown_vm_size_is_not_counted_as_a_complete_quota_check(self):
        self.env["AZ_VM_SIZE"] = "CustomVmSku"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("could not infer vCPU count", result.stdout)
        self.assertIn("quota check does not validate VM-family quota", result.stdout)

    def test_preflight_does_not_hide_unavailable_quota_data(self):
        self.env["AZ_FAIL_USAGE"] = "1"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("regional vCPU quota is unknown", result.stdout)

    def test_preflight_does_not_report_clean_when_kubernetes_reads_fail(self):
        failures = [
            ("get pdb", "drain readiness is unknown"),
            ("get pods -A -o jsonpath", "workload resilience is unknown"),
            ("get deploy,statefulset", "replica readiness is unknown"),
            ("field-selector=status.phase=Pending", "scheduling readiness is unknown"),
            ("get validatingwebhookconfiguration", "webhook readiness is unknown"),
            ("get nodes -l", "quarantine status is unknown"),
            ("get nodes --no-headers", "node readiness is unknown"),
        ]
        for match, message in failures:
            with self.subTest(match=match):
                self.env["KUBECTL_FAIL_MATCH"] = match
                self.env["KUBECTL_WEBHOOK"] = "1"
                result = self.run_script(
                    "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
                )
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(message, result.stdout)
        self.env["KUBECTL_FAIL_MATCH"] = ""
        self.env["KUBECTL_WEBHOOK"] = ""

    def test_preflight_does_not_hide_unavailable_webhook_endpoints(self):
        self.env["KUBECTL_FAIL_MATCH"] = "get endpointslices"
        self.env["KUBECTL_WEBHOOK"] = "1"
        result = self.run_script(
            "preflight.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("could not list ready endpoints", result.stdout)

    def test_staged_upgrade_refuses_an_enabled_cluster_auto_upgrade_channel(self):
        result = self.run_script(
            "upgrade.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2", "--yes"
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("auto-upgrade channel 'stable' is enabled", result.stdout)
        self.assertFalse(any("aks upgrade " in call for call in self.logged_az_calls()))

    def test_staged_upgrade_runs_only_when_cluster_channel_is_none(self):
        self.env["AKS_CHANNEL"] = "none"
        result = self.run_script(
            "upgrade.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2", "--yes"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(
            any("aks upgrade " in call and "--control-plane-only" in call
                for call in self.logged_az_calls())
        )

    def test_staged_upgrade_stops_if_either_pool_list_fails(self):
        self.env["AKS_CHANNEL"] = "none"
        for mode, label in [("system", "system"), ("non-system", "non-system")]:
            with self.subTest(mode=mode):
                self.az_log.unlink(missing_ok=True)
                self.env["AZ_FAIL_STAGED_POOL_QUERY"] = mode
                result = self.run_script(
                    "upgrade.sh", "-g", "rg", "-n", "cluster", "-t", "1.34.2", "--yes"
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Failed to list {label} pools", result.stderr)
                self.assertIn("control plane may already be upgraded", result.stderr)
                self.assertNotIn("Done", result.stdout)
                self.assertFalse(any("aks nodepool upgrade " in call
                                     for call in self.logged_az_calls()))


AZ_STUB = """#!/usr/bin/env python3
import os
import sys

args = sys.argv[1:]
with open(os.environ["AZ_LOG"], "a") as log:
    log.write(" ".join(args) + chr(10))

query = args[args.index("--query") + 1] if "--query" in args else ""
if args[:2] == ["aks", "show"] and query.startswith("autoUpgradeProfile.upgradeChannel"):
    print(os.environ["AKS_CHANNEL"])
elif args[:2] == ["aks", "show"]:
    print(chr(9).join([
        "1.33.1", "Succeeded", "Standard", "-",
        os.environ["AKS_CHANNEL"], "NodeImage", "westeurope",
    ]))
elif args[:2] == ["aks", "get-versions"]:
    if os.environ.get("AZ_FAIL_VERSIONS"):
        sys.exit(1)
    print("1.33.8")
    print("1.34.2")
    print("1.35.0")
elif args[:2] == ["aks", "get-upgrades"]:
    if os.environ.get("AZ_FAIL_UPGRADES"):
        sys.exit(1)
    if os.environ.get("AZ_EMPTY_UPGRADES"):
        sys.exit(0)
    print("1.34.2")
elif args[:2] == ["aks", "nodepool"] and args[2] == "list":
    if os.environ.get("AZ_FAIL_NODEPOOLS"):
        sys.exit(1)
    if "currentOrchestratorVersion" in query and "name, current" in query:
        print(chr(9).join([
            "system", "1.33.1", "Succeeded", "3",
            os.environ["AZ_VM_SIZE"], os.environ["AZ_SYSTEM_SURGE"], "-", "Cordon",
        ]))
        print(chr(9).join([
            "apps", "1.33.1", "Succeeded", "3",
            "Standard_D4ds_v5", "50%", "-", "Cordon",
        ]))
    elif "mode=='System'" in query:
        if os.environ.get("AZ_FAIL_STAGED_POOL_QUERY") == "system":
            sys.exit(1)
        print("system")
    elif "mode!='System'" in query:
        if os.environ.get("AZ_FAIL_STAGED_POOL_QUERY") == "non-system":
            sys.exit(1)
        print("apps")
elif args[:2] == ["aks", "nodepool"] and args[2] == "show":
    print("Succeeded")
elif args[:2] == ["vm", "list-usage"]:
    if os.environ.get("AZ_FAIL_USAGE"):
        sys.exit(1)
    print(chr(9).join(["0", "100"]))
"""


KUBECTL_STUB = """#!/usr/bin/env python3
import os
import sys

args = sys.argv[1:]
joined = " ".join(args)
if os.environ.get("KUBECTL_FAIL_MATCH") and os.environ["KUBECTL_FAIL_MATCH"] in joined:
    sys.exit(1)
if args[:2] == ["config", "current-context"]:
    print("cluster")
elif args[:3] == ["get", "--raw", "/metrics"]:
    if os.environ.get("KUBECTL_FAIL_METRICS"):
        sys.exit(1)
elif args[:2] == ["get", "pdb"]:
    print(os.environ.get("KUBECTL_PDB", ""), end="")
elif args[:2] == ["get", "validatingwebhookconfiguration"]:
    if os.environ.get("KUBECTL_WEBHOOK"):
        print("dead.example.com Fail shop svc")
elif "kubeletVersion" in " ".join(args):
    print("v1.34.2")
elif args == ["get", "nodes", "--no-headers"]:
    print("aks-system Ready")
"""


if __name__ == "__main__":
    unittest.main()
