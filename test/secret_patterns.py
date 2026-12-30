"""Credential-name and token matching for archive scanners."""

from pathlib import PurePosixPath
import re


CREDENTIAL_NAMES = (
    'keys.json',
    'auth.json',
    'credentials.json',
    '.credentials.json',
    'mcp-auth.json',
    'api-key',
    'oauth_creds.json',
    'google_accounts.json',
    'hosts.yml',
    '.env',
    '.netrc',
    '.npmrc',
    'id_rsa',
    'id_ed25519',
    'antigravity-oauth-token',
    'plugin-secrets.json',
    'credential-user-scope',
)
# WHY: token shapes use the providers' real formats and must not follow a token character, because
# bare prefixes such as "sk-" and "gho_" occur all over concatenated strings in vendor binaries. The
# left boundary is checked in code: a leading lookbehind makes `re` try every offset of a binary.
TOKEN_CHARS = frozenset(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
SECRET_PATTERNS = tuple((name, re.compile(pattern), frozenset(before)) for name, pattern, before in (
    ("anthropic-key", rb"sk-ant-[A-Za-z0-9_-]{20,}", TOKEN_CHARS),
    ("openai-key", rb"sk-(?!ant-)(?:proj-|svcacct-|admin-)?[A-Za-z0-9_-]{40,}", TOKEN_CHARS),
    ("github-token", rb"gh[pousr]_[A-Za-z0-9]{36}(?![A-Za-z0-9_])", TOKEN_CHARS - {ord("-")}),
    ("github-pat", rb"github_pat_[A-Za-z0-9]{22}_[A-Za-z0-9]{59}(?![A-Za-z0-9_])", TOKEN_CHARS - {ord("-")}),
    ("slack-token", rb"xox[abprs]-[A-Za-z0-9-]{20,}", TOKEN_CHARS),
    ("aws-access-key", rb"AKIA(?!IOSFODNN7EXAMPLE)[0-9A-Z]{16}(?![A-Za-z0-9/+])",
     (TOKEN_CHARS - {ord("_"), ord("-")}) | set(b"/+")),
    ("google-api-key", rb"AIza[0-9A-Za-z_-]{35}(?![0-9A-Za-z_-])", TOKEN_CHARS),
    ("private-key", rb"-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----\r?\n[A-Za-z0-9+/=]{40,}", ()),
))


def secret_findings(content):
    """Names of token patterns found in `content` (bytes); never the matched values."""
    return sorted({name for name, pattern, before in SECRET_PATTERNS
                   if any(m.start() == 0 or content[m.start() - 1] not in before for m in pattern.finditer(content))})


def credential_name(name):
    basename = PurePosixPath(name).name
    return basename in CREDENTIAL_NAMES or basename.startswith(".env.")
