import importlib.util
import json
import unittest
from pathlib import Path


spec = importlib.util.spec_from_file_location(
    "gpu_worker", Path(__file__).resolve().parents[1] / "app" / "worker.py"
)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class WorkerTests(unittest.TestCase):
    def test_request_duration_validation(self):
        self.assertEqual(worker.parse_request('{"seconds": 1}'), 1)
        self.assertEqual(worker.parse_request('{"seconds": 600}'), 600)
        for value in (0, 601, True, "60", None):
            with self.subTest(value=value), self.assertRaises(ValueError):
                worker.parse_request(json.dumps({"seconds": value}))
        with self.assertRaises(ValueError):
            worker.parse_request("[]")

    def test_completes_only_after_training(self):
        calls = []

        class Receiver:
            def complete_message(self, message):
                calls.append("complete")

        class Renewer:
            def register(self, receiver, message, max_lock_renewal_duration):
                calls.append("renew")

        worker.process_message(Receiver(), '{"seconds": 2}', Renewer(), lambda _: calls.append("train"))
        self.assertEqual(calls, ["renew", "train", "complete"])

    def test_training_failure_does_not_complete_message(self):
        calls = []

        class Receiver:
            def complete_message(self, message):
                calls.append("complete")

        class Renewer:
            def register(self, receiver, message, max_lock_renewal_duration):
                pass

        def fail(_):
            raise RuntimeError("training failed")

        with self.assertRaises(RuntimeError):
            worker.process_message(Receiver(), '{"seconds": 2}', Renewer(), fail)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
