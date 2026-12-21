"""Opt-in SSO inspection. No login, IdP requests or connection-test writes."""

from http.client import HTTPSConnection, HTTPException
import json
import os
import re
import signal
import ssl
import stat
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

from probes import MAX_BYTES, _expire


def bearer(path):
    if os.path.islink(path):
        raise ValueError()
    with os.fdopen(
        os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb"
    ) as stream:
        info = os.fstat(stream.fileno())
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) not in (0o400, 0o600)
        ):
            raise ValueError()
        token = stream.read(16385)
        if len(token) > 16384 or not re.fullmatch(
            rb"[a-zA-Z0-9._~+/-]+=*\r?\n?", token
        ):
            raise ValueError()
        return token.strip().decode("ascii")


def https(value):
    if not isinstance(value, str) or re.search(r"[^!-~]|[\\#|]", value):
        return False
    try:
        url = urlsplit(value)
        return bool(
            url.scheme == "https"
            and url.hostname
            and url.port != 0
            and url.username is None
        )
    except ValueError:
        return False


def callback(url, kind, tenant):
    return https(url) and urlsplit(url).path == f"/api/v1/auth/sso/{kind}/{tenant}"


def public_metadata(body, tenant, emit):
    xml = body.decode("utf-8")
    if "<!DOCTYPE" in xml or "\x00" in xml:
        raise ValueError()
    root = ET.fromstring(xml)
    ns = "{urn:oasis:names:tc:SAML:2.0:metadata}"
    locations = root.findall(f"{ns}SPSSODescriptor/{ns}AssertionConsumerService")
    if root.tag != ns + "EntityDescriptor" or not root.get("entityID") or not locations:
        raise ValueError()
    if not any(callback(node.get("Location"), "acs", tenant) for node in locations):
        emit("B04", "FAIL", "Check the SAML tenant ACS callback path and HTTPS.")
        return
    emit(
        "B04",
        "PASS",
        "Public SAML service metadata includes an entity and tenant ACS path.",
    )
    emit(
        "B04", "MISSING", "SSO enablement needs authorized tenant configuration access."
    )


def admin(config, tenant, emit, required):
    if not isinstance(config, dict) or not config.get("tenantId"):
        raise ValueError()
    if config["tenantId"] != tenant:
        emit("B04", "FAIL", "Returned SSO tenant differs. Check the approved target.")
        return
    if config.get("enabled") is False:
        emit("B04", "FAIL" if required else "INFO", "Tenant SSO is disabled.")
        return
    protocol = config.get("protocol")
    if config.get("enabled") is not True or protocol not in ("saml", "oidc"):
        raise ValueError()
    data = config.get(protocol)
    if not isinstance(data, dict) or not data:
        raise ValueError()
    if protocol == "oidc":
        urls = ("issuer", "authorizationEndpoint", "tokenEndpoint", "jwksUri")
        ok = (
            all(https(data.get(key)) for key in urls)
            and data.get("clientId")
            and data.get("hasClientSecret") is True
            and callback(data.get("redirectUri"), "callback", tenant)
        )
        emit(
            "B04",
            "PASS" if ok else "FAIL",
            "OIDC enabled. Checked client presence, HTTPS endpoints and redirect path."
            if ok
            else "Check OIDC client, secret presence, HTTPS endpoints and redirect path.",
        )
        return
    xml = data.get("effectiveMetadataSource") == "xml"
    if (
        not data.get("spEntityId")
        or not callback(data.get("acsUrl"), "acs", tenant)
        or (not xml and not (data.get("idpEntityId") and https(data.get("idpSsoUrl"))))
    ):
        emit(
            "B04",
            "FAIL",
            "Check SAML entity settings, HTTPS login URL and tenant ACS path.",
        )
        return
    statuses = {item["status"] for item in data["certificates"]}
    if statuses - {"valid", "expiring", "invalid", "not_yet_valid", "expired"}:
        raise ValueError()
    if not statuses.intersection({"valid", "expiring"}):
        emit("B04", "FAIL", "No usable SAML signing certificate. Verify rotation.")
        return
    emit(
        "B04", "PASS", "SAML enabled with an ACS path and a usable signing certificate."
    )
    if statuses != {"valid"}:
        emit("B04", "WARN", "Review SAML certificate rotation and expiry.")


def evaluate(code, body, tenant, authenticated, emit, required=False):
    if code != 200 or len(body) > MAX_BYTES:
        emit(
            "B04",
            "MISSING",
            "Check SSO endpoint, protocol and tenant permissions. No redirect followed.",
        )
        return
    try:
        if authenticated:
            admin(json.loads(body), tenant, emit, required)
        else:
            public_metadata(body, tenant, emit)
    except (ValueError, KeyError, TypeError, ET.ParseError, RecursionError):
        emit(
            "B04",
            "MISSING",
            "SSO response incomplete. Check the protocol and response format.",
        )


def check_sso(base_url, tenant_id, token_file, emit, required=False):
    """Use only the operator-selected HTTPS origin. Never follow returned URLs."""
    if (
        not https(base_url)
        or not re.fullmatch(r"https://[A-Za-z0-9.-]+(?::[0-9]+)?/?", base_url)
        or not re.fullmatch(r"[a-zA-Z0-9_-]{1,255}", tenant_id or "")
    ):
        emit("B04", "FAIL", "Supply an explicit trusted HTTPS origin and tenant ID.")
        return
    endpoint = urlsplit(base_url)
    try:
        headers = (
            {"Authorization": "Bearer " + bearer(token_file)} if token_file else {}
        )
    except (OSError, ValueError):
        emit(
            "B04",
            "MISSING",
            "Use a private user-owned token file with mode 0600 or 0400.",
        )
        return
    route = (
        f"/api/v1/admin/tenants/{tenant_id}/sso/config"
        if token_file
        else f"/api/v1/auth/sso/metadata/{tenant_id}"
    )
    previous = signal.signal(signal.SIGALRM, _expire)
    try:
        signal.setitimer(signal.ITIMER_REAL, 5)
        conn = HTTPSConnection(
            endpoint.hostname,
            endpoint.port or 443,
            timeout=5,
            context=ssl.create_default_context(),
        )
        try:
            conn.request("GET", route, headers=headers)
            with conn.getresponse() as response:
                evaluate(
                    response.status,
                    response.read(MAX_BYTES + 1),
                    tenant_id,
                    bool(token_file),
                    emit,
                    required,
                )
        finally:
            conn.close()
    except (OSError, ValueError, HTTPException):
        emit(
            "B04", "MISSING", "Check SSO origin, DNS, CA trust and direct HTTPS access."
        )
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)
