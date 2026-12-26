#!/usr/bin/env python3
"""Checks that IronPet can sign in to an app's official MCP server, without signing in to anything.

Usage: scripts/check_mcp_registration.py [--json] [name=url ...]
Without arguments it checks the candidates for the direct route (CANDIDATES below).

For each server it prints whether three steps work:
  metadata       the protected-resource document (path form, root form, or the address a 401 names) and the authorization-server
                 document, with an authorization, token and registration endpoint
  registration   a public client registers (RFC 7591) with a loopback redirect, the way IronPet does. This creates a throwaway client
                 on the server, with the name "IronPet check".
  authorization  a GET of the authorization URL with the new client id answers 200, or redirects to a login page. It fails on a 4xx
                 answer, or on a redirect back to the client with an `error` such as invalid_client or invalid_redirect_uri.
Nothing is signed in: the script never follows the redirect to a login page and never sends credentials. Standard library only.
Exit status is 0 when every checked server passes.
"""
import base64, hashlib, json, os, secrets, sys, urllib.error, urllib.parse, urllib.request

# name -> (catalogue slugs that use the server, MCP endpoint to try first)
CANDIDATES = {
    "Notion": (["notion"], "https://mcp.notion.com/mcp"),
    "Linear": (["linear"], "https://mcp.linear.app/mcp"),
    "Atlassian": (["jira", "confluence"], "https://mcp.atlassian.com/v1/mcp"),
    "Sentry": (["sentry"], "https://mcp.sentry.dev/mcp"),
    "Canva": (["canva"], "https://mcp.canva.com/mcp"),
    "Intercom": (["intercom"], "https://mcp.intercom.com/mcp"),
    "Stripe": (["stripe"], "https://mcp.stripe.com"),
    "Figma": (["figma"], "https://mcp.figma.com/mcp"),
}
REDIRECT = "http://127.0.0.1:53682/callback"
TIMEOUT = 20


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def fetch(url, data=None, headers=None, method=None):
    """Returns (status, headers with lowercase names, body bytes). Never raises on an HTTP status."""
    request = urllib.request.Request(url, data=data, method=method or ("POST" if data is not None else "GET"))
    request.add_header("User-Agent", "ironpet-registration-check")
    for name, value in (headers or {}).items():
        request.add_header(name, value)
    try:
        with OPENER.open(request, timeout=TIMEOUT) as response:
            return response.status, {k.lower(): v for k, v in response.headers.items()}, response.read()
    except urllib.error.HTTPError as error:
        return error.code, {k.lower(): v for k, v in error.headers.items()}, error.read()


def get_json(url):
    status, _, body = fetch(url, headers={"Accept": "application/json"})
    if status != 200:
        return None
    try:
        value = json.loads(body)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def well_known(suffix, base, with_path):
    parts = urllib.parse.urlsplit(base)
    path = parts.path.rstrip("/") if with_path else ""
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, f"/.well-known/{suffix}{path}", "", ""))


def resource_metadata_in(challenge):
    """The resource_metadata address in a WWW-Authenticate value, or None."""
    marker = "resource_metadata="
    if marker not in challenge:
        return None
    rest = challenge.split(marker, 1)[1]
    if rest.startswith('"'):
        return rest[1:].split('"', 1)[0] or None
    return rest.split(",", 1)[0].split(" ", 1)[0] or None


