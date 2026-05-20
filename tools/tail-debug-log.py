#!/usr/bin/env python3
"""
tail-debug-log.py — poll the NakedMirrorDebug iPhone's /logs endpoint and
mirror the live state to NakedMirrorDebug/logs/current.txt.

Run in a terminal tab during a hardware debug session. While it's running:
- The on-disk file `NakedMirrorDebug/logs/current.txt` always reflects the
  iPhone's latest log buffer (same format as the AirDrop export, including
  the App Version line).
- Newly-appended log lines are printed to stdout as they appear.
- A timestamped archive of each polled snapshot's first "starting" line
  is kept under `NakedMirrorDebug/logs/sessions/`.

Replaces the AirDrop-each-time loop so a Claude Code session can read
NakedMirrorDebug/logs/current.txt at any point and see the iPhone's
current state without user mediation.
"""

import argparse
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

DEFAULT_PORT = 7777
DEFAULT_INTERVAL = 2.0
CURRENT_FILENAME = "current.txt"
VERSION_RE = re.compile(r"^App Version: (?P<v>[\w.\-+]+) \(build (?P<b>[\w.\-+]+)\)")
START_RE = re.compile(r"NakedMirrorDebug v[\w.\-+]+ \(build [\w.\-+]+\) starting")


def fetch(url: str, timeout: float) -> str:
    with urllib.request.urlopen(url, timeout=timeout) as resp:
        return resp.read().decode("utf-8")


def diff_suffix(prev: str, curr: str) -> str:
    """Return the part of `curr` that's new vs `prev`. If `prev` isn't a
    prefix of `curr` (e.g., user tapped Reset on the device), return the
    full new buffer with a divider so the operator sees the discontinuity."""
    if not prev:
        return curr
    if curr.startswith(prev):
        return curr[len(prev):]
    return "\n<<RESET — iPhone buffer cleared / replaced>>\n" + curr


def session_filename(text: str) -> str:
    """Derive an archive filename from the polled snapshot's header."""
    m = VERSION_RE.search(text)
    version = m.group("v") if m else "unknown"
    return f"v{version}-{datetime.now().strftime('%Y%m%d-%H%M%S')}.txt"


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Poll the NakedMirrorDebug iPhone /logs endpoint and mirror to disk."
    )
    parser.add_argument("ip", help="iPhone IP on the LAN (e.g., 192.168.1.42)")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument(
        "--interval", type=float, default=DEFAULT_INTERVAL,
        help=f"seconds between polls (default: {DEFAULT_INTERVAL})",
    )
    parser.add_argument(
        "--out-dir", default=None,
        help="output directory (default: ../logs/ relative to this script)",
    )
    args = parser.parse_args()

    script_dir = Path(__file__).resolve().parent
    out_dir = Path(args.out_dir) if args.out_dir else script_dir.parent / "logs"
    sessions_dir = out_dir / "sessions"
    out_dir.mkdir(parents=True, exist_ok=True)
    sessions_dir.mkdir(parents=True, exist_ok=True)
    current_path = out_dir / CURRENT_FILENAME

    url = f"http://{args.ip}:{args.port}/logs"
    print(f"[tail-debug-log] polling {url} every {args.interval}s")
    print(f"[tail-debug-log] mirroring to {current_path}")
    print(f"[tail-debug-log] session archives in {sessions_dir}/")
    print("---")

    last_text = ""
    last_start_count = -1
    archived_for_current_session = False
    consecutive_failures = 0

    while True:
        try:
            text = fetch(url, timeout=max(args.interval, 5.0))
        except urllib.error.URLError as e:
            consecutive_failures += 1
            stamp = time.strftime("%H:%M:%S")
            reason = getattr(e, "reason", e)
            # Suppress repeated identical-reason warnings to one per 10 polls.
            if consecutive_failures == 1 or consecutive_failures % 10 == 0:
                print(f"[tail-debug-log] {stamp} UNREACHABLE ({reason}) "
                      f"[{consecutive_failures} consecutive]", file=sys.stderr)
            time.sleep(args.interval)
            continue
        except Exception as e:
            print(f"[tail-debug-log] {time.strftime('%H:%M:%S')} "
                  f"ERROR ({type(e).__name__}: {e})", file=sys.stderr)
            time.sleep(args.interval)
            continue

        if consecutive_failures > 0:
            print(f"[tail-debug-log] reconnected after {consecutive_failures} failures")
            consecutive_failures = 0

        # Detect a new session by counting "...starting" lines. When the
        # count increases, the iPhone app was relaunched or Reset → archive
        # the previous current.txt before overwriting.
        start_count = len(START_RE.findall(text))
        if start_count != last_start_count and last_start_count >= 0:
            if last_text and not archived_for_current_session:
                try:
                    (sessions_dir / session_filename(last_text)).write_text(
                        last_text, encoding="utf-8"
                    )
                except OSError as e:
                    print(f"[tail-debug-log] WARN: archive write failed: {e}",
                          file=sys.stderr)
            archived_for_current_session = False
        last_start_count = start_count

        tmp = current_path.with_suffix(".tmp")
        tmp.write_text(text, encoding="utf-8")
        tmp.replace(current_path)

        if text != last_text:
            suffix = diff_suffix(last_text, text)
            sys.stdout.write(suffix)
            sys.stdout.flush()
            last_text = text

        time.sleep(args.interval)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n[tail-debug-log] stopped")
        sys.exit(0)
