"""Shared strict policy loader and cross-table validator (C09, F06, F18, H10).

Reads `config/agent-contract.tsv` and `config/cli-routes.tsv` via O_NOFOLLOW
regular-file descriptors with size bounds, rejecting duplicates, malformed rows,
orphan routes, and access-mode mismatches (e.g., review_cli assigned `full`).

CLI usage:
  python3 -I -B hooks/lib/py/policy.py --check <fleet_root>
"""
import os
import re
import stat
import sys

MAX_POLICY_BYTES = 1024 * 1024
ROLE_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*$")
VALID_FLAGS = frozenset({"review_only", "review_cli", "mutator", "executor", "orchestrator"})
VALID_BACKENDS = frozenset({"agy", "codex", "grok"})
VALID_ACCESS_MODES = frozenset({"readonly", "full"})
MODEL_TOKEN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/-]*$")
TOOL_TOKEN_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*$")


class PolicyError(Exception):
    def __init__(self, rule, message):
        super().__init__(message)
        self.rule = rule
        self.message = message


def _read_regular_policy_lines(path, missing_rule):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        raise PolicyError(missing_rule, f"cannot open policy file {path} ({exc})")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise PolicyError(missing_rule, f"policy file is not a regular file: {path}")
        if st.st_size > MAX_POLICY_BYTES:
            raise PolicyError("contract-invalid", f"policy file exceeds {MAX_POLICY_BYTES} bytes: {path}")
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_POLICY_BYTES:
                raise PolicyError("contract-invalid", f"policy file exceeds {MAX_POLICY_BYTES} bytes: {path}")
            chunks.append(chunk)
    except OSError as exc:
        raise PolicyError(missing_rule, f"cannot read policy file {path} ({exc})")
    finally:
        os.close(fd)

    raw = b"".join(chunks)
    if b"\x00" in raw:
        raise PolicyError("contract-invalid", f"NUL byte in policy file: {path}")
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise PolicyError("contract-invalid", f"policy file is not valid UTF-8: {path}")
    return text.splitlines()


def load_contract(contract_path):
    """Parse and validate all rows of config/agent-contract.tsv."""
    lines = _read_regular_policy_lines(contract_path, "contract-missing")
    rows = {}
    for lineno, raw in enumerate(lines, 1):
        line = raw.rstrip("\r\n")
        stripped = line.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        fields = line.split("|")
        if len(fields) != 5:
            raise PolicyError(
                "contract-invalid",
                f"malformed contract row at line {lineno} (expected 5 fields)",
            )
        name, tools_raw, model, statuses_raw, flag = fields
        if not name or not ROLE_NAME_RE.match(name):
            raise PolicyError(
                "contract-invalid",
                f"invalid role name at line {lineno}: {name!r}",
            )
        if not flag:
            raise PolicyError(
                "contract-incomplete",
                f"empty policy flag for role {name} at line {lineno}",
            )
        if flag not in VALID_FLAGS:
            raise PolicyError(
                "contract-invalid",
                f"invalid policy flag {flag!r} for role {name} at line {lineno}",
            )
        if not tools_raw.strip():
            raise PolicyError(
                "contract-incomplete",
                f"empty tools field for role {name} at line {lineno}",
            )
        tools = [t.strip() for t in tools_raw.split(",")]
        if not tools or any(not t or not TOOL_TOKEN_RE.match(t) for t in tools):
            raise PolicyError(
                "contract-invalid",
                f"invalid tools field for role {name} at line {lineno}",
            )
        if len(set(tools)) != len(tools):
            raise PolicyError(
                "contract-invalid",
                f"duplicate tool in contract row for role {name} at line {lineno}",
            )
        if flag == "review_only" and any(t in ("Bash", "Write", "Edit") for t in tools):
            raise PolicyError(
                "contract-invalid",
                f"review_only role {name} must not declare Bash/Write/Edit (got {tools})",
            )
        if flag == "review_cli" and ("Bash" not in tools or "Write" in tools or "Edit" in tools):
            raise PolicyError(
                "contract-invalid",
                f"review_cli role {name} tools violate F06 contract: {tools}",
            )
        if not model or not MODEL_TOKEN_RE.match(model):
            raise PolicyError(
                "contract-invalid",
                f"invalid model field for role {name} at line {lineno}",
            )
        statuses = [s.strip() for s in statuses_raw.split(";")]
        if not statuses or any(not s for s in statuses):
            raise PolicyError(
                "contract-invalid",
                f"invalid domain status set for role {name} at line {lineno}",
            )
        if name in rows:
            raise PolicyError(
                "contract-invalid",
                f"duplicate contract row for role {name} at line {lineno}",
            )
        rows[name] = {
            "tools": tools,
            "tools_raw": tools_raw,
            "model": model,
            "statuses": statuses,
            "flag": flag,
        }
    if not rows:
        raise PolicyError("contract-unusable", "fleet contract has no usable rows")
    return rows


