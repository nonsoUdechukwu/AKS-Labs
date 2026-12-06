import importlib.util
import pathlib
import unittest
from unittest.mock import patch

path = pathlib.Path(__file__).parents[1] / "scripts" / "verify.py"
spec = importlib.util.spec_from_file_location("verify", path)
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


class VerifyTests(unittest.TestCase):
    gateway = '{"metadata":{"generation":1},"status":{"conditions":[{"type":"Programmed","status":"True","observedGeneration":1}],"addresses":[{"value":"192.0.2.1"}]}}'
    route = '{"metadata":{"generation":1},"status":{"parents":[{"parentRef":{"name":"lab"},"conditions":[{"type":"Accepted","status":"True","observedGeneration":1},{"type":"ResolvedRefs","status":"True","observedGeneration":1}]}]}}'
    dns = ";; flags: qr aa; QUERY: 1\napp.example.com. 300 IN A 192.0.2.1\n"

    def test_gateway_requires_current_programmed_condition_and_ipv4(self):
        gateway = {"metadata": {"generation": 2}, "status": {
            "conditions": [{"type": "Programmed", "status": "True", "observedGeneration": 1}],
            "addresses": [{"type": "IPAddress", "value": "192.0.2.1"}]}}
        with self.assertRaises(ValueError):
            verify.gateway_ip(gateway)
        gateway["status"]["conditions"][0]["observedGeneration"] = 2
        self.assertEqual(verify.gateway_ip(gateway), "192.0.2.1")

    def test_route_requires_both_conditions_for_lab_parent(self):
        conditions = [{"type": name, "status": "True", "observedGeneration": 3}
                      for name in ("Accepted", "ResolvedRefs")]
        route = {"metadata": {"generation": 3}, "status": {"parents": [
            {"parentRef": {"name": "other"}, "conditions": conditions}]}}
        self.assertFalse(verify.route_ready(route))
        route["status"]["parents"][0]["parentRef"]["name"] = "lab"
        self.assertTrue(verify.route_ready(route))
        conditions[1]["observedGeneration"] = 2
        self.assertFalse(verify.route_ready(route))

    def test_dns_ignores_non_a_answers(self):
        output = ";; flags: qr aa; QUERY: 1\napp.example.com. 300 IN A 192.0.2.1\napp.example.com. 300 IN TXT \"owner\"\n"
        self.assertEqual(verify.authoritative_ipv4(output), {"192.0.2.1"})
        with self.assertRaisesRegex(ValueError, "authoritative"):
            verify.authoritative_ipv4(output.replace("qr aa", "qr ra"))

    @patch.object(verify, "served_fingerprint", return_value="wrong")
    @patch.object(verify, "pem_fingerprint", return_value="expected")
    @patch.object(verify, "command")
    def test_mismatched_certificate_fails_before_https(self, command, pem, served):
        command.side_effect = [
            self.gateway, self.route, self.dns,
        ]
        with self.assertRaisesRegex(ValueError, "differs from expected"):
            verify.verify("app.example.com", "ns.example.com", "cert.pem")
        self.assertEqual(command.call_count, 3)

    @patch.object(verify, "served_fingerprint", return_value="expected")
    @patch.object(verify, "pem_fingerprint", return_value="expected")
    @patch.object(verify, "command")
    def test_https_requires_status_200(self, command, pem, served):
        command.side_effect = [self.gateway, self.route, self.dns, "redirect\n302"]
        with self.assertRaisesRegex(ValueError, "expected 200"):
            verify.verify("app.example.com", "ns.example.com", "cert.pem")
        command.side_effect = [self.gateway, self.route, self.dns, "echo-123\n200"]
        self.assertEqual(verify.verify("app.example.com", "ns.example.com", "cert.pem"),
                         ("192.0.2.1", "expected", "echo-123"))


if __name__ == "__main__":
    unittest.main()
