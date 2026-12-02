#!/usr/bin/env python3
"""Exercise the installed cmux renderer in a stock OMP 19 TUI, without a model turn.

Run: python3 tests/test_omp_inline_math.py --cli /path/to/cmux --omp /opt/homebrew/bin/omp
Only the cmux math preparer is a fixture; terminal bytes come from OMP's real Markdown renderer.
"""
import argparse
from collections import Counter
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
import uuid


MIXED = "抛硬币时$x$表示正面，不表示正态分布。" + "每次结果只有零和一，" * 5 + "$x$表示第几次正面，行末内容完整。"


SOURCE = r"""Lead $x$ and \(x\)\(x\) end.

`literal $code$`, \$5 and $20 or $30.

> Tinted $q$ tail.

Legacy $z$ remains.

- $$d$$

> \[
> e
> \]

~~~tex
$fenced$
~~~

""" + MIXED + "\n\n" + "a" * 84 + "$w$.\n\nUnfinished $tail"


# Independent Kitty protocol values: diacritics 0, 1, 2 and 0x5a.
MARKS = "\u0305\u030d\u030e"
PLACEHOLDER = "\u2800"
IDS = {"x": 0x5a001234, "q": 0x5a003456, "d": 0x5a005678, "e": 0x5a006789, "w": 0x5a007ffe,
       "z": 7}  # Invalid host ID: keep the stock text fallback.


def box_row(tex, row, narrow):
    identifier = IDS[tex] + narrow
    selectors = "".join(chr(0xE0100 + int(c, 16)) for c in f"{identifier:08x}")
    return "".join(PLACEHOLDER + MARKS[row] + col + "\u073a" + selectors for col in MARKS)


# OMP emits complete rows, either newline-separated or positioned by CUP.
# Keep those writes and their SGR colors, rather than searching stripped PTY
# bytes (which silently joins unrelated rows and hides color leaks).
TOKENS = re.compile(r"\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|[P_^X][^\x1b]*\x1b\\|\[[0-?]*[ -/]*[@-~]|.)|[\r\n]|[^\x00-\x1f]+")


def foreground(parameters, color):
    fields = iter(int(v or 0) for v in parameters.split(";"))
    for n in fields:
        if n in (0, 39):
            color = None
        elif 30 <= n <= 37 or 90 <= n <= 97:
            color = (n,)
        elif n in (38, 48, 58):
            mode = next(fields, None)
            values = tuple(next(fields, None) for _ in range({2: 3, 5: 1}.get(mode, 0)))
            if n == 38:
                color = (mode, *values)
    return color


def painted_rows(raw):
    rows, text, colors = [], [], []
    y, fg = 1, None
    for token in TOKENS.findall(raw.decode("utf-8", errors="replace")):
        if token[0] >= " ":
            text.append(token)
            colors.extend([fg] * len(token))
            continue
        if token.startswith("\x1b[") and token[-1] == "m":
            if re.fullmatch(r"[\d;]*", token[2:-1]):
                fg = foreground(token[2:-1], fg)
            continue
        if token not in ("\r", "\n") and not (token.startswith("\x1b[") and token[-1] in "HfABEFGd"):
            continue
        if text:
            rows.append((y, "".join(text), colors))
            text, colors = [], []
        if token == "\n":
            y += 1
        elif token.startswith("\x1b["):
            n = int(token[2:-1].split(";")[0] or 1)
            if token[-1] in "Hfd":
                y = n
            elif token[-1] in "AF":
                y -= n
            elif token[-1] in "BE":
                y += n
    if text:
        rows.append((y, "".join(text), colors))
    return rows


