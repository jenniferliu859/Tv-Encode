#!/usr/bin/env python3
"""CRF test + page polling.

  crf.py test   run quick CRF comparison/sample tests (stoppable from the page)
  crf.py poll   wait until the control page shows a CRF, write it to work/crf.txt

The control page is polled for text like  CRF=23.5  (or a bare number).
A CRF showing up on the page at any time (even mid-test) stops the tests.
"""
import json, os, re, subprocess, sys, time, urllib.request
from pathlib import Path

WORK = Path("work")
SRC, TMP = WORK / "src", WORK / "test"
CRF_FILE, BASE_FILE = WORK / "crf.txt", WORK / "baseline.txt"

PAGE = "https://ubiquitous-kulfi-0d2ac9.netlify.app/api/state"
TEST_CRFS = [c for c in re.split(r"[,\s]+", os.environ.get("TEST_CRFS", "23,24,25,26"))
             if re.fullmatch(r"\d+(\.\d+)?", c)]
SAMPLE_CRF = "21"
FRESH_ONLY = os.environ.get("FRESH_ONLY", "true") == "true"
DEFAULT_CRF = os.environ.get("DEFAULT_CRF", "23")
POLL_MIN = float(os.environ.get("POLL_MINUTES", "180"))
CHECK_EVERY = 20  # seconds between (silent) site checks

BASE = ""
LINES = []


class Stop(Exception):
    def __init__(self, crf):
        self.crf = crf


def _valid(v):
    return v is not None and re.fullmatch(r"\d+(\.\d+)?", str(v)) and float(v) <= 51


