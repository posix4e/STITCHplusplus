"""`stitch write` for Lean: repro.lean, the StitchMain.lean of the harness package that calls each
stub directly (Stitch's call / callBails / reproMain)."""
import json
import math
import re
import shlex
import struct
from pathlib import Path

from ..standalone import read_plan
from . import comment_safe

FILENAME = "repro.lean"
SHIM = "the Stitch package"  # the harness package's own dependency (call / reproMain)
ASAN = "abort_on_error=1:detect_leaks=0:symbolize=1:allocator_may_return_null=1:handle_abort=1:detect_stack_use_after_return=0"


def install_shim(d: Path):
    pass


def _var_name(typ: str, node: int, out: int, n_out: int) -> str:
    base = re.sub(r"\W", "_", typ).strip("_") or "obj"
    if base[0].isdigit():
        base = "_" + base
    base = base[:1].lower() + base[1:]
    return f"{base}{node}" + (f"_{out}" if n_out > 1 else "")


def _bytes(b: bytes):
    return "⟨#[" + ", ".join(f"0x{c:02x}" for c in b) + "]⟩"


def lean_str(b: bytes):
    """The text the harness sees for these bytes: a string literal, or `Stitch.text` of the bytes
    when they are not valid UTF-8 (so invalid bytes are replaced exactly as in the fuzzer)."""
    try:
        s = b.decode("utf-8")
    except UnicodeDecodeError:
        return f"(text {_bytes(b)})"
    out = []
    for ch in s:
        c = ord(ch)
        if ch in '"\\':
            out.append("\\" + ch)
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif ch == "\r":
            out.append("\\r")
        elif c < 32 or c == 127:
            out.append(f"\\x{c:02x}")
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


def _float(d: str):
    try:
        v = float(d)
    except ValueError:
        v = math.nan
    if math.isnan(v):
        return "(0.0 / 0.0)"
    if math.isinf(v):
        return "(1.0 / 0.0)" if v > 0 else "(-1.0 / 0.0)"
    return f"(FFI.floatOfBits 0x{struct.unpack('<Q', struct.pack('<d', v))[0]:016x})"


def _literal(a, draws):
    k = a["kind"]
    b = bytes.fromhex(a.get("hex", ""))
    if k == "str":
        return f"⟨{lean_str(b)}⟩", None
    if k == "bytes":
        return f"⟨{_bytes(b)}⟩", None
    if k == "file":
        return f"(← FilePath.ofBytes {_bytes(b)})", None
    if k == "source":
        lines = "; ".join(f"{d.get('op')} -> {d.get('v', d.get('hex', ''))}" for d in draws)
        return f"(← Choices.replay {_bytes(b)})", (f"draws: {comment_safe(lines)[:300]}" if lines else None)
    if k == "value":
        return f"(← Val.replay {_bytes(b)})", comment_safe(f"{a.get('name', '?')} = {a.get('v')}")[:300]
    v = str(a.get("v", "0"))
    if k == "int" and not a.get("signed", True) and v.startswith("-"):
        v = str(int(v) & ((1 << (8 * int(a.get("size", 8)))) - 1))
    if k in ("range", "oneof"):
        return f"⟨{v}⟩", None
    if k == "bool":
        return ("true" if v in ("1", "true", "True") else "false"), None
    if k == "float":
        return _float(a.get("d", "0")), f"{a.get('name', '?')} = {a.get('d', '0')}"
    return (f"({v})" if v.startswith("-") else v), None