def check_layout(raw, narrow):
    rows = painted_rows(raw)

    def writes(needle):
        return [(y, line.index(needle)) for y, line, _ in rows if needle in line]

    x = box_row("x", 0, narrow)
    # Strip only our fixture's complete cell encodings. Any raw Kitty marker,
    # clipped cell, lost character, or repeated continuation breaks the match.
    marks = [x[i:i + 12] for i in range(0, len(x), 12)]
    compact = []
    for y, line, _ in rows:
        for mark in marks:
            line = line.replace(mark, "@")
        compact.append((y, line.strip()))
    expected = MIXED.replace("$x$", "@@@")
    limit = 64 if narrow else 88
    for i, (y, line) in enumerate(compact):
        if not line.startswith("抛硬币时@@@"):
            continue
        paragraph = ""
        for j, (actual_y, part) in enumerate(compact[i:]):
            if actual_y != y + j or not expected.startswith(paragraph + part):
                break
            width = sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in part)
            assert width <= limit, f"OMP emitted {width} cells in one {limit}-column row"
            paragraph += part
            if paragraph == expected:
                break
        if paragraph == expected:
            break
    else:
        raise AssertionError("Incomplete wrapped Chinese paragraph or broken formula cells")
    for run in (f"Lead {x} and {x}{x} end.", f"Tinted {box_row('q', 0, narrow)} tail."):
        # The whole run, including the first word following the formula, must
        # retain its surrounding prose color. The quoted text is theme-colored.
        colors = [cs[i:i + len(run)] for _, line, cs in rows if (i := line.find(run)) >= 0]
        assert colors, f"Missing inline placement in {run[:6]!r}"
        for sample in colors:
            assert len(set(sample)) == 1, f"Color bleed in {run[:6]!r}: {set(sample)}"
            if run.startswith("Tinted"):
                assert sample[0] is not None, "Expected OMP's styled blockquote foreground"
    for tex in ("d", "e"):
        top = writes(box_row(tex, 0, narrow))
        bottom = writes(box_row(tex, 1, narrow))
        assert any((y + 1, col) in bottom for y, col in top), (tex, top, bottom)
    w = box_row("w", 0, narrow) + "."
    assert any(w in line and ("a" in line[:line.index(w)]) == bool(narrow) for _, line, _ in rows), "Wrong attached formula wrap"
    legacy = [line for _, line, _ in rows if "Legacy " in line and " remains." in line]
    assert legacy and all("Legacy z remains." in line for line in legacy), "Invalid host ID displaced source"
    for literal in ("literal $code$", "$5 and $20 or $30.", "$fenced$", "Unfinished $tail"):
        assert writes(literal), f"Protected text changed: {literal!r}"


def read_until(master, check):
    output = bytearray()
    failure = "No OMP output"
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        if not select.select([master], [], [], 0.2)[0]:
            continue
        chunk = os.read(master, 65536)
        if not chunk:
            break
        output.extend(chunk)
        try:
            check(output)
        except AssertionError as error:
            failure = str(error)
        else:
            return
    raise AssertionError(f"{failure}; terminal tail: {bytes(output[-1500:])!r}")


def winsize(fd, columns):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 55, columns, 0, 0))


@contextmanager
def restored_omp(omp, session, env):
    pid, master = pty.fork()
    if pid == 0:
        winsize(1, 88)
        os.chdir(session.parent)
        os.execve(omp, [omp, "--offline", "--no-tools", "--no-skills", "--no-rules", "--model",
                        "offline-math/fixture", "--session", str(session)], env)
    try:
        yield master
    finally:
        os.close(master)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)


