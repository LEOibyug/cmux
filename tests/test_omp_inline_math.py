#!/usr/bin/env python3
"""Exercise the installed cmux renderer in a stock OMP 19 TUI, without a model turn.

Run: python3 tests/test_omp_inline_math.py --cli /path/to/cmux --omp /opt/homebrew/bin/omp
Only the cmux math preparer is a fixture; terminal bytes come from OMP's real Markdown renderer.
"""
import argparse
from collections import Counter
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import uuid


SOURCE = r"""Lead $x$ and \(x\) end; `literal $code$`, \$5 and $20 or $30.

- $$d$$

> \[
> e
> \]

~~~tex
$fenced$
~~~

""" + "a" * 84 + "$w$.\n\nUnfinished $tail"


def row(identifier, index):
    # Wire contract: one braille blank, ten supplementary VSs, then remaining cells.
    return ("\u2800" + "".join(chr(0xE0100 + int(c, 16)) for c in f"{identifier:08x}{index:02x}")
            + "\u2800" * 2).encode()


def winsize(fd, columns):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 55, columns, 0, 0))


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
    shim.write_text(f"#!{sys.executable}\n" + '''import json, os, sys
if sys.argv[1:3] == ["rpc", "surface.math.prepare"]:
    p = json.loads(sys.argv[3]); tex = p["tex"].strip()
    with open(os.environ["REQUESTS"], "a") as file: print(json.dumps(p), file=file)
    identifier = {"x": 0x1234abcd, "d": 0xabcdef12, "e": 0xff00aa11, "w": 0xcafecafe}[tex] + int(p["max_columns"] < 70)
    print(json.dumps({"id": identifier, "columns": 3, "rows": 2 if p["display"] else 1}))
''')
    shim.chmod(0o755)
    requests = root / "requests.jsonl"
    env = dict(PATH=os.environ["PATH"], LANG="en_US.UTF-8", HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root),
               TMP=str(root), TEMP=str(root), XDG_CACHE_HOME=str(root / "cache"),
               XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
               BUN_RUNTIME_TRANSPILER_CACHE_PATH=str(root / "bun-cache"), TERM="xterm-256color",
               OMP_AGENT_DIR=str(agent), CMUX_SURFACE_ID=surface, CMUX_INLINE_MATH="1",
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
    pid, master = pty.fork()
    if pid == 0:
        winsize(1, 88)
        os.chdir(root)
        os.execve(omp, [omp, "--offline", "--no-tools", "--no-skills", "--no-rules", "--model",
                        "offline-math/fixture", "--session", str(session)], env)
    try:
        def read_boxes(narrow):
            output = bytearray()
            expected = [row(identifier + narrow, index) for identifier, rows in
                        [(0x1234abcd, 1), (0xabcdef12, 2), (0xff00aa11, 2), (0xcafecafe, 1)] for index in range(rows)]
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline and not all(anchor in output for anchor in expected):
                if select.select([master], [], [], 0.2)[0]:
                    chunk = os.read(master, 65536)
                    if not chunk:
                        break
                    output.extend(chunk)
            missing = [expected.index(anchor) for anchor in expected if anchor not in output]
            assert not missing, f"Missing OMP anchor rows {missing}; terminal tail: {bytes(output[-2000:])!r}"

        read_boxes(0)
        winsize(master, 64)
        read_boxes(1)
        calls = [json.loads(line) for line in requests.read_text().splitlines()]
        assert all(call["surface_id"] == surface for call in calls), calls
        shapes = Counter((call["tex"].strip(), call["display"]) for call in calls)
        assert shapes == {("x", False): 2, ("d", True): 2, ("e", True): 2, ("w", False): 2}, shapes
        for tex, display in shapes:
            widths = [call["max_columns"] for call in calls if call["tex"].strip() == tex and call["display"] == display]
            assert widths[0] - widths[1] == 24, widths
        restored = [json.loads(line) for line in session.read_text().splitlines()]
        assert messages[1] in [entry.get("message") for entry in restored], "Display transform changed saved history"
    finally:
        os.close(master)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--omp", default="/opt/homebrew/bin/omp")
    parser.add_argument("--cli", required=True)
    args = parser.parse_args()
    base = Path(__file__).resolve().parents[1] / "tmp"
    base.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="omp-inline-math-", dir=base) as tmp:
        check(str(Path(args.omp).resolve()), str(Path(args.cli).resolve()), Path(tmp))
    print("PASS: stock OMP restored math, protected source, deduplicated and reflowed anchors")
