#!/usr/bin/env python3
"""SABnzbd post-processing script for the "audiobooks" category.

AudioBookRequest (ABR) picks a release and Prowlarr hands it to SABnzbd with
category "audiobooks", so the finished job lands in
/data/usenet/complete/audiobooks/<job>. ABR does not move files, so this
script does the import:

  1. Works out Author and Title by matching the job name against ABR's
     requests (Audible metadata); falls back to "Author - Title" / "Title by
     Author" in the job name, then to "Unknown Author/<job>".
  2. Renames the job folder to /data/audiobooks/<Author>/<Title> (one rename
     on the same share, no copying, no directory walking).
  3. Asks Audiobookshelf to scan the Audiobooks library, then quick-matches
     the new item by its Audible ASIN so it gets the cover and description.
  4. Marks the ABR request fulfilled.

The same file also runs from qBittorrent ("--qbit", see main_qbit): finished
torrents in category "audiobooks" (/data/torrents/audiobooks/<folder or file>)
are stopped, filed the same way, then removed from qBittorrent with their
files kept. Every other category exits immediately.

SABnzbd and qBittorrent run inside the VPN namespace, whose resolv.conf points at the VPN's
DNS, so container names are resolved through Docker's DNS at 127.0.0.11.
Keys are read from audiobooks-import.env next to this file (mode 600,
git-ignored). Never walks the share: only the job folder is renamed.
"""
import difflib
import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SRC_ROOT = "/data/usenet/complete/audiobooks"
LIB_ROOT = "/data/audiobooks"  # = /audiobooks inside Audiobookshelf
ABS_LIB_ROOT = "/audiobooks"
STOP = {
    "the", "a", "an", "of", "and", "by", "audiobook", "audiobooks", "unabridged",
    "abridged", "mp3", "m4b", "flac", "web", "en", "eng", "english", "read",
    "narrated", "retail", "kbps", "64kbps", "128kbps", "cd", "book",
}


def log(msg):
    print(msg, flush=True)


def load_env():
    env = {}
    with open(os.path.join(HERE, "audiobooks-import.env")) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip()
    return env


def docker_ip(host):
    """A-record lookup straight against Docker's DNS (no external tools)."""
    if re.fullmatch(r"[\d.]+", host):
        return host
    q = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"
    q += b"".join(bytes([len(p)]) + p.encode() for p in host.split(".")) + b"\x00\x00\x01\x00\x01"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(5)
        s.sendto(q, ("127.0.0.11", 53))
        r = s.recv(1024)
    an, i = int.from_bytes(r[6:8], "big"), len(q)
    for _ in range(an):
        i += 2 if r[i] & 0xC0 == 0xC0 else r.index(b"\x00", i) + 1 - i
        rtype, rdlen = int.from_bytes(r[i:i + 2], "big"), int.from_bytes(r[i + 8:i + 10], "big")
        i += 10
        if rtype == 1 and rdlen == 4:
            return socket.inet_ntoa(r[i:i + 4])
        i += rdlen
    raise RuntimeError("cannot resolve " + host)


def base(url):
    p = urllib.parse.urlsplit(url)
    host = docker_ip(p.hostname)
    port = f":{p.port}" if p.port else ""
    return f"{p.scheme}://{host}{port}"