def check(omp, cli, root):
    agent = root / ".omp" / "agent"
    agent.mkdir(parents=True)
    (agent / "config.yml").write_text("extensionRenderers:\n  assistantText: true\nupdate:\n  auto: false\n")
    # A known model can be restored on machines without provider credentials or a catalog cache.
    (agent / "models.yml").write_text("""providers:
  offline-math:
    baseUrl: http://127.0.0.1:1/v1
    apiKey: unused-fixture
    api: openai-completions
    models:
      - id: fixture
        name: Offline math fixture
        reasoning: false
        input: [text]
        contextWindow: 8192
        maxTokens: 1024
""")
    surface = str(uuid.uuid4())
    shim = root / "cmux-fixture"
    shim.write_text(f"#!{sys.executable}\nids = {IDS!r}\n" + '''import json, os, sys
if sys.argv[1:3] == ["rpc", "surface.math.prepare"]:
    p = json.loads(sys.argv[3]); tex = p["tex"].strip()
    with open(os.environ["REQUESTS"], "a") as file: print(json.dumps(p), file=file)
    identifier = ids[tex] + int(p["max_columns"] < 70)
    print(json.dumps({"id": identifier, "columns": 3, "rows": 2 if p["display"] else 1}))
''')
    shim.chmod(0o755)
    requests = root / "requests.jsonl"
    env = dict(PATH=os.environ["PATH"], LANG="en_US.UTF-8", HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root),
               TMP=str(root), TEMP=str(root), XDG_CACHE_HOME=str(root / "cache"),
               XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
               BUN_RUNTIME_TRANSPILER_CACHE_PATH=str(root / "bun-cache"), TERM="xterm-ghostty", TERM_PROGRAM="ghostty",
               COLORTERM="truecolor", OMP_AGENT_DIR=str(agent), CMUX_SURFACE_ID=surface, CMUX_INLINE_MATH="3",
               CMUX_OMP_CMUX_BIN=str(shim), REQUESTS=str(requests))
    subprocess.run([cli, "hooks", "omp", "install", "--yes"], env=env, cwd=root, check=True)
    when = "2026-01-01T00:00:00.000Z"
    usage = dict(input=3, output=4, cacheRead=0, cacheWrite=0, totalTokens=7,
                 cost=dict(input=0, output=0, cacheRead=0, cacheWrite=0, total=0))
    session = root / "math.jsonl"
    messages = [dict(role="user", content=[dict(type="text", text="Example")], timestamp=1000),
                dict(role="assistant", api="openai-completions", model="fixture", provider="offline-math",
                     stopReason="stop", usage=usage, timestamp=1001, content=[dict(type="text", text=SOURCE)])]
    entries = [dict(type="session", version=3, id=str(uuid.uuid4()), cwd=str(root), timestamp=when)]
    for index, message in enumerate(messages):
        entries.append(dict(type="message", id=f"msg{index}", parentId="msg0" if index else None,
                            timestamp=when, message=message))
    session.write_text("".join(json.dumps(entry) + "\n" for entry in entries))
    with restored_omp(omp, session, dict(env, CMUX_INLINE_MATH="2")) as master:
        def check_fallback(raw):
            lines = [line for _, line, _ in painted_rows(raw)]
            assert any("Lead x and xx end." in line for line in lines), "Missing older-host text fallback"
            assert PLACEHOLDER.encode() not in raw, "Unexpected formula reservation on an older host"
        read_until(master, check_fallback)
        winsize(master, 64)
        read_until(master, check_fallback)
    assert not requests.exists(), "An older host must not receive formula requests"

    with restored_omp(omp, session, env) as master:
        read_until(master, lambda raw: check_layout(raw, 0))
        winsize(master, 64)
        read_until(master, lambda raw: check_layout(raw, 1))
    calls = [json.loads(line) for line in requests.read_text().splitlines()]
    assert all(call["surface_id"] == surface and call["protocol_version"] == 3 for call in calls), calls
    shapes = Counter((call["tex"].strip(), call["display"]) for call in calls)
    assert shapes == {(tex, tex in ("d", "e")): 2 for tex in IDS}, shapes
    for tex, display in shapes:
        widths = [call["max_columns"] for call in calls if call["tex"].strip() == tex and call["display"] == display]
        assert widths[0] - widths[1] == 24, widths
    restored = [json.loads(line) for line in session.read_text().splitlines()]
    assert messages[1] in [entry.get("message") for entry in restored], "Display transform changed saved history"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--omp", default="/opt/homebrew/bin/omp")
    parser.add_argument("--cli", required=True)
    args = parser.parse_args()
    base = Path(__file__).resolve().parents[1] / "tmp"
    base.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="omp-inline-math-", dir=base) as tmp:
        check(str(Path(args.omp).resolve()), str(Path(args.cli).resolve()), Path(tmp))
    print("PASS: stock OMP wrapped complete CJK/formula paragraphs at 88 and 64 columns, preserved styles and source, and fell back on the older host")
