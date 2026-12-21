"""Compare only public installer fields. Never use file values as result text."""

import re
from urllib.parse import urlsplit

from probes import check_certificate
from runtime import supported_crd

IDENTITY = "tenant workspace displayName workspaceType cloud region cluster namespace"
ASSIGNED = "tenantID workspaceID secretRefs"
TARGET = "account resourceGroup context server caSha256"
FIELDS = set(
    (
        IDENTITY
        + " "
        + ASSIGNED
        + " "
        + TARGET
        + " source revision validUntil hostname controlPlaneUrl jwt features release createRequest certificate requiredProbes"
    ).split()
)
FEATURES = {
    "sso": ("B04", "protocol callback"),
    "catalog": ("B07", "kind identityRef"),
    "machine": ("B08", "issuer audience jwksUri routes scopes"),
    "telemetry": ("B09", "endpoint identityRef"),
    "queryHistory": ("B09", "endpoint identityRef"),
    "ai": ("B09", "endpoint identityRef model"),
    "audit": ("B09", "destination identityRef"),
    "encryption": ("B09", "keyRef"),
    "external": ("B09", "endpoint identityRef"),
}


def require(condition):
    if not condition:
        raise ValueError("invalid public projection")


def string_list(value):
    return isinstance(value, list) and value and all(isinstance(i, str) for i in value)


def hostname(value):
    return (
        isinstance(value, str)
        and len(value) <= 253
        and all(
            re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", part)
            for part in value.split(".")
        )
    )


def url(value, internal=False):
    require(
        isinstance(value, str)
        and "\\" not in value
        and not any(c in value for c in " ?#@")
    )
    u = urlsplit(value)
    require(hostname(u.hostname) and u.port != 0 and not u.netloc.endswith(":"))
    require(
        u.scheme == "https"
        or (
            internal
            and u.scheme == "http"
            and (
                u.hostname.endswith((".svc", ".svc.cluster.local"))
                or "." not in u.hostname
            )
        )
    )


def compare_fields(emit, code, label, a, b, required, optional=""):
    """Distinguish unavailable observations from values proven different."""
    keys = set(required.split())
    allowed = keys | set(optional.split())
    for obj in (a, b):
        require(isinstance(obj, dict) and obj.keys() <= allowed)
        for k, v in obj.items():
            if k in ("routes", "scopes", "domains", "secretRefs"):
                require(string_list(v))
            elif k in ("images", "crds", "claims", "flags"):
                require(
                    isinstance(v, dict)
                    and all(
                        isinstance(x, bool if k == "flags" else str) for x in v.values()
                    )
                )
            else:
                require(isinstance(v, str))
            if k in ("callback", "endpoint", "controlPlaneUrl", "jwksUri", "fetchUri"):
                url(v, internal=k in ("jwksUri", "fetchUri", "endpoint"))
            if k == "crds":
                require(
                    all(
                        supported_crd(name)
                        and re.fullmatch(r"v[0-9]+(?:(?:alpha|beta)[0-9]+)?", version)
                        for name, version in v.items()
                    )
                )
            if k == "hostname":
                require(hostname(v))
    missing = []
    for k in sorted(keys | a.keys() | b.keys()):
        if k not in a or k not in b or (k != "flags" and (not a[k] or not b[k])):
            missing.append(k)
        elif a[k] != b[k]:
            emit(
                code,
                "FAIL",
                f"{label} {k} mismatch. Reconcile intent and rendered settings.",
            )
            return False
    if missing:
        emit(
            code, "MISSING", f"{label} requires independent evidence for {missing[0]}."
        )
        return False
    emit(code, "PASS", f"{label} public settings match.")
    return True


def token_settings(doc):
    require(isinstance(doc.get("jwt", {}), dict))
    jwt = doc.get("jwt", {}).copy()
    require(isinstance(jwt, dict))
    domain = jwt.pop("auth0Domain", None)
    audience = jwt.pop("auth0Audience", None)
    if domain and not jwt.get("issuer"):
        require(hostname(domain))
        jwt["issuer"] = "https://" + domain + "/"
        jwt["jwksUri"] = jwt["issuer"] + ".well-known/jwks.json"
        if audience:
            jwt.setdefault("audience", audience)
    return jwt


def identity(a, b, emit):
    for doc in (a, b):
        require(doc.keys() <= FIELDS)
        for field in TARGET.split():
            if field in doc:
                require(isinstance(doc[field], str))
        if "cloud" in doc:
            require(isinstance(doc["cloud"], str))
            doc["cloud"] = doc["cloud"].lower()
        if doc.get("workspaceType", "cloud_prem") != "cloud_prem" or doc.get(
            "cloud", "aws"
        ) not in ("aws", "azure"):
            emit(
                "B01",
                "FAIL",
                "Expected CloudPrem on AWS or Azure. Verify the target deployment.",
            )
            return False
        if "createRequest" in doc:
            request = doc["createRequest"]
            mapping = {
                "name": ("displayName", 255),
                "type": ("workspaceType", 10),
                "cloud": ("cloud", 50),
                "region": ("region", 100),
            }
            require(isinstance(request, dict) and request.keys() == mapping.keys())
            for field, (key, limit) in mapping.items():
                require(
                    isinstance(request[field], str)
                    and len(request[field]) <= limit
                    and request[field] == doc.get(key)
                )
    for field in TARGET.split():
        if field in b and field not in a:
            emit("B01", "MISSING", f"Approve {field} for the rendered target.")
            return False
        if field in b and b[field] != a[field]:
            emit(
                "B01", "FAIL", f"Check the target {field} against the approved record."
            )
            return False
    fields = (IDENTITY + " " + ASSIGNED).split()
    return compare_fields(
        emit,
        "B01",
        "Workspace",
        *({k: d[k] for k in fields if k in d} for d in (a, b)),
        IDENTITY,
        ASSIGNED,
    )