def http(method, url, token, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data, method=method, headers={
        "Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
        try:
            return json.loads(raw) if raw.strip() else None
        except ValueError:  # e.g. Audiobookshelf's scan answers plain "OK"
            return None


def words(s):
    s = re.sub(r"(?<=\w)[*'’](?=\w)", "", (s or "").lower())  # censored or apostrophised words
    return [w for w in re.sub(r"[^a-z0-9]+", " ", s).split() if w not in STOP]


def hits(want, have):
    """How many words of `want` appear in `have`, allowing near spellings
    (censored or misspelled titles)."""
    n = 0
    for w in want:
        if w in have or (len(w) >= 4 and any(
                len(h) >= 4 and difflib.SequenceMatcher(None, w, h).ratio() >= 0.8 for h in have)):
            n += 1
    return n


def safe(name):
    name = re.sub(r'[\\/:?"<>|]+', " ", name.replace("*", ""))
    name = re.sub(r"\s+", " ", name).strip(" .")
    return name[:150] or "Unknown"


def abr_candidates(env, job_words):
    """[(score, author, title, asin, manual_id)] from ABR's request lists."""
    url, key = base(env["ABR_URL"]), env["ABR_API_KEY"]
    items = []
    for r in http("GET", url + "/api/requests?filter=all", key) or []:
        b = r.get("book") or {}
        items.append(((b.get("authors") or [""])[0], b.get("title", ""), b.get("asin"), None))
    for m in http("GET", url + "/api/requests/manual", key) or []:
        items.append((m.get("authors", [m.get("author", "")])[0] if m.get("authors") else m.get("author", ""),
                      m.get("title", ""), None, m.get("id")))
    jw = set(job_words)
    out = []
    for author, title, asin, mid in items:
        tw, aw = set(words(title)), set(words(author))
        if not tw:
            continue
        ts = hits(tw, jw) / len(tw)
        as_ = hits(aw, jw) / len(aw) if aw else 0
        # whole title must be there; author either named or the title is distinctive
        if ts >= 0.99 and (as_ >= 0.5 or len(tw) >= 3):
            out.append((ts + as_ + len(tw) / 100, author, title, asin, mid))
    return sorted(out, reverse=True)


def parse_name(job):
    s = re.sub(r"[\[(][^\])]*[\])]", " ", job)          # drop [..] and (..)
    s = re.sub(r"[._]", " ", s) if " " not in s else s
    s = re.sub(r"\s+", " ", s).strip()
    m = re.match(r"(.+?)\s+by\s+(.+)$", s, re.I)
    if m:
        return m.group(2).strip(" -"), m.group(1).strip(" -")
    parts = [p.strip() for p in re.split(r"\s+-\s+|-(?=[A-Z])", s) if p.strip()]
    if len(parts) >= 2:
        return parts[0], parts[1]
    return "Unknown Author", job


def abs_scan_and_match(env, title, rel_path, asin):
    url, key, lib = base(env["ABS_URL"]), env["ABS_API_KEY"], env["ABS_LIBRARY_ID"]
    http("POST", f"{url}/api/libraries/{lib}/scan", key, timeout=60)
    log("Audiobookshelf scan requested")
    if not asin:
        return
    want = f"{ABS_LIB_ROOT}/{rel_path}"
    q = urllib.parse.quote(title)
    for _ in range(24):  # up to ~2 minutes for the scan to pick it up
        time.sleep(5)
        res = http("GET", f"{url}/api/libraries/{lib}/search?q={q}&limit=10", key) or {}
        for hit in res.get("book", []):
            li = hit.get("libraryItem") or {}
            if li.get("path") == want:
                http("POST", f"{url}/api/items/{li['id']}/match", key,
                     {"provider": "audible", "asin": asin, "overrideCover": True,
                      "overrideDetails": True}, timeout=60)
                log(f"Audiobookshelf matched to Audible {asin}")
                return
    log("Book not visible in Audiobookshelf yet; the scheduled scan will add it")


QBIT_ROOT = "/data/torrents/audiobooks"
QBIT_API = "http://127.0.0.1:8081/api/v2"  # localhost inside the qbittorrent container: no login


def qbit(action, torrent_hash, **extra):
    data = urllib.parse.urlencode({"hashes": torrent_hash, **extra}).encode()
    with urllib.request.urlopen(f"{QBIT_API}/torrents/{action}", data, timeout=30) as r:
        r.read()


def import_item(src, name):
    """Move src (job/torrent folder, or a single file) to <Author>/<Title>, then
    scan + match in Audiobookshelf and mark the request fulfilled."""
    env = load_env()
    author = title = asin = mid = None
    try:
        cands = abr_candidates(env, words(name))
        if cands:
            _, author, title, asin, mid = cands[0]
            log(f"Matched request: {author} - {title}")
    except Exception as e:  # ABR down: fall back to the job name
        log(f"AudioBookRequest lookup failed: {e}")
    if not title:
        stem = os.path.splitext(name)[0] if os.path.isfile(src) else name
        author, title = parse_name(stem)
        log(f"No request matched; using name: {author} - {title}")

    rel = f"{safe(author)}/{safe(title)}"
    dest = f"{LIB_ROOT}/{rel}"
    n = 2
    while os.path.exists(dest):
        rel = f"{safe(author)}/{safe(title)} ({n})"
        dest = f"{LIB_ROOT}/{rel}"
        n += 1
    if os.path.isdir(src):
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        os.rename(src, dest)
    else:  # single-file torrent: the file goes inside a new Title folder
        os.makedirs(dest)
        os.rename(src, os.path.join(dest, os.path.basename(src)))
    log(f"Moved to {dest}")

    try:
        abs_scan_and_match(env, title, rel, asin)
    except Exception as e:
        log(f"Audiobookshelf call failed ({e}); the scheduled scan will add it")
    try:
        abr = base(env["ABR_URL"])
        if asin:
            http("PATCH", f"{abr}/api/requests/{asin}/fulfilled", env["ABR_API_KEY"])
        elif mid:
            http("PATCH", f"{abr}/api/requests/manual/{mid}/fulfilled", env["ABR_API_KEY"])
    except Exception as e:
        log(f"Could not mark the request fulfilled: {e}")
    log(f"Imported: {rel}")


def main_sab():
    job_dir = os.path.normpath(sys.argv[1] if len(sys.argv) > 1 else os.environ.get("SAB_COMPLETE_DIR", ""))
    status = sys.argv[7] if len(sys.argv) > 7 else os.environ.get("SAB_PP_STATUS", "0")
    if status != "0":
        log(f"Download failed (status {status}); nothing imported")
        return 0
    if os.path.dirname(job_dir) != SRC_ROOT or not os.path.isdir(job_dir):
        log(f"Refusing: {job_dir} is not a job folder under {SRC_ROOT}")
        return 1
    import_item(job_dir, os.path.basename(job_dir))
    return 0


def main_qbit():
    """qBittorrent "run on torrent finished":
    audiobooks-import.py --qbit "%L" "%N" "%F" "%I"  (category, name, content path, hash).
    Every category other than "audiobooks" exits at once, silently."""
    category, name, content, thash = (sys.argv[2:6] + ["", "", "", ""])[:4]
    if category != "audiobooks":
        return 0
    content = os.path.normpath(content)
    if os.path.dirname(content) != QBIT_ROOT or not os.path.exists(content):
        log(f"Refusing: {content} is not a torrent directly under {QBIT_ROOT}")
        return 1
    try:  # stop seeding so nothing holds the files while they are renamed
        qbit("stop", thash)
    except Exception as e:
        log(f"Could not stop torrent: {e}")
    try:
        import_item(content, name)
    except Exception as e:
        log(f"Import failed, torrent left in place: {e}")
        try:
            qbit("start", thash)
        except Exception:
            pass
        return 1
    try:  # files are already in the library: remove the torrent only, never its files
        qbit("delete", thash, deleteFiles="false")
        log("Removed torrent from qBittorrent (files kept)")
    except Exception as e:
        log(f"Could not remove torrent: {e}")
    return 0


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--qbit":
        return main_qbit()
    return main_sab()


if __name__ == "__main__":
    sys.exit(main())