def discover(resource):
    """Returns (endpoints dict or None, note)."""
    candidates = [well_known("oauth-protected-resource", resource, True), well_known("oauth-protected-resource", resource, False)]
    document = next((d for d in map(get_json, dict.fromkeys(candidates)) if d), None)
    if document is None:  # ask the MCP endpoint itself, which may name the document in a 401 answer
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "IronPet check", "version": "1"}}}).encode()
        status, headers, _ = fetch(resource, data=body, headers={"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
        hinted = resource_metadata_in(headers.get("www-authenticate", "")) if status == 401 else None
        document = get_json(hinted) if hinted else None
    # A server with no protected-resource document keeps its authorization server at its own root, as Atlassian's does.
    servers = (document or {}).get("authorization_servers") or []
    issuer = servers[0] if servers else urllib.parse.urlunsplit(urllib.parse.urlsplit(resource)[:2] + ("/", "", ""))
    urls = []
    if urllib.parse.urlsplit(issuer).path.strip("/"):
        urls.append(well_known("oauth-authorization-server", issuer, True))
    urls += [well_known("oauth-authorization-server", issuer, False), well_known("openid-configuration", issuer, False)]
    for url in urls:
        metadata = get_json(url)
        if metadata:
            missing = [k for k in ("authorization_endpoint", "token_endpoint", "registration_endpoint") if not metadata.get(k)]
            if missing:
                return None, "authorization-server document lacks " + ", ".join(missing)
            return metadata, "ok"
    return None, f"no authorization-server document at {issuer}"


def register(endpoint):
    body = json.dumps({"client_name": "IronPet check", "redirect_uris": [REDIRECT], "grant_types": ["authorization_code", "refresh_token"],
                       "response_types": ["code"], "token_endpoint_auth_method": "none"}).encode()
    status, _, answer = fetch(endpoint, data=body, headers={"Content-Type": "application/json", "Accept": "application/json"})
    try:
        client_id = json.loads(answer).get("client_id")
    except (ValueError, AttributeError):
        client_id = None
    if status in (200, 201) and client_id:
        return client_id, "ok"
    return None, f"registration answered {status}: {answer[:120].decode('utf-8', 'replace')}"


def judge_authorization(status, location):
    """(passed, note) for the answer to a GET of the authorization URL."""
    if status == 200:
        return True, "page opens (200)"
    if status in (301, 302, 303, 307, 308):
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(location or "").query)
        if "error" in query:
            return False, f"redirects with error={query['error'][0]}"
        target = urllib.parse.urlsplit(location or "")
        if location and (location.startswith(REDIRECT) or "127.0.0.1" in target.netloc):
            return False, "redirects straight back to the client"
        return True, f"redirects to {target.netloc or 'a login page'} ({status})"
    return False, f"answered {status}"


def authorize(metadata, client_id, resource):
    verifier = base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode()
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    query = urllib.parse.urlencode({"response_type": "code", "client_id": client_id, "redirect_uri": REDIRECT, "code_challenge": challenge,
                                    "code_challenge_method": "S256", "state": secrets.token_hex(8), "resource": resource})
    base = metadata["authorization_endpoint"]
    url = base + ("&" if "?" in base else "?") + query
    status, headers, body = fetch(url, headers={"Accept": "text/html"})
    passed, note = judge_authorization(status, headers.get("location"))
    if passed and status == 200 and any(word in body[:4000].lower() for word in (b"invalid_client", b"invalid client", b"unknown client")):
        return False, "page says the client is invalid"
    return passed, note


def check(name, url):
    result = {"name": name, "url": url, "metadata": False, "registration": False, "authorization": False, "notes": []}
    try:
        metadata, note = discover(url)
        result["metadata"] = metadata is not None
        if metadata is None:
            result["notes"].append(note)
            return result
        client_id, note = register(metadata["registration_endpoint"])
        result["registration"] = client_id is not None
        if client_id is None:
            result["notes"].append(note)
            return result
        passed, note = authorize(metadata, client_id, url)
        result["authorization"] = passed
        result["notes"].append(note)
        result["revocation"] = bool(metadata.get("revocation_endpoint"))
    except Exception as error:  # a network failure is a failed check, not a crash
        result["notes"].append(f"{type(error).__name__}: {error}")
    return result


def passed(result):
    return result["metadata"] and result["registration"] and result["authorization"]


def main():
    args = sys.argv[1:]
    as_json = "--json" in args
    args = [a for a in args if a != "--json"]
    if args:
        targets = {pair.split("=", 1)[0]: pair.split("=", 1)[1] for pair in args if "=" in pair}
    else:
        targets = {name: url for name, (_, url) in CANDIDATES.items()}
    results = [check(name, url) for name, url in targets.items()]
    if as_json:
        print(json.dumps(results, indent=2))
    else:
        mark = lambda ok: "pass" if ok else "FAIL"
        print(f"{'server':<11}{'metadata':<10}{'register':<10}{'authorize':<11}{'revoke':<8}url / note")
        for r in results:
            print(f"{r['name']:<11}{mark(r['metadata']):<10}{mark(r['registration']):<10}{mark(r['authorization']):<11}"
                  f"{('yes' if r.get('revocation') else 'no'):<8}{r['url']}  {'; '.join(r['notes'])}")
    return 0 if all(passed(r) for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
