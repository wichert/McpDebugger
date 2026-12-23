"""The tools of the mock MCP server. Each one shows off a different kind of input or result."""
import base64
import io
import json
import math
import struct
import threading
import wave
import zlib


class RPCError(Exception):
    """Arguments: JSON-RPC error code, message, and optionally the HTTP status."""


def tool(name, description, properties=None, required=(), **extra):
    schema = {"type": "object", "properties": properties or {}, "required": list(required), **extra.pop("schema", {})}
    return {"name": name, "description": description, "inputSchema": schema, **extra}


TOOLS = [
    tool("echo", "Returns its arguments.", {"text": {"type": "string", "description": "Any text"}}, ["text"],
         title="Echo", annotations={"readOnlyHint": True, "openWorldHint": False}),
    tool("create_ticket", "Creates a ticket in a **project**. Nothing is really created.", {
        "title": {"type": "string", "minLength": 3, "description": "Short summary of the problem"},
        "priority": {"$ref": "#/$defs/Priority", "default": "normal"},
        "estimate": {"anyOf": [{"type": "number", "minimum": 0}, {"type": "null"}], "default": None, "description": "Hours of work"},
        "votes": {"type": "integer"},
        "notify": {"type": "boolean"},
        "labels": {"type": "array", "items": {"type": "string"}},
    }, ["title", "priority"], schema={"$defs": {"Priority": {"type": "string", "enum": ["low", "normal", "high"]}}},
        annotations={"readOnlyHint": False, "destructiveHint": False},
        outputSchema={"type": "object", "properties": {"id": {"type": "integer"}, "url": {"type": "string"}}, "required": ["id"]}),
    tool("showcase", "Returns every kind of content.", title="Showcase"),
    tool("tool_error", "Reports an error in its result."),
    tool("protocol_error", "Fails with a JSON-RPC error."),
    tool("slow", "Takes 20 seconds. Try the Stop button."),
    tool("sync_region", "Needs some of its arguments as HTTP headers too.", {
        "region": {"type": "string", "x-mcp-header": "Region"},
        "options": {"type": "object", "properties": {
            "count": {"type": "integer", "x-mcp-header": "Count"}, "force": {"type": "boolean", "x-mcp-header": "Force"}}},
    }, ["region"]),
    tool("broken_header", "Has an x-mcp-header that the spec does not allow.", {"ratio": {"type": "number", "x-mcp-header": "Ratio"}}),
    tool("missing_output", "Promises structured content, but returns none.", outputSchema={"type": "object"}),
    tool("wrong_output", "Returns structured content that does not match its output schema.", outputSchema={
        "type": "object", "additionalProperties": False, "required": ["id", "owner"],
        "properties": {"id": {"type": "integer"}, "owner": {"type": "string"}, "tags": {"type": "array", "items": {"enum": ["a", "b"]}}}}),
    tool("external_schema", "Has an output schema that refers to a web address.",
         outputSchema={"type": "object", "$ref": "https://example.com/schema.json"}),
    tool("needs_input", "Asks for more input during the call."),
    tool("expire_token", "Makes the access token invalid."),
    tool("expire_all", "Makes the access token and refresh token invalid."),
    tool("end_session", "Ends the MCP session (2025-11-25)."),
]

