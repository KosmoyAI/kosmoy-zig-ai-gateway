"""Entry rules the gateway enforces when it compiles a runtime snapshot.

The gateway rejects the whole snapshot, and keeps serving its previous
generation, when a single entry fails one of these checks. They are ported
from the Zig sources below and must change together with them:

- ``gateway/src/provider/account.zig``: provider config shape and values;
- ``gateway/src/runtime/catalog.zig``: model names, MCP servers, header lines;
- ``gateway/src/runtime_state/registry.zig``: virtual gateway text fields;
- ``gateway/src/runtime_remote/root.zig``: collection bounds.

Write models call these checks so invalid input is rejected with 422, and the
snapshot builder calls them so a row written before a rule existed is omitted
instead of freezing every gateway. Each check raises ``ValueError`` with a
message that never echoes the checked value, which may be a secret.
"""

from collections.abc import Mapping

MAX_RUNTIME_RESOURCES = 4096
MAX_GATEWAY_CREDENTIALS = 256
MAX_MODEL_REMOTES = 16
MAX_MODEL_REMOTE_POSITION = 32767
MAX_MODEL_NAME_BYTES = 1024
MAX_MCP_NAME_BYTES = 256
MAX_GATEWAY_NAME_BYTES = 256
MAX_GATEWAY_ID_BYTES = 64
MAX_HEADER_LINE_BYTES = 1024
MAX_AZURE_RESOURCE_BYTES = 63

PROVIDER_CONFIG_KEYS: dict[str, tuple[str, ...]] = {
    "openai": ("api_key", "base_url"),
    "openai_compatible": ("api_key", "base_url"),
    "anthropic_compatible": ("api_key", "base_url"),
    "azure_openai": ("api_key", "resource_name", "deployment", "api_version"),
}

_ALPHANUMERIC = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
_UNRESERVED = _ALPHANUMERIC | frozenset("-._~")
_TOKEN = _ALPHANUMERIC | frozenset("!#$%&'*+-.^_`|~")
_HEX = frozenset("0123456789abcdefABCDEF")


def _utf8(value: str) -> bytes:
    try:
        return value.encode("utf-8")
    except UnicodeEncodeError:
        raise ValueError("must be valid UTF-8") from None


def _has_control(value: str) -> bool:
    """``std.ascii.isControl`` over UTF-8 bytes: only U+0000-U+001F and U+007F."""
    return any(ord(char) < 0x20 or ord(char) == 0x7F for char in value)


def check_text(value: str, max_bytes: int) -> None:
    """``registry.zig`` ``validateText``: 1..max UTF-8 bytes, no control characters."""
    size = len(_utf8(value))
    if size == 0:
        raise ValueError("must not be empty")
    if size > max_bytes:
        raise ValueError(f"must be at most {max_bytes} UTF-8 bytes")
    if _has_control(value):
        raise ValueError("must not contain control characters")


def check_model_name(value: str) -> None:
    """``catalog.zig`` ``addModel``: model and upstream names are at most 1024 UTF-8 bytes."""
    if len(_utf8(value)) > MAX_MODEL_NAME_BYTES:
        raise ValueError(f"must be at most {MAX_MODEL_NAME_BYTES} UTF-8 bytes")


def check_mcp_name(value: str) -> None:
    """``catalog.zig`` ``addMcp``: one URL path segment and one header value."""
    check_text(value, MAX_MCP_NAME_BYTES)
    if any(char in value for char in "/?#"):
        raise ValueError("must not contain '/', '?' or '#'")


def check_header_value(value: str) -> None:
    """``account.zig`` ``validateHeaderValue``: a non-empty secret without control bytes."""
    if not value:
        raise ValueError("must not be empty")
    if _has_control(value):
        raise ValueError("must not contain control characters")


def _find_any(text: str, chars: str, start: int) -> int:
    """``std.mem.findAnyPos``: the first index at or after ``start`` of any of ``chars``."""
    found = [index for index in (text.find(char, start) for char in chars) if index != -1]
    return min(found, default=len(text))


def _zig_parse_port(text: str) -> None:
    """``std.fmt.parseInt(u16, text, 10)`` as ``std.Uri.parse`` applies it to a port."""
    negative = text[:1] == "-"
    digits = text[1:] if text[:1] in ("+", "-") else text
    if not digits or digits[0] == "_" or digits[-1] == "_":
        raise ValueError("must have a valid port")
    digits = digits.replace("_", "")
    if not digits.isascii() or not digits.isdigit():
        raise ValueError("must have a valid port")
    value = int(digits)
    if (negative and value != 0) or value > 65535:
        raise ValueError("must have a valid port")


