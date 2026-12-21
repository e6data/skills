"""Opt-in, bounded checks of public TLS certificates and HTTPS endpoints."""

import base64
from http.client import HTTPException, HTTPSConnection
import json
import re
import signal
import socket
import ssl
import subprocess
import time
from urllib.parse import urlsplit
from urllib.request import getproxies_environment, proxy_bypass_environment


MAX_BYTES = 1024 * 1024


def valid_dates(dates):
    start, end = (
        ssl.cert_time_to_seconds(line.split("=", 1)[1]) for line in dates.splitlines()
    )
    return start <= time.time() < end


def check_certificate(pem, hostname, emit):
    """Expect one PEM leaf. SAML signing certificates can be self-signed."""
    row = "B04" if hostname is None else "B05"
    if (
        not isinstance(pem, str)
        or len(pem) > MAX_BYTES
        or not re.fullmatch(
            r"\s*-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----\s*",
            pem,
        )
    ):
        emit(row, "FAIL", "Provide one public PEM certificate")
        return

    def openssl(*args):
        return subprocess.run(
            ["openssl", *args],
            input=pem.encode("ascii"),
            capture_output=True,
            timeout=5,
            check=True,
        ).stdout.decode("ascii")

    try:
        if not valid_dates(openssl("x509", "-noout", "-dates")):
            emit(
                row,
                "FAIL",
                "Certificate outside validity period. Check dates and rotation",
            )
        elif hostname is None:
            emit(row, "PASS", "Signing certificate dates valid")
        elif not hostname or "DNS:" not in openssl(
            "x509", "-noout", "-ext", "subjectAltName"
        ):
            emit(
                row,
                "FAIL",
                "Supply the workspace DNS name and a certificate with DNS names",
            )
        else:
            openssl("verify", "-purpose", "sslserver", "-verify_hostname", hostname)
            emit(
                row, "PASS", "Workspace certificate trust, dates and hostname verified"
            )
    except (OSError, subprocess.TimeoutExpired):
        emit(
            row,
            "MISSING",
            "Check OpenSSL availability and retry certificate inspection",
        )
    except (ValueError, TypeError, subprocess.CalledProcessError):
        emit(row, "FAIL", "Check certificate format, hostname and local CA trust chain")


def approved(url, allow_hosts):
    """Match the literal destination independently of any customer-supplied URL."""
    if not isinstance(url, str) or re.search(r"[^!-~]|[?#@|\\]", url):
        return False
    try:
        parts = urlsplit(url)
        if (
            parts.scheme != "https"
            or not parts.hostname
            or parts.port == 0
            or parts.netloc.endswith(":")
        ):
            return False
        host = parts.hostname
        if not re.fullmatch(r"[a-z0-9.:-]+", host):
            return False
        authority = f"[{host}]" if ":" in host else host
        return (
            f"{authority}:{parts.port if parts.port is not None else 443}"
            in allow_hosts
        )
    except ValueError:
        return False


def _uint(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,2048}", value):
        return 0
    try:
        return int.from_bytes(
            base64.urlsafe_b64decode(value + "=" * (-len(value) % 4)), "big"
        )
    except ValueError:
        return 0


def valid_jwks(body):
    """Check public RS256 parameters. Actual token acceptance is a separate test."""
    try:
        doc = json.loads(body)
    except (ValueError, RecursionError):
        return False
    keys = doc.get("keys") if isinstance(doc, dict) else None
    if not isinstance(keys, list):
        return False
    for key in keys:
        if (
            not isinstance(key, dict)
            or key.get("kty") != "RSA"
            or key.get("alg", "RS256") != "RS256"
            or key.get("use", "sig") != "sig"
            or {"d", "p", "q", "dp", "dq", "qi", "oth"} & key.keys()
        ):
            continue
        ops = key.get("key_ops", ["verify"])
        n, e = _uint(key.get("n")), _uint(key.get("e"))
        if (
            isinstance(ops, list)
            and "verify" in ops
            and 2048 <= n.bit_length() <= 8192
            and n % 2
            and 3 <= e < n
            and e % 2
        ):
            return True
    return False


def evaluate(row, kind, required, code, body, emit):
    unknown = "MISSING" if required else "WARN"
    if 300 <= code < 400:
        emit(row, unknown, "Redirect refused. Verify the exact approved destination")
    elif kind == "https" and (200 <= code < 300 or code in (401, 403)):
        emit(
            row,
            "PASS",
            f"Runner received HTTP {code} over verified TLS. Reachability only",
        )
    elif code != 200:
        emit(row, unknown, f"HTTP {code}. Check access and endpoint availability")
    elif valid_jwks(body):
        emit(row, "PASS", "Runner retrieved public RS256 signing parameters")
    else:
        emit(
            row,
            "FAIL" if required else "WARN",
            "Check JWKS format and public RS256 keys",
        )


def _fetch(url, timeout):
    """Single GET, no redirects or tokens. Honor anonymous HTTP CONNECT proxies."""
    target = urlsplit(url)
    proxies = getproxies_environment()
    proxy = proxies.get("https") or proxies.get("all")
    context = ssl.create_default_context()
    if proxy and not proxy_bypass_environment(target.netloc, proxies):
        via = urlsplit(proxy)
        if via.scheme != "http" or not via.hostname or via.username is not None:
            raise ValueError("Unsupported proxy")
        conn = HTTPSConnection(
            via.hostname, via.port or 80, context=context, timeout=timeout
        )
        conn.set_tunnel(target.hostname, target.port or 443)
    else:
        conn = HTTPSConnection(
            target.hostname, target.port or 443, context=context, timeout=timeout
        )
    try:
        conn.request("GET", target.path or "/")
        with conn.getresponse() as response:
            return response.status, response.read(MAX_BYTES + 1)
    finally:
        conn.close()


def _expire(*_):
    raise TimeoutError()


def run_probes(targets, allow_hosts, emit, *, request_limit=5):
    """CLI main thread only. Wall clock includes DNS, SSL and response reads."""
    deadline = time.monotonic() + 30
    for row, url, kind, required in targets:
        unknown = "MISSING" if required else "WARN"
        if not approved(url, allow_hosts) or kind not in ("https", "jwks"):
            emit(row, unknown, "Approve the exact HTTPS host and port before probing")
            continue
        timeout = min(5, request_limit, deadline - time.monotonic())
        if timeout <= 0:
            emit(row, unknown, "Probe time budget exhausted. Retry separately")
            continue
        previous = signal.signal(signal.SIGALRM, _expire)
        try:
            signal.setitimer(signal.ITIMER_REAL, timeout)
            code, body = _fetch(url, timeout)
        except socket.gaierror:
            emit(row, unknown, "Runner DNS error. Check the resolver and endpoint")
        except ssl.SSLError:
            emit(row, unknown, "TLS handshake failed. Check hostname and CA trust")
        except TimeoutError:
            emit(row, unknown, "Probe timeout. Check network access from the runner")
        except (HTTPException, OSError, ValueError):
            emit(
                row,
                unknown,
                "HTTPS unavailable. Check access and anonymous HTTP proxy settings",
            )
        else:
            if len(body) > MAX_BYTES:
                emit(row, unknown, "Response exceeds 1 MiB. Check the endpoint")
            else:
                evaluate(row, kind, required, code, body, emit)
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, previous)