def fetch_state():
    """Return (crf_str or None, stop_bool). Silent: any error -> (None, False)."""
    try:
        req = urllib.request.Request(
            PAGE, headers={"User-Agent": "Mozilla/5.0", "Cache-Control": "no-cache"})
        body = urllib.request.urlopen(req, timeout=15).read().decode("utf-8", "replace")
    except Exception:
        return None, False
    try:
        d = json.loads(body)
        if isinstance(d, dict):
            crf = d.get("crf")
            return (str(crf) if _valid(crf) else None), bool(d.get("stop"))
    except ValueError:
        pass
    # fallback for plain-text pages: "CRF=23.5" or a bare number
    m = (re.search(r"crf\s*[=:]\s*(\d+(?:\.\d+)?)", body, re.I)
         or re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*", body))
    return (m.group(1) if m and _valid(m.group(1)) else None), False


def fetch_crf():
    return fetch_state()[0]


def check():
    """Return (new_crf or None, stop_requested)."""
    v, stop = fetch_state()
    new = v if v and (not FRESH_ONLY or v != BASE) else None
    return new, stop


def new_crf():
    return check()[0]


def run(cmd, log):
    """Run ffmpeg; check the page while it runs and abort if a CRF appears."""
    with open(log, "w") as lf:
        p = subprocess.Popen(cmd, stdout=lf, stderr=lf, stdin=subprocess.DEVNULL)
        last = time.time()
        while p.poll() is None:
            time.sleep(1)
            if time.time() - last >= CHECK_EVERY:
                last = time.time()
                v, stop = check()
                if v or stop:
                    p.terminate()
                    try:
                        p.wait(30)
                    except subprocess.TimeoutExpired:
                        p.kill()
                    raise Stop(v)  # v is None when stopped by the toggle
    return p.returncode


def duration(path):
    out = subprocess.check_output(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=noprint_wrappers=1:nokey=1", str(path)])
    return float(out.decode().strip())


def comparison(total):
    LINES.append("== Comparison (3 x 30s at 10/42/93%) ==")
    starts = [int(total * p / 100) for p in (10, 42, 93)]
    rates = {}
    for crf in TEST_CRFS:
        out = TMP / f"cmp_{crf}.mkv"
        cmd = ["ffmpeg", "-y", "-hide_banner", "-nostdin"]
        for t in starts:
            cmd += ["-ss", str(t), "-t", "30", "-i", str(SRC)]
        cmd += ["-filter_complex", "[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]",
                "-map", "[v]", "-c:v", "libx265", "-crf", crf, "-s", "1280x720", str(out)]
        t0 = time.time()
        rc = run(cmd, TMP / f"cmp_{crf}.log")
        secs = round(time.time() - t0)
        if rc == 0 and out.exists():
            kbps = round(out.stat().st_size * 8 / 1000 / duration(out), 1)
            rates[crf] = kbps
            LINES.append(f"CRF {crf}: {kbps} kb/s ({secs}s for ~90s of video)")
        else:
            rates[crf] = None
            LINES.append(f"CRF {crf}: FAILED (see {TMP}/cmp_{crf}.log)")
        out.unlink(missing_ok=True)
    LINES.extend(["", "Pair        | Down %  | Up %"])
    for a, b in zip(TEST_CRFS, TEST_CRFS[1:]):
        if rates.get(a) and rates.get(b):
            down = (rates[a] - rates[b]) / rates[a] * 100
            up = (rates[a] - rates[b]) / rates[b] * 100
            LINES.append(f"{a} -> {b}   | {down:6.2f}  | {up:6.2f}")
        else:
            LINES.append(f"{a} -> {b}   | data missing")


def sample(total):
    LINES.extend(["", f"== Sample (10s every 60s, CRF {SAMPLE_CRF}) =="])
    clip, step = 10, 60
    args, labels, n, pos, covered = [], "", 0, 0, 0
    while pos < total:
        args += ["-ss", str(pos), "-t", str(clip), "-i", str(SRC)]
        labels += f"[{n}:v]"
        covered += min(clip, total - pos)
        pos += step
        n += 1
    out = TMP / "sample.mkv"
    cmd = ["ffmpeg", "-y", "-hide_banner", "-nostdin", *args,
           "-filter_complex", f"{labels}concat=n={n}:v=1:a=0[v]",
           "-map", "[v]", "-c:v", "libx265",
           "-crf", SAMPLE_CRF, "-s", "1280x720", "-an", str(out)]
    t0 = time.time()
    rc = run(cmd, TMP / "sample.log")
    secs = round(time.time() - t0)
    if rc != 0 or not out.exists():
        LINES.append("SAMPLE FAILED")
        return
    mb = round(out.stat().st_size / 1e6, 1)
    kbps = round(out.stat().st_size * 8 / 1000 / duration(out), 1)
    out.unlink(missing_ok=True)
    est = round(secs * total / covered)
    LINES.extend([f"{n} clips, {covered}s of video, {secs}s to encode",
              f"Sample size {mb} MB, {kbps} kb/s at CRF {SAMPLE_CRF}",
              f"Est. full encode time at these settings: ~{est}s "
              f"(~{est / 60:.0f} min) on {os.cpu_count()} cores"])


def report():
    text = "\n".join(LINES)
    print("\n" + text, flush=True)
    if TMP.exists():
        (TMP / "summary.txt").write_text(text)
    summ = os.environ.get("GITHUB_STEP_SUMMARY")
    if summ:
        with open(summ, "a") as f:
            f.write("### CRF test results\n```\n" + text + "\n```\n")


def test_mode():
    TMP.mkdir(parents=True, exist_ok=True)
    v, stop = check()
    if v:  # CRF already set on the site -> skip the tests entirely
        CRF_FILE.write_text(v)
        LINES.append(f"CRF {v} already on site - skipping tests")
        report()
        return
    if stop:
        LINES.append("Stop-test toggle is on - skipping tests")
        report()
        return
    total = duration(SRC)
    LINES.append(f"Length: {round(total)}s")
    LINES.append(f"Site baseline (ignored): {BASE or 'none'}" if FRESH_ONLY else "")
    LINES.append("")
    try:
        comparison(total)
        sample(total)
    except Stop as s:
        if s.crf:
            CRF_FILE.write_text(s.crf)
            LINES.append(f"\nTESTS STOPPED EARLY - CRF {s.crf} received from site")
        else:
            LINES.append("\nTESTS STOPPED EARLY - stop toggle on the site")
    except Exception as e:
        LINES.append(f"\nTest error: {e}")
    report()


def poll_mode():
    if CRF_FILE.exists():
        print(f"CRF {CRF_FILE.read_text()} already chosen, skipping wait.")
        return
    print(f"Waiting up to {POLL_MIN:.0f} min for a CRF at the control page "
          f"(baseline ignored: {BASE or 'none'})", flush=True)
    deadline = time.time() + POLL_MIN * 60
    while time.time() < deadline:
        v = new_crf()
        if v:
            CRF_FILE.write_text(v)
            print(f"Got CRF {v} from page", flush=True)
            return
        time.sleep(CHECK_EVERY)
    CRF_FILE.write_text(DEFAULT_CRF)
    print(f"Timed out - falling back to default CRF {DEFAULT_CRF}", flush=True)


if __name__ == "__main__":
    WORK.mkdir(exist_ok=True)
    if not BASE_FILE.exists():
        BASE_FILE.write_text(fetch_crf() or "")
    BASE = BASE_FILE.read_text().strip()
    {"test": test_mode, "poll": poll_mode}[sys.argv[1]]()
