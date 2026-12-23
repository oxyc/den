#!/usr/bin/env python3
import base64
import hashlib
import http.server
import importlib.util
import json
import os
import tempfile
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("den_embed_proof", os.path.join(HERE, "den-embed-proof.py"))
proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proof)
DIGEST = "sha256:" + "a" * 64


class Service(http.server.BaseHTTPRequestHandler):
    health = {"status": "ok", "model": "bge-m3", "dims": 3, "vector_epoch": 1,
              "runtime": "den-embed/test", "max_tokens": 1024}
    vectors = [[1, -2, 3], [4, 5, -6]]

    def log_message(self, *_):
        pass

    def answer(self, value):
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(self.health)

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.answer({"vectors": self.vectors})


class ProofTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Service)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.url = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.thread.join()
        cls.server.server_close()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.meta_path = os.path.join(self.tmp.name, "dataset.meta.json")
        self.canary_path = os.path.join(self.tmp.name, "embed-canary.json")
        self.cases = [
            {"id": "query", "why": "query", "text": "one",
             "v": base64.b64encode(bytes([1, 254, 3])).decode()},
            {"id": "document", "why": "document", "text": "two",
             "v": base64.b64encode(bytes([4, 5, 250])).decode()},
        ]
        canary = {"canarySet": "test-v1", "dims": 3, "cases": self.cases}
        canary["textsSha256"] = proof.texts_sha256(self.cases)
        canary["spaceId"] = proof.space_id(canary["canarySet"], self.cases)
        self.write(self.canary_path, canary)
        self.meta = {
            "datasetVersion": "generation-a", "embeddingSpace": canary["spaceId"],
            "embeddingModel": "bge-m3", "dims": 3, "embedderVectorEpoch": 1,
            "embedderMaxTokens": 1024, "embedderRuntime": "diagnostic-only",
            "embedCanaryFile": "embed-canary.json",
            "embedCanarySha256": self.sha(self.canary_path),
        }
        self.write(self.meta_path, self.meta)

    @staticmethod
    def write(path, value):
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(value, handle, sort_keys=True)

    @staticmethod
    def sha(path):
        with open(path, "rb") as handle:
            return hashlib.sha256(handle.read()).hexdigest()

    def args(self, **changes):
        values = {"meta": self.meta_path, "url": self.url, "digest": DIGEST,
                  "image_platform": "linux/amd64", "cpu_contract": "linux/amd64-native:test-cpu"}
        values.update(changes)
        return type("Args", (), values)()

    def refused(self, text, **changes):
        with self.assertRaises(SystemExit) as stopped:
            proof.prove(self.args(**changes))
        self.assertIn(text, str(stopped.exception))

    def test_compatible_candidate_returns_bound_identity(self):
        identity = proof.prove(self.args())
        self.assertRegex(identity, r"^embed-proof-v1:[0-9a-f]{64}$")

    def test_runtime_is_not_compatibility_authority(self):
        Service.health["runtime"] = "unrelated/provenance"
        self.addCleanup(Service.health.__setitem__, "runtime", "den-embed/test")
        self.assertTrue(proof.prove(self.args()).startswith("embed-proof-v1:"))

    def test_same_declared_identity_with_one_byte_drift_refuses(self):
        Service.vectors[0][0] = 2
        self.addCleanup(Service.vectors[0].__setitem__, 0, 1)
        self.refused("differs byte-for-byte")

    def test_legacy_dataset_without_complete_identity_refuses(self):
        del self.meta["embedCanarySha256"]
        self.write(self.meta_path, self.meta)
        self.refused("no complete embedding identity")

    def test_generation_change_changes_proof_identity(self):
        before = proof.prove(self.args())
        self.meta["datasetVersion"] = "generation-b"
        self.write(self.meta_path, self.meta)
        self.assertNotEqual(before, proof.prove(self.args()))

    def test_torn_or_stale_canary_refuses(self):
        self.cases[0]["text"] = "edited"
        with open(self.canary_path, encoding="utf-8") as handle:
            canary = json.load(handle)
        canary["cases"] = self.cases
        self.write(self.canary_path, canary)
        self.meta["embedCanarySha256"] = self.sha(self.canary_path)
        self.write(self.meta_path, self.meta)
        self.refused("texts differ")

    def test_non_native_image_contract_refuses(self):
        self.refused("native linux/amd64", image_platform="linux/arm64")


if __name__ == "__main__":
    unittest.main()
