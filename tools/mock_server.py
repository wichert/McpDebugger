#!/usr/bin/env python3
"""Mock MCP server and authorization server for trying out MCP Debugger.

    python3 tools/mock_server.py [port]

The server URL is http://127.0.0.1:<port>/<scenario>/mcp. Scenarios:

    ok            everything follows the spec
    nopkce        metadata lacks code_challenge_methods_supported
    wrongissuer   metadata has a different issuer
    wrongiss      callback has a different iss
    nochallenge   401 without resource_metadata, metadata only at the root location
    redirect      protected resource metadata is behind a redirect
    sse           MCP replies are event streams that stay open
    open          no authorization needed
    paged         the tool list comes in pages of four
    shortlived    access tokens expire after 3 seconds
    norefresh     no refresh tokens
    unclear       tools with names, descriptions and schemas that are hard to use for a model
    offline       protected resource metadata lists offline_access, which servers should not do

Refresh tokens are replaced on every use, and an old one is refused. The expire_token tool makes the
access token invalid; expire_all also makes the refresh token invalid.

Authorization is approved without a login page. Pre-registered client:
static-client / static-secret. The tools are in mock_tools.py. Port 0 picks a free port, which is printed.
"""
import base64
import hashlib
import json
import secrets
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, unquote, urlencode, urlsplit

import mock_tools

SCENARIOS = ["ok", "nopkce", "wrongissuer", "wrongiss", "nochallenge", "redirect", "sse", "open", "paged",
             "shortlived", "norefresh", "offline", "unclear"]