def check_http_url(value: str) -> None:
    """``account.zig`` ``validateBaseUrl`` and ``catalog.zig`` ``validateMcpUrl``.

    One absolute http(s) URL with a host and no userinfo, query or fragment,
    made of visible ASCII with well-formed percent escapes that decode to no
    control byte. The authority is split exactly as ``std.Uri.parse`` does.
    """
    if not value:
        raise ValueError("must not be empty")
    if any(ord(char) <= 0x20 or ord(char) >= 0x7F for char in value):
        raise ValueError("must contain only visible ASCII characters")
    index = value.find("%")
    while index != -1:
        escape = value[index + 1 : index + 3]
        if len(escape) != 2 or not set(escape) <= _HEX:
            raise ValueError("must contain only well-formed percent escapes")
        decoded = int(escape, 16)
        if decoded < 0x20 or decoded == 0x7F:
            raise ValueError("must not encode control characters")
        index = value.find("%", index + 3)

    scheme, separator, rest = value.partition(":")
    if not separator or scheme not in ("http", "https"):
        raise ValueError("must be an absolute http or https URL")
    if not rest.startswith("//"):
        raise ValueError("must include a host")
    authority_end = _find_any(rest, "/?#", 2)
    authority = rest[2:authority_end]
    if not authority:
        raise ValueError("must include a host")
    if "@" in authority:
        raise ValueError("must not include user information")
    if authority[0] == "]":
        raise ValueError("must include a valid host")
    host_end = len(authority)
    colon = authority.rfind(":")
    if authority[0] == "[":
        bracket = authority.rfind("]")
        if bracket == -1:
            raise ValueError("must include a valid host")
        host_end = bracket + 1
        if colon >= host_end:
            _zig_parse_port(authority[colon + 1 :])
            host_end = colon
    elif colon != -1:
        _zig_parse_port(authority[colon + 1 :])
        host_end = colon
    if host_end == 0:
        raise ValueError("must include a host")
    path_end = _find_any(rest, "?#", authority_end)
    if rest[path_end : path_end + 1] == "?":
        raise ValueError("must not include a query")
    if rest[path_end : path_end + 1] == "#":
        raise ValueError("must not include a fragment")


def check_header_line(value: str) -> None:
    """``catalog.zig`` ``isValidHeaderLineGrammar``: ``name: value`` in visible ASCII."""
    if not value:
        raise ValueError("must not be empty")
    if len(value) > MAX_HEADER_LINE_BYTES:
        raise ValueError(f"must be at most {MAX_HEADER_LINE_BYTES} bytes")
    if any(ord(char) < 0x20 or ord(char) > 0x7E for char in value):
        raise ValueError("must contain only visible ASCII characters and spaces")
    name, separator, _ = value.partition(":")
    if not separator:
        raise ValueError("must be a complete header line such as 'authorization: Bearer <key>'")
    if not name or not set(name) <= _TOKEN:
        raise ValueError("must start with a valid header name followed by ':'")


def check_azure_resource_name(value: str) -> None:
    """``account.zig`` ``validateAzureResource``: one DNS label."""
    if (
        not value
        or len(value) > MAX_AZURE_RESOURCE_BYTES
        or not set(value) <= _ALPHANUMERIC | {"-"}
        or value[0] == "-"
        or value[-1] == "-"
    ):
        raise ValueError(
            f"must be 1 to {MAX_AZURE_RESOURCE_BYTES} letters, digits or '-', "
            "starting and ending with a letter or digit"
        )


def check_azure_deployment(value: str) -> None:
    """``account.zig`` ``validateAzurePathComponent``: exactly one unescaped path segment."""
    if not value or value in (".", "..") or not set(value) <= _UNRESERVED:
        raise ValueError("must be letters, digits, '-', '.', '_' or '~' and not '.' or '..'")


def check_azure_api_version(value: str) -> None:
    """``account.zig`` ``validateAzureQueryComponent``: one unescaped query value."""
    if not value or not set(value) <= _UNRESERVED:
        raise ValueError("must be letters, digits, '-', '.', '_' or '~'")


_CONFIG_VALUE_CHECKS = {
    "api_key": check_header_value,
    "base_url": check_http_url,
    "resource_name": check_azure_resource_name,
    "deployment": check_azure_deployment,
    "api_version": check_azure_api_version,
}


def check_config_value(key: str, value: str) -> None:
    _CONFIG_VALUE_CHECKS[key](value)


def check_provider_config(kind: str, config: Mapping[str, object]) -> None:
    """``account.zig`` ``parseConfig``: exactly the keys of the kind, each a valid string."""
    expected = PROVIDER_CONFIG_KEYS.get(kind)
    if expected is None:
        raise ValueError("unsupported provider kind")
    missing = [key for key in expected if key not in config]
    if missing:
        raise ValueError(f"{kind} providers require {', '.join(missing)}")
    unexpected = sorted(key for key in config if key not in expected)
    if unexpected:
        raise ValueError(f"{kind} providers do not accept {', '.join(unexpected)}")
    for key in expected:
        value = config[key]
        if not isinstance(value, str):
            raise ValueError(f"{key} must be a string")
        try:
            check_config_value(key, value)
        except ValueError as error:
            raise ValueError(f"{key} {error}") from None