def feature(name, a, b, emit):
    code, required = FEATURES[name]
    if a is None or b is None:
        emit(code, "MISSING", f"Confirm whether {name} is enabled.")
        return
    if a is False or b is False:
        if a is b:
            emit(code, "INFO", f"{name} disabled in both records.")
        else:
            emit(code, "FAIL", f"Reconcile {name} enablement.")
        return
    require(isinstance(a, dict) and isinstance(b, dict))
    optional = ""
    if name == "sso":
        protocol = a.get("protocol")
        if protocol not in ("oidc", "saml"):
            emit(code, "MISSING", "Supply a supported SSO profile.")
            return
        optional = "domains claims adminRef"
        if protocol == "oidc":
            required += " issuer clientId secretRef"
            for obj in (a, b):
                if "issuer" in obj:
                    url(obj["issuer"])
        else:
            required += " entityId audience certificate"
            optional += " nextCertificate"
            for key in ("certificate", "nextCertificate"):
                if key in b:
                    check_certificate(b[key], None, emit)
        for obj in (a, b):
            require(all(hostname(d) for d in obj.get("domains", [])))
    if name == "catalog":
        profile = a.get("kind")
        if profile not in ("glue", "rest"):
            emit(
                code,
                "MISSING",
                "Catalog mapping unavailable. Verify the selected integration separately.",
            )
            return
        required += " region storageUri" if profile == "glue" else " endpoint"
        optional = "storageUri"
        for obj in (a, b):
            if "storageUri" in obj:
                storage = urlsplit(obj["storageUri"])
                require(
                    storage.scheme in ("s3", "abfs", "abfss", "gs")
                    and storage.netloc
                    and not storage.password
                    and not storage.query
                    and not storage.fragment
                )
    compare_fields(emit, code, name, a, b, required, optional)


def compare(a, b, emit):
    if not identity(a, b, emit):
        return None
    targets = []
    for code, key in [("B02", "controlPlaneUrl"), ("B05", "hostname")]:
        if compare_fields(
            emit,
            code,
            "Endpoint",
            *({key: d[key]} if key in d else {} for d in (a, b)),
            key,
        ):
            address = a[key] if code == "B02" else "https://" + a[key]
            targets.append((code, address, "https"))
            if code == "B05" and "certificate" in b:
                check_certificate(b["certificate"], a[key], emit)
    if "certificate" in a:
        if "certificate" not in b:
            emit("B05", "MISSING", "Supply the provisioned workspace certificate.")
        elif a["certificate"] != b["certificate"]:
            emit("B05", "FAIL", "Check workspace certificate selection.")
    jwt, rendered = token_settings(a), token_settings(b)
    # QueryRouter requires HTTPS. Envoy's direct key cluster always dials 443.
    for cfg in (jwt, rendered):
        for field in ("issuer", "jwksUri"):
            if field in cfg:
                try:
                    url(cfg[field])
                    if field == "jwksUri" and "fetchUri" not in cfg:
                        require(urlsplit(cfg[field]).port in (None, 443))
                except ValueError:
                    emit(
                        "B03",
                        "FAIL",
                        "Use HTTPS for issuer and key URL, with port 443 for direct key retrieval.",
                    )
                    return None
    if (
        ("fetchUri" in jwt) != ("fetchUri" in rendered)
        and "jwksUri" in jwt
        and "jwksUri" in rendered
    ):
        emit(
            "B03",
            "FAIL",
            "Effective signing key fetch route differs. Check the override.",
        )
    elif compare_fields(
        emit, "B03", "Token", jwt, rendered, "issuer audience jwksUri", "fetchUri"
    ):
        a["jwt"] = jwt
        if "fetchUri" in jwt or jwt["jwksUri"].startswith("http:"):
            emit("B03", "INFO", "Check internal key retrieval inside the workspace.")
        else:
            targets.append(("B03", jwt["jwksUri"], "jwks"))
    compare_fields(
        emit,
        "B06",
        "Release",
        a.get("release", {}),
        b.get("release", {}),
        "operator chart crds images",
        "flags",
    )
    for doc in (a, b):
        require(
            isinstance(doc.get("features", {}), dict)
            and doc.get("features", {}).keys() <= FEATURES.keys()
        )
    for name in FEATURES:
        feature(
            name, a.get("features", {}).get(name), b.get("features", {}).get(name), emit
        )
    return targets
