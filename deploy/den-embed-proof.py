#!/usr/bin/env python3
"""Prove an exact den-embed image against the currently mounted dataset generation."""

import argparse
import base64
import hashlib
import json
import os
import platform
import re
import sys
import urllib.request


def fail(message):
    raise SystemExit(f"den-embed-proof: {message}")


def read_json(path, what):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, ValueError) as error:
        fail(f"{what} is not readable JSON at {path}: {error}")
    if not isinstance(value, dict):
        fail(f"{what} at {path} is not an object")
    return value


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(65536), b""):
            digest.update(block)
    return digest.hexdigest()


def vector_bytes(case):
    try:
        return base64.b64decode(case["v"], validate=True)
    except (KeyError, TypeError, ValueError):
        fail(f"canary case {case.get('id', '?')} has an unreadable vector")


def texts_sha256(cases):
    digest = hashlib.sha256()
    for case in cases:
        try:
            digest.update(case["id"].encode() + b"\0" + case["text"].encode() + b"\n")
        except (KeyError, AttributeError):
            fail("canary has a case without string id/text")
    return digest.hexdigest()


def space_id(canary_set, cases):
    digest = hashlib.sha256(canary_set.encode() + b"\n")
    for case in cases:
        digest.update(case["id"].encode() + b"\0" + vector_bytes(case) + b"\n")
    return f"{canary_set}:{digest.hexdigest()}"


def request_json(url, path, payload=None):
    body = None if payload is None else json.dumps(payload, separators=(",", ":")).encode()
    request = urllib.request.Request(
        url.rstrip("/") + path,
        data=body,
        headers={"Content-Type": "application/json"} if body is not None else {},
        method="POST" if body is not None else "GET",
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            value = json.load(response)
    except Exception as error:  # urllib's failure types do not share one useful base class.
        fail(f"{path} did not return JSON: {error}")
    if not isinstance(value, dict):
        fail(f"{path} did not return an object")
    return value


def cpu_contract(explicit):
    if explicit:
        return explicit
    machine = platform.machine().lower()
    if sys.platform != "linux" or machine not in ("x86_64", "amd64"):
        fail(f"native production proof requires linux/amd64, got {sys.platform}/{machine}")
    model = ""
    try:
        with open("/proc/cpuinfo", encoding="utf-8") as handle:
            for line in handle:
                if line.lower().startswith("model name"):
                    model = line.split(":", 1)[1].strip()
                    break
    except OSError:
        pass
    if not model:
        fail("native x86_64 CPU model is unavailable")
    return f"linux/amd64-native:{model}"


def prove(args):
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", args.digest):
        fail("candidate must be identified by an exact sha256 digest")
    if args.image_platform != "linux/amd64":
        fail(f"candidate image must be native linux/amd64, got {args.image_platform!r}")
    cpu = cpu_contract(args.cpu_contract)
    meta = read_json(args.meta, "dataset manifest")
    required = {
        "datasetVersion": str,
        "embeddingSpace": str,
        "embeddingModel": str,
        "dims": int,
        "embedderVectorEpoch": int,
        "embedderMaxTokens": int,
        "embedCanaryFile": str,
        "embedCanarySha256": str,
    }
    missing = [key for key, kind in required.items() if not isinstance(meta.get(key), kind)]
    if missing:
        fail(f"dataset generation has no complete embedding identity ({', '.join(missing)}); "
             "run atlas-dataset-sync after publishing a current dataset proof")
    if os.path.basename(meta["embedCanaryFile"]) != meta["embedCanaryFile"]:
        fail("dataset manifest names an unsafe embed canary path")
    canary_path = os.path.join(os.path.dirname(os.path.abspath(args.meta)), meta["embedCanaryFile"])
    try:
        canary_sha = sha256_file(canary_path)
    except OSError as error:
        fail(f"dataset canary is unavailable at {canary_path}: {error}")
    if canary_sha != meta["embedCanarySha256"]:
        fail("dataset canary bytes do not match the signed manifest")
    canary = read_json(canary_path, "embedding canary")
    cases = canary.get("cases")
    if not isinstance(cases, list) or not cases or not isinstance(canary.get("canarySet"), str):
        fail("embedding canary has no usable cases/canarySet")
    if texts_sha256(cases) != canary.get("textsSha256"):
        fail("embedding canary texts differ from their committed digest")
    derived_space = space_id(canary["canarySet"], cases)
    if derived_space != canary.get("spaceId") or derived_space != meta["embeddingSpace"]:
        fail("embedding canary vectors do not name the dataset's embeddingSpace")
    if canary.get("dims") != meta["dims"]:
        fail("embedding canary dimensions do not match the dataset")

    health = request_json(args.url, "/health")
    expected_health = {
        "model": meta["embeddingModel"],
        "dims": meta["dims"],
        "vector_epoch": meta["embedderVectorEpoch"],
        "max_tokens": meta["embedderMaxTokens"],
    }
    drift = [f"{key}={health.get(key)!r} (need {value!r})" for key, value in expected_health.items()
             if health.get(key) != value]
    if drift:
        fail("candidate has the wrong declared embedding contract: " + ", ".join(drift))
    # runtime is intentionally absent: provenance is diagnostic, not vector-space authority.
    answer = request_json(args.url, "/embed/batch", {"texts": [case["text"] for case in cases]})
    vectors = answer.get("vectors")
    if not isinstance(vectors, list) or len(vectors) != len(cases):
        fail("candidate returned the wrong number of canary vectors")
    for case, vector in zip(cases, vectors):
        if (not isinstance(vector, list) or len(vector) != meta["dims"] or
                not all(isinstance(value, int) and not isinstance(value, bool) and -128 <= value <= 127
                        for value in vector)):
            fail(f"candidate returned an invalid vector for canary case {case.get('id', '?')}")
        actual = bytes((value + 256) % 256 for value in vector)
        if actual != vector_bytes(case):
            fail(f"candidate differs byte-for-byte on canary case {case.get('id', '?')}")

    identity = {
        "candidateDigest": args.digest,
        "canarySha256": canary_sha,
        "cpuContract": cpu,
        "datasetMetaSha256": sha256_file(args.meta),
        "datasetVersion": meta["datasetVersion"],
        "embeddingSpace": meta["embeddingSpace"],
        "imagePlatform": args.image_platform,
    }
    encoded = json.dumps(identity, sort_keys=True, separators=(",", ":")).encode()
    return "embed-proof-v1:" + hashlib.sha256(encoded).hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--meta", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--digest", required=True)
    parser.add_argument("--image-platform", required=True)
    parser.add_argument("--cpu-contract", help=argparse.SUPPRESS)
    print(prove(parser.parse_args()))


if __name__ == "__main__":
    main()
