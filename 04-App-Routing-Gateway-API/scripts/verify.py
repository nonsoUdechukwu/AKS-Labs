#!/usr/bin/env python3
"""Verify a lab Gateway using authoritative DNS and a trusted certificate."""

import argparse
import hashlib
import ipaddress
import json
import socket
import ssl
import subprocess
import sys
import time
from pathlib import Path


def command(*args):
    result = subprocess.run(args, check=False, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise ValueError(f"{args[0]} failed: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def ready(conditions, generation, condition_type):
    return any(
        c.get("type") == condition_type
        and c.get("status") == "True"
        and c.get("observedGeneration") == generation
        for c in conditions
    )


def gateway_ip(gateway):
    if not ready(gateway.get("status", {}).get("conditions", []),
                 gateway["metadata"]["generation"], "Programmed"):
        raise ValueError("Gateway is not Programmed for its current generation")
    for address in gateway.get("status", {}).get("addresses", []):
        if address.get("type") in (None, "IPAddress"):
            ip = ipaddress.ip_address(address["value"])
            if ip.version == 4:
                return str(ip)
    raise ValueError("Gateway has no IPv4 address")


def route_ready(route):
    generation = route["metadata"]["generation"]
    for parent in route.get("status", {}).get("parents", []):
        ref = parent.get("parentRef", {})
        if ref.get("name") != "lab" or ref.get("namespace", "gateway-lab") != "gateway-lab":
            continue
        conditions = parent.get("conditions", [])
        if ready(conditions, generation, "Accepted") and ready(conditions, generation, "ResolvedRefs"):
            return True
    return False


def authoritative_ipv4(output):
    if not any("flags:" in line and "aa" in line.split("flags:", 1)[1].split(";")[0].split()
               for line in output.splitlines()):
        raise ValueError("DNS response does not have the authoritative answer flag")
    addresses = set()
    for line in output.splitlines():
        if line.startswith(";"):
            continue
        parts = line.split()
        if len(parts) >= 5 and parts[3] == "A":
            address = ipaddress.ip_address(parts[4])
            if address.version == 4:
                addresses.add(str(address))
    return addresses


def pem_fingerprint(path):
    pem = Path(path).read_text(encoding="ascii")
    der = ssl.PEM_cert_to_DER_cert(pem)
    return hashlib.sha256(der).hexdigest()


def served_fingerprint(hostname, address):
    # Identity and trust are checked by curl after the byte-for-byte comparison.
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    with socket.create_connection((address, 443), timeout=10) as conn:
        with context.wrap_socket(conn, server_hostname=hostname) as tls:
            return hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest()


def verify(hostname, nameserver, certificate):
    gateway = json.loads(command("kubectl", "get", "gateway", "lab", "-n", "gateway-lab", "-o", "json"))
    address = gateway_ip(gateway)
    route = json.loads(command("kubectl", "get", "httproute", "echo", "-n", "gateway-lab", "-o", "json"))
    if not route_ready(route):
        raise ValueError("HTTPRoute is not Accepted and ResolvedRefs for its current generation")
    answers = authoritative_ipv4(command("dig", f"@{nameserver}", hostname, "A",
                                         "+norecurse", "+noall", "+comments", "+answer"))
    if answers != {address}:
        raise ValueError(f"authoritative A records {sorted(answers)} do not equal Gateway IP {address}")
    expected = pem_fingerprint(certificate)
    actual = served_fingerprint(hostname, address)
    if actual != expected:
        raise ValueError(f"served certificate SHA256 {actual} differs from expected {expected}")
    result = command("curl", "--silent", "--show-error", "--fail", "--noproxy", "*", "--connect-timeout", "10",
                     "--max-time", "20", "--cacert", certificate, "--resolve",
                     f"{hostname}:443:{address}", "--write-out", "\n%{http_code}",
                     f"https://{hostname}/hostname")
    body, separator, status = result.rpartition("\n")
    if not separator or status != "200":
        raise ValueError(f"HTTPS returned status {status!r}, expected 200")
    if not body.strip():
        raise ValueError("backend returned an empty hostname response")
    return address, actual, body.strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hostname", required=True)
    parser.add_argument("--nameserver", required=True)
    parser.add_argument("--certificate", required=True, help="PEM public certificate exported from Key Vault")
    parser.add_argument("--timeout", type=int, default=600, help="seconds to wait for reconciliation")
    parser.add_argument("--interval", type=int, default=15)
    args = parser.parse_args()
    if args.timeout < 0 or args.interval < 1:
        parser.error("--timeout must be non-negative and --interval must be positive")
    deadline = time.monotonic() + args.timeout
    while True:
        try:
            address, fingerprint, backend = verify(args.hostname, args.nameserver, args.certificate)
            print(f"PASS DNS, Gateway, HTTPRoute, TLS fingerprint and verified HTTPS")
            print(f"host={args.hostname} ip={address} sha256={fingerprint} backend={backend}")
            return 0
        except (ValueError, KeyError, OSError, ssl.SSLError, subprocess.SubprocessError) as exc:
            if time.monotonic() >= deadline:
                print(f"FAIL: {exc}", file=sys.stderr)
                return 1
            print(f"Waiting: {exc}", file=sys.stderr, flush=True)
            time.sleep(min(args.interval, max(0, deadline - time.monotonic())))


if __name__ == "__main__":
    sys.exit(main())