def write(p, plan: Path, header):
    calls, draws, done, skips, drops, ended = read_plan(plan)
    modules = []
    for f in sorted((p.root / "harness").rglob("*.lean")):
        rel = f.relative_to(p.root / "harness")
        if rel.parts[0] != "data":
            modules.append(".".join(rel.with_suffix("").parts))
    # argument names, from the manifest (objects and parameters each in their order)
    names = {}
    try:
        for e in json.loads((p.state_dir / "build" / "manifest.json").read_text())["endpoints"]:
            names[e["name"]] = ([x.get("name", "") for x in e.get("inputs", [])], [x.get("name", "") for x in e.get("params", [])])
    except (OSError, ValueError, KeyError):
        pass
    order = sorted(calls)
    crash_node = next((n for n in order if n not in done), None)
    vars_, body = {}, []
    for n in order:
        c = calls[n]
        d = done.get(n)
        status = "crash" if n == crash_node else d["status"]
        reason = (d or {}).get("reason", "")
        args, summ, si = [], [], 0
        obj_names, param_names = (list(x) for x in names.get(c["ep"], ([], [])))
        for a in c.get("args") or []:
            pool = obj_names if "obj" in a else param_names
            name = a.get("name") or (pool.pop(0) if pool else "")
            a = {**a, "name": name or "?"}
            if "obj" in a:
                v = vars_.get(tuple(a["obj"]))
                args.append(f"(← {v}.{'take' if a.get('take') else 'borrow'})" if v else '(panic! "missing object")')
                summ.append(f"{name}={v}")
            else:
                dr = draws.get(n, {}).get(si, []) if a["kind"] == "source" else []
                if a["kind"] == "source":
                    si += 1
                lit, comment = _literal(a, dr)
                if comment:
                    body.append(f"  -- {comment}")
                args.append(lit)
                summ.append(name)
        note = {"crash": "  <-- crashes here in the original run",
                "bail": f' (bailed in the original run: "{comment_safe(reason)}")'}.get(status, "")
        body.append(f"  -- #{n} {c['ep']}({', '.join(summ)}){note}")
        expr = " ".join([c["ep"], *args])
        expr = f"({expr})" if args else expr
        if status == "bail":
            body.append(f"  callBails {n} {json.dumps(c['ep'])} {expr}")
            continue
        types = c.get("outs", [])
        outs = (d or {}).get("outs", [])
        if types and len(types) == 1 and 0 in outs and status != "crash":
            v = _var_name(types[0], n, 0, 1)
            vars_[(n, 0)] = v
            body.append(f"  let {v} ← obj (← call {n} {json.dumps(c['ep'])} {expr})")
        elif len(types) > 1 and outs and status != "crash":
            r = f"r{n}"
            body.append(f"  let {r} ← call {n} {json.dumps(c['ep'])} {expr}")
            for k in outs:
                v = _var_name(types[k], n, k, len(types))
                vars_[(n, k)] = v
                body.append(f"  let {v} ← obj {r}.{k + 1}")
        else:
            body.append(f"  let _ ← call {n} {json.dumps(c['ep'])} {expr}")
        if status == "crash":
            break
    if crash_node is not None:
        body.append(f"  -- the original run crashed in call #{crash_node}; nothing after it ran")
    if not body:
        body.append("  pure ()")
    head = ["-- " + h if h else "--" for h in header]
    text = "\n".join(head + ["import Stitch", *[f"import {m}" for m in modules], "open Stitch", "",
                             "-- The program. Each call is one harness call with its arguments filled in;",
                             "-- the stubs are the harness's `endpoint` definitions.",
                             "def main : IO UInt32 := reproMain do", *body, ""])
    return text, {"calls": len(order), "crash_node": crash_node, "skipped": len(skips)}


def run_script(p, src_rel, timeout=60):
    pkg = "/project/.stitch/lean-build/pkg"
    return (f"cp {pkg}/StitchMain.lean /tmp/stitch-main.lean && cp {shlex.quote(src_rel)} {pkg}/StitchMain.lean && "
            f"(cd /project && stitch-lean-try >/tmp/build.log 2>&1); rc=$?; cp /tmp/stitch-main.lean {pkg}/StitchMain.lean; "
            f"[ $rc = 0 ] || {{ tail -n 80 /tmp/build.log >&2; exit 201; }}; echo '[repro] ---- run ----' >&2; "
            f"export ASAN_OPTIONS={ASAN} LEAN_ABORT_ON_PANIC=1; timeout {timeout} /tmp/stitch-try/worker")


def build_hint(src_rel):
    return "the StitchMain.lean of the harness package in .stitch/lean-build/pkg (stitch try builds and runs it)"