def load_routes(routes_path, contract=None):
    """Parse and validate config/cli-routes.tsv, optionally cross-checking contract."""
    lines = _read_regular_policy_lines(routes_path, "routes-missing")
    routes = {}
    for lineno, raw in enumerate(lines, 1):
        line = raw.rstrip("\r\n")
        stripped = line.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        fields = line.split("|")
        if len(fields) != 3 or not all(fields):
            raise PolicyError(
                "policy-mismatch",
                f"malformed route row at line {lineno} (expected 3 non-empty fields)",
            )
        role, access_mode, chain_str = fields
        if not ROLE_NAME_RE.match(role):
            raise PolicyError(
                "policy-mismatch",
                f"invalid role name in route table at line {lineno}: {role!r}",
            )
        if access_mode not in VALID_ACCESS_MODES:
            raise PolicyError(
                "policy-mismatch",
                f"invalid access_mode {access_mode!r} for role {role} at line {lineno}",
            )
        if role in routes:
            raise PolicyError(
                "policy-mismatch",
                f"duplicate route row for role {role} at line {lineno}",
            )
        chain = []
        for item in chain_str.split(","):
            backend, sep, model = item.partition(":")
            if not sep or backend not in VALID_BACKENDS or not model or not MODEL_TOKEN_RE.match(model):
                raise PolicyError(
                    "policy-mismatch",
                    f"invalid chain entry {item!r} for role {role} at line {lineno}",
                )
            chain.append((backend, model))
        if not chain:
            raise PolicyError(
                "policy-mismatch",
                f"empty route chain for role {role} at line {lineno}",
            )

        if contract is not None:
            if role not in contract:
                raise PolicyError(
                    "policy-mismatch",
                    f"route role {role} has no entry in agent-contract.tsv",
                )
            entry = contract[role]
            flag = entry["flag"]
            tools = entry["tools"]
            if flag == "review_cli":
                if access_mode != "readonly":
                    raise PolicyError(
                        "policy-mismatch",
                        f"review_cli role {role} must have access_mode=readonly (got {access_mode})",
                    )
                if "Bash" not in tools or "Write" in tools or "Edit" in tools:
                    raise PolicyError(
                        "policy-mismatch",
                        f"review_cli role {role} tools violate F06 contract: {tools}",
                    )
            elif flag == "review_only":
                raise PolicyError(
                    "policy-mismatch",
                    f"review_only role {role} must not have an external CLI route",
                )

        routes[role] = (access_mode, chain)

    if contract is not None:
        if not routes:
            raise PolicyError("policy-mismatch", "route table has no usable routes")
        for role, entry in contract.items():
            if entry["flag"] in ("review_cli", "executor", "orchestrator") and role not in routes:
                raise PolicyError(
                    "policy-mismatch",
                    f"role {role} ({entry['flag']}) is missing an entry in cli-routes.tsv",
                )

    return routes


def load_fleet_policy(fleet_root):
    fleet_real = os.path.realpath(fleet_root)
    contract_path = os.path.join(fleet_real, "config", "agent-contract.tsv")
    routes_path = os.path.join(fleet_real, "config", "cli-routes.tsv")
    contract = load_contract(contract_path)
    routes = load_routes(routes_path, contract=contract)
    return contract, routes


def main(argv=None):
    args = sys.argv[1:] if argv is None else list(argv)
    if len(args) == 2 and args[0] == "--check" and args[1]:
        try:
            contract, routes = load_fleet_policy(args[1])
        except PolicyError as exc:
            sys.stderr.write(f"policy check FAIL ({exc.rule}): {exc.message}\n")
            return 2
        sys.stdout.write(
            f"policy check OK: {len(contract)} roles, {len(routes)} routes\n"
        )
        return 0
    sys.stderr.write("usage: policy.py --check <fleet_root>\n")
    return 2


if __name__ == "__main__":
    sys.exit(main())