# Definitions that a model would have trouble with. They cannot be called.
UNCLEAR_TOOLS = [
    tool("tickets_search", "Search the support tickets by words in their text. Use tickets_get if you know the number.",
         {"text": {"type": "string", "description": "Words to look for"}}, ["text"], annotations={"readOnlyHint": True}),
    tool("tickets_get", "Get one of the support tickets if you know the number. Use tickets_search to look for words in the text.",
         {"number": {"type": "integer", "description": "Ticket number"}}, ["number"], annotations={"readOnlyHint": True}),
    tool("get_data", "Gets data.", {"id": {"type": "string"}, "options": {"type": "object"}}),
    {"name": "delete", "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}}},
    tool("ticketsGet", "Fetches a single ticket together with all of its comments and attachments.",
         {"number": {"type": "integer", "description": "Ticket number"}}, ["number"], annotations={"readOnlyHint": True}),
    tool("weekly report!", "Writes a summary of all tickets that were closed in the last seven days.",
         schema={"additionalProperties": False}),
    {"name": "users_find", "description": "Finds people by name or email address, for use as the owner of a ticket.",
     "inputSchema": None, "annotations": {"readOnlyHint": True}},
    tool("tickets_search", "A second tool with a name that is taken already."),
]

MARKDOWN = """# Weekly report

Everything is **fine**, see the [dashboard](https://example.com/).
This line follows a single line break.

1. First
2. Second
   - Nested

| Service | Uptime |
| - | - |
| api | 99.98% |
| web | 100% |

> Quoted text

```
make deploy
```"""

waiting = {}


def cancel(request_id):
    if request_id in waiting:
        waiting[request_id].set()


def png():
    """A 240 by 80 colour gradient."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + b"".join(bytes((x, 60 + y * 2, 200 - x // 2)) for x in range(240)) for y in range(80))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 240, 80, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def beep():
    """Half a second of 440 Hz."""
    file = io.BytesIO()
    with wave.open(file, "wb") as sound:
        sound.setnchannels(1)
        sound.setsampwidth(2)
        sound.setframerate(8000)
        sound.writeframes(b"".join(struct.pack("<h", int(8000 * math.sin(math.tau * 440 * i / 8000))) for i in range(4000)))
    return file.getvalue()


def text(value):
    return {"type": "text", "text": value}


def encode(data):
    return base64.b64encode(data).decode()


def check_headers(params, headers):
    """Mcp-Name and Mcp-Param-* must match the body."""
    def decoded(name):
        value = headers.get(name)
        if value and value.startswith("=?base64?") and value.endswith("?="):
            return base64.b64decode(value[9:-2]).decode()
        return value

    expected = {"Mcp-Name": params["name"]}
    if params["name"] == "sync_region":
        arguments = params["arguments"]
        options = arguments.get("options", {})
        expected.update({"Mcp-Param-Region": arguments.get("region"), "Mcp-Param-Count": options.get("count"),
                         "Mcp-Param-Force": options.get("force")})
    for name, value in expected.items():
        wanted = value if value is None or isinstance(value, str) else json.dumps(value)
        if decoded(name) != wanted:
            raise RPCError(-32020, f"Header mismatch: {name} is {decoded(name)!r}, expected {wanted!r}")


def call(name, arguments, request_id, version):
    if name in ("echo", "sync_region"):
        return {"content": [text(json.dumps(arguments, ensure_ascii=False))]}
    if name == "create_ticket":
        if not isinstance(arguments.get("title"), str):
            return {"content": [text("title must be a string")], "isError": True}
        return {"content": [text("Created ticket **WEB-142**")],
                "structuredContent": {"id": 142, "url": "https://tickets.example/142", "ticket": arguments}}
    if name == "showcase":
        return {"content": [
            text(MARKDOWN),
            text('{"zeta": 1.0, "alpha": [true, null, "x"]}'),
            {"type": "image", "mimeType": "image/png", "data": encode(png())},
            {"type": "audio", "mimeType": "audio/wav", "data": encode(beep())},
            {"type": "resource_link", "uri": "file:///reports/weekly.csv", "name": "weekly.csv", "description": "The numbers"},
            {"type": "resource", "resource": {"uri": "file:///notes.txt", "mimeType": "text/plain", "text": "Plain text\n  in a file"}},
            {"type": "resource", "resource": {"uri": "file:///data.zip", "mimeType": "application/zip", "blob": encode(b"not a zip")}},
        ]}
    if name == "tool_error":
        return {"content": [text("The database is on fire")], "isError": True}
    if name == "slow":
        waiting[request_id] = threading.Event()
        cancelled = waiting[request_id].wait(20)
        return {"content": [text("Cancelled" if cancelled else "Finally done")]}
    if name == "needs_input":
        if version == "2025-11-25":
            raise RPCError(-32042, "Open a web page first")
        return {"resultType": "input_required", "requestState": "opaque"}
    if name in ("wrong_output", "external_schema"):
        return {"content": [text("Done")], "structuredContent": {"id": "142", "tags": ["a", "c"], "extra": True}}
    if name in ("missing_output", "expire_token", "expire_all", "end_session"):
        return {"content": [text("Done")]}
    raise RPCError(-32602, f"Unknown tool: {name}")