clients = {"static-client": {"secret": "static-secret", "redirect_uris": None, "grant_types": ["authorization_code", "refresh_token"]}}
codes, sessions = {}, {}  # A session maps to the request IDs it has used.
tokens = {}  # Access token: (scenario, expiry time).
refresh_tokens = {}  # Refresh token: (scenario, client ID, resource, scope, access token).
META = "io.modelcontextprotocol/"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass

    def reply(self, status, body=None, headers=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if body is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    @property
    def base(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def do_GET(self):
        url = urlsplit(self.path)
        parts = url.path.strip("/").split("/")
        if parts[:2] == [".well-known", "oauth-protected-resource"]:
            return self.resource_metadata(parts[2:])
        if parts[:2] == [".well-known", "oauth-authorization-server"] and len(parts) == 3:
            return self.auth_metadata(parts[2])
        if len(parts) == 2 and parts[1] == "authorize":
            return self.authorize(parts[0], dict(parse_qsl(url.query)))
        self.reply(404, {"error": "not_found"})

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        parts = self.path.strip("/").split("/")
        action = {"mcp": self.mcp, "register": self.register, "token": self.token}.get(parts[-1])
        if len(parts) != 2 or parts[0] not in SCENARIOS or not action:
            return self.reply(404, {"error": "not_found"})
        action(parts[0], body)

    def resource_metadata(self, rest):
        if rest in ([], ["nochallenge", "moved"]):
            scenario = "nochallenge"
        elif rest == ["redirect", "mcp"]:
            return self.reply(302, headers={"Location": "/.well-known/oauth-protected-resource/redirect/real"})
        elif rest == ["redirect", "real"]:
            scenario = "redirect"
        elif len(rest) == 2 and rest[0] in SCENARIOS and rest[0] != "nochallenge":
            scenario = rest[0]
        else:
            return self.reply(404, {"error": "not_found"})
        self.reply(200, {
            "resource": f"{self.base}/{scenario}/mcp",
            "authorization_servers": [f"{self.base}/{scenario}"],
            "scopes_supported": ["tools:read", "offline_access"] if scenario == "offline" else ["tools:read"],
        })

    def auth_metadata(self, scenario):
        issuer = f"{self.base}/{scenario}"
        metadata = {
            "issuer": "https://attacker.example" if scenario == "wrongissuer" else issuer,
            "authorization_endpoint": f"{issuer}/authorize",
            "token_endpoint": f"{issuer}/token",
            "registration_endpoint": f"{issuer}/register",
            "response_types_supported": ["code"],
            "token_endpoint_auth_methods_supported": ["none", "client_secret_basic", "client_secret_post"],
            "authorization_response_iss_parameter_supported": True,
            "code_challenge_methods_supported": ["S256"],
            "scopes_supported": ["tools:read", "offline_access"],
        }
        if scenario == "nopkce":
            del metadata["code_challenge_methods_supported"]
        self.reply(200, metadata)

    def register(self, scenario, body):
        request = json.loads(body)
        client_id = "dcr-" + secrets.token_hex(4)
        grants = [g for g in request.get("grant_types", ["authorization_code"]) if g in ("authorization_code", "refresh_token")]
        clients[client_id] = {"secret": None, "redirect_uris": request["redirect_uris"], "grant_types": grants}
        self.reply(201, {**request, "client_id": client_id, "grant_types": grants})

    def authorize(self, scenario, query):
        client = clients.get(query.get("client_id"))
        redirect = query.get("redirect_uri", "")
        if not client or (client["redirect_uris"] is not None and redirect not in client["redirect_uris"]):
            return self.reply(400, {"error": "invalid_request"})
        if not redirect.startswith(("http://localhost:", "http://127.0.0.1:")):
            return self.reply(400, {"error": "invalid_request"})
        iss = "https://attacker.example" if scenario in ("wrongiss", "wrongissuer") else f"{self.base}/{scenario}"
        result = {"state": query.get("state", ""), "iss": iss}
        if query.get("code_challenge_method") != "S256" or query.get("resource") != f"{self.base}/{scenario}/mcp":
            result["error"] = "invalid_request"
        else:
            result["code"] = secrets.token_urlsafe(16)
            codes[result["code"]] = query
        self.reply(302, headers={"Location": f"{redirect}?{urlencode(result)}"})

    def token(self, scenario, body):
        form = dict(parse_qsl(body))
        client_id, secret = form.get("client_id"), form.get("client_secret")
        authorization = self.headers.get("Authorization", "")
        if authorization.startswith("Basic "):
            client_id, secret = map(unquote, base64.b64decode(authorization[6:]).decode().split(":", 1))
        client = clients.get(client_id)
        if not client or client["secret"] != secret:
            return self.reply(401, {"error": "invalid_client"}, {"WWW-Authenticate": 'Basic realm="mock"'})
        if form.get("grant_type") == "refresh_token":
            old = refresh_tokens.pop(form.get("refresh_token"), None)
            if not old or old[:2] != (scenario, client_id):
                return self.reply(400, {"error": "invalid_grant", "error_description": "Refresh token is invalid or already used"})
            if form.get("resource") != old[2]:
                return self.reply(400, {"error": "invalid_target", "error_description": "resource does not match"})
            tokens.pop(old[4], None)
            return self.issue(scenario, client_id, old[2], old[3])
        grant = codes.pop(form.get("code"), None)
        digest = hashlib.sha256(form.get("code_verifier", "").encode()).digest()
        challenge = base64.urlsafe_b64encode(digest).rstrip(b"=").decode()
        if (not grant or grant["client_id"] != client_id or grant["code_challenge"] != challenge
                or grant["redirect_uri"] != form.get("redirect_uri") or grant["resource"] != form.get("resource")):
            return self.reply(400, {"error": "invalid_grant", "error_description": "Code is invalid or already used"})
        self.issue(scenario, client_id, grant["resource"], grant.get("scope", ""))

    def issue(self, scenario, client_id, resource, scope):
        lifetime = 3 if scenario == "shortlived" else 3600
        token = secrets.token_urlsafe(24)
        tokens[token] = (scenario, time.time() + lifetime)
        reply = {"access_token": token, "token_type": "Bearer", "expires_in": lifetime, "scope": scope}
        if scenario != "norefresh" and "refresh_token" in clients[client_id]["grant_types"]:
            reply["refresh_token"] = secrets.token_urlsafe(24)
            refresh_tokens[reply["refresh_token"]] = (scenario, client_id, resource, scope, token)
        self.reply(200, reply)

    def mcp(self, scenario, body):
        token = self.headers.get("Authorization", "").removeprefix("Bearer ")
        known = tokens.get(token)
        if scenario != "open" and (not known or known[0] != scenario or known[1] < time.time()):
            challenge = f'Bearer resource_metadata="{self.base}/.well-known/oauth-protected-resource/{scenario}/mcp", scope="tools:read"'
            if token:
                reason = "The access token expired" if known else "The access token is invalid"
                challenge += f', error="invalid_token", error_description="{reason}"'
            return self.reply(401, {"error": "invalid_token"},
                              {"WWW-Authenticate": 'Bearer realm="mock"' if scenario == "nochallenge" else challenge})
        message = json.loads(body)
        method, version = message["method"], self.headers.get("MCP-Protocol-Version")
        params = message.get("params", {})
        session = self.headers.get("MCP-Session-Id")
        headers = {}

        def error(code, text, status=400):
            self.reply(status, {"jsonrpc": "2.0", "id": message.get("id"), "error": {"code": code, "message": text}})

        if method == "initialize":
            headers["MCP-Session-Id"] = secrets.token_hex(8)
            sessions[headers["MCP-Session-Id"]] = set()
            result = {"protocolVersion": "2025-11-25", "capabilities": {"tools": {}},
                      "serverInfo": {"name": "mock", "version": "1.0"}}
        elif version == "2026-07-28":
            meta = params.get("_meta", {})
            if self.headers.get("Mcp-Method") != method or meta.get(META + "protocolVersion") != version:
                return error(-32020, "Header mismatch")
            if META + "clientCapabilities" not in meta:
                return error(-32602, "Missing client capabilities")
            result = {"resultType": "complete", "ttlMs": 0, "cacheScope": "private"}
        elif version == "2025-11-25" and session in sessions:
            if "id" in message:
                if message["id"] in sessions[session]:
                    return error(-32600, "Request ID was used before")
                sessions[session].add(message["id"])
            result = {}
        elif session:
            return error(-32001, "Session not found", 404)
        else:
            return error(-32602, "Unsupported protocol version or missing session")

        if method == "notifications/cancelled":
            mock_tools.cancel(params["requestId"])
        if method.startswith("notifications/"):
            return self.reply(202)
        if method == "tools/list":
            start = int(params.get("cursor", 0))
            end = start + 4 if scenario == "paged" else None
            result["tools"] = mock_tools.UNCLEAR_TOOLS if scenario == "unclear" else mock_tools.TOOLS[start:end]
            if end and end < len(mock_tools.TOOLS):
                result["nextCursor"] = str(end)
        if method == "tools/call":
            if params["name"] in ("expire_token", "expire_all"):
                tokens.pop(token, None)
            if params["name"] == "expire_all":
                for key in [key for key, value in refresh_tokens.items() if value[4] == token]:
                    del refresh_tokens[key]
            if params["name"] == "end_session":
                sessions.pop(session, None)
            try:
                if version == "2026-07-28":
                    mock_tools.check_headers(params, self.headers)
                result.update(mock_tools.call(params["name"], params.get("arguments", {}), message["id"], version))
            except mock_tools.RPCError as problem:
                return error(*problem.args)
        answer = {"jsonrpc": "2.0", "id": message["id"], "result": result}
        if scenario != "sse":
            return self.reply(200, answer, headers)

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(f"id: 1\ndata:\n\nevent: message\ndata: {json.dumps(answer)}\n\n".encode())
        self.wfile.flush()
        self.connection.settimeout(60)
        try:
            self.connection.recv(1)  # Stay open until the client hangs up.
        except OSError:
            pass
        self.close_connection = True


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 8900), Handler)
    print(server.server_address[1], flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
