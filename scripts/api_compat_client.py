#!/usr/bin/env python3
"""Drives one qBittorrent-compatible server and records what a client sees.

`zig build test-api-compat` runs this against varuna and against qBittorrent,
then compares the two records. See src/automation/api_compat.zig.

usage: api_compat_client.py <server url> <data directory> <output file>

It hosts the only tracker the torrents name, on a loopback port.
"""

import collections
import collections.abc
import hashlib
import http.server
import json
import os
import shutil
import sys
import threading
import time
import urllib.parse

import qbittorrentapi
import requests

URL, ROOT, OUT = sys.argv[1:4]
PIECE = 16384
UNKNOWN = "0" * 40


def bencode(value):
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, str):
        value = value.encode()
    if isinstance(value, bytes):
        return b"%d:%s" % (len(value), value)
    if isinstance(value, list):
        return b"l" + b"".join(map(bencode, value)) + b"e"
    return b"d" + b"".join(bencode(k) + bencode(value[k]) for k in sorted(value)) + b"e"


class Tracker(http.server.BaseHTTPRequestHandler):
    """Answers announces with no peers, and serves one torrent file."""

    lock = threading.Lock()
    announces = []
    announces_by_hash = collections.Counter()

    @classmethod
    def announce_count(cls, info_hash=None):
        with cls.lock:
            if info_hash is None:
                return len(cls.announces)
            return cls.announces_by_hash[info_hash.lower()]

    def do_GET(self):
        if self.path == "/by-url.torrent":
            body = BY_URL.data
        else:
            query = urllib.parse.urlsplit(self.path).query
            info_hash = None
            for part in query.split("&"):
                if part.startswith("info_hash="):
                    info_hash = urllib.parse.unquote_to_bytes(part[len("info_hash=") :]).hex().lower()
                    break
            with Tracker.lock:
                Tracker.announces.append(self.path)
                if info_hash is not None:
                    Tracker.announces_by_hash[info_hash] += 1
            # qBittorrent delays a reannounce until the minimum has passed.
            body = bencode({"interval": 1800, "min interval": 1, "peers": b""})
        self.send_response(200)
        self.send_header("Content-Type", "application/x-bittorrent")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Torrent:
    def __init__(self, name, files, private=False, comment='a "comment"'):
        """`files` maps a path below the torrent's folder to its contents.
        The path None makes a torrent of one file, without a folder."""
        content = b"".join(files.values())
        info = {
            "name": name,
            "piece length": PIECE,
            "pieces": b"".join(
                hashlib.sha1(content[i : i + PIECE]).digest() for i in range(0, len(content), PIECE)
            ),
        }
        if private:
            info["private"] = 1
        if None in files:
            info["length"] = len(content)
        else:
            info["files"] = [{"path": p.split("/"), "length": len(d)} for p, d in files.items()]
        self.hash = hashlib.sha1(bencode(info)).hexdigest()
        self.data = bencode(
            {
                "announce": TRACKER + "/announce",
                "comment": comment,
                "created by": "varuna test",
                "creation date": 1700000000,
                "info": info,
            }
        )


tracker = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Tracker)
threading.Thread(target=tracker.serve_forever, daemon=True).start()
TRACKER = f"http://127.0.0.1:{tracker.server_port}"

SEED_DATA = bytes(i * 7 % 251 for i in range(300_000))
SEED_NAME = 'probe "x" é.bin'
SEED = Torrent(SEED_NAME, {None: SEED_DATA})
MULTI = Torrent("multi", {"a.txt": b"a" * 20_000, "sub/b.bin": b"b" * 40_000})
LONE = Torrent("folder", {"only.bin": b"o" * 20_000})
SMALL = Torrent("small.bin", {None: b"s" * 1_000}, private=True)
BY_URL = Torrent("by-url.bin", {None: b"u" * 1_000})
SEED_MODE = Torrent("seed-mode.bin", {None: b"m" * 1_000})
FORM_TEXT = Torrent("form.bin", {None: b"f" * 1_000}, comment=f"&savepath={ROOT}/chosen by the comment&")
MAGNET_HASH = "ab" * 20
MAGNET = f"magnet:?xt=urn:btih:{MAGNET_HASH}&dn=from+magnet&tr={TRACKER}/announce"

client = qbittorrentapi.Client(
    host=URL,
    username="admin",
    password="adminadmin",
    REQUESTS_ARGS={"timeout": 10},
)
record = {}
step_timings = []
script_start = time.monotonic()


def scrub(value):
    """Replaces the parts of a result that differ between the two runs."""
    if isinstance(value, str):
        value = value.replace(ROOT, "ROOT").replace(TRACKER, "TRACKER")
        return value.replace(requests.utils.quote(TRACKER, safe=""), "TRACKER")
    if isinstance(value, bytes):
        return f"{len(value)} bytes"
    if isinstance(value, collections.abc.Mapping):
        return {scrub(str(k)): scrub(v) for k, v in value.items()}
    if isinstance(value, collections.abc.Iterable):
        return [scrub(v) for v in value]
    return value


class HarnessTimeout(Exception):
    """Raised when a harness wait predicate times out instead of returning an API result."""


def step(name, function):
    assert name not in record, name
    t0 = time.monotonic()
    try:
        record[name] = {"result": scrub(function())}
    except HarnessTimeout:
        raise
    except qbittorrentapi.exceptions.HTTPError as error:
        record[name] = {"http_status": error.http_status_code}
    except Exception as error:  # A client that fails to parse a reply is a finding.
        record[name] = {"exception": f"{type(error).__name__}: {error}"[:200]}
    finally:
        elapsed = time.monotonic() - t0
        step_timings.append((elapsed, name))
        print(f"step {elapsed:6.3f}s  {name}", file=sys.stderr)


session = requests.Session()


def raw(method, path, **options):
    """Makes a request the way clients without the library do."""
    reply = session.request(method, URL + "/api/v2/" + path, timeout=10, **options)
    return {
        "status": reply.status_code,
        "text": reply.text if len(reply.text) < 40 and "{" not in reply.text else "...",
    }


def status(method, path, **options):
    return raw(method, path, **options)["status"]


def info(torrent_hash):
    return dict(client.torrents_info(torrent_hashes=torrent_hash)[0])


def fields(torrent_hash, *names):
    values = info(torrent_hash)
    return {name: values.get(name) for name in names}


def wait_for(check, seconds=20, description=None):
    """Polls until `check` returns true, or aborts with HarnessTimeout."""
    deadline = time.monotonic() + seconds
    while True:
        value = check()
        if value:
            return value
        if time.monotonic() >= deadline:
            what = description or "condition"
            raise HarnessTimeout(f"timed out after {seconds}s waiting for {what}")
        time.sleep(0.03)


def wait_state(torrent_hash, target_state, *names, extra=None):
    """Polls until the torrent is listed in `target_state` (and `extra` holds)."""
    def ready():
        rows = client.torrents_info(torrent_hashes=torrent_hash)
        if not rows:
            return None
        values = dict(rows[0])
        if values.get("state") != target_state:
            return None
        if extra is not None and not extra(values):
            return None
        return {name: values.get(name) for name in ("state", *names)}

    return wait_for(ready, description=f"{torrent_hash[:8]} state=={target_state}")


def settled(torrent_hash, *names):
    """Waits until the state stops changing, then returns the fields."""
    # qBittorrent answers a request to add a torrent before it lists it.
    wait_for(
        lambda: client.torrents_info(torrent_hashes=torrent_hash),
        description=f"{torrent_hash[:8]} listed",
    )
    previous, since = None, time.monotonic()
    deadline = since + 20
    while True:
        now = time.monotonic()
        state = info(torrent_hash)["state"]
        if state != previous:
            previous, since = state, now
        if now - since >= 1.5:
            return fields(torrent_hash, "state", *names)
        if now >= deadline:
            raise HarnessTimeout(f"timed out waiting for {torrent_hash[:8]} to settle (last={previous!r})")
        time.sleep(0.03)


def settled_many(torrent_hashes):
    """Waits until all given torrents stop changing state, then returns their states."""
    for h in torrent_hashes:
        wait_for(lambda h=h: client.torrents_info(torrent_hashes=h), description=f"{h[:8]} listed")
    previous, since = None, time.monotonic()
    deadline = since + 20
    while True:
        now = time.monotonic()
        states = tuple(info(h)["state"] for h in torrent_hashes)
        if states != previous:
            previous, since = states, now
        if now - since >= 1.5:
            return [{"state": s} for s in states]
        if now >= deadline:
            raise HarnessTimeout(f"timed out waiting for {len(torrent_hashes)} torrents to settle (last={previous!r})")
        time.sleep(0.03)


def names(**filters):
    return [t.name for t in client.torrents_info(**filters)]


def exported_hash(torrent):
    """Hashes the info part of an exported file. The trackers may have changed."""
    data = client.torrents_export(torrent_hash=torrent.hash)
    start = data.index(b"4:info") + 6
    size = len(torrent.data) - torrent.data.index(b"4:info") - 7
    return hashlib.sha1(data[start : start + size]).hexdigest()


# ── Login and application ────────────────────────────────

step("no cookie", lambda: raw("GET", "torrents/info"))
step("made-up cookie", lambda: status("GET", "torrents/info", cookies={"SID": "x" * 32}))
step(
    "library login with a wrong password",
    lambda: qbittorrentapi.Client(host=URL, username="admin", password="wrong").auth_log_in(),
)
step("login with a wrong password", lambda: raw("POST", "auth/login", data={"username": "admin", "password": "wrong"}))
step("no access after a failed login", lambda: status("GET", "torrents/info"))
step("login", lambda: raw("POST", "auth/login", data={"username": "admin", "password": "adminadmin"}))
step("access after login", lambda: status("GET", "torrents/info"))
step("library login", lambda: client.auth_log_in())
step("version", lambda: client.app.version)
step("api version", lambda: raw("GET", "app/webapiVersion")["text"])
step("build info", lambda: dict(client.app.build_info))
step("default save path", lambda: client.app.default_save_path)
step("process info", lambda: {k: v > 0 for k, v in client.app.process_info.items()})
step("free space at the data path", lambda: client.app_get_free_space_at_path(path=ROOT + "/data") > 0)
step("free space without a path", lambda: raw("GET", "app/getFreeSpaceAtPath"))
step("preferences", lambda: dict(client.app.preferences))
step("transfer info", lambda: dict(client.transfer.info))
step("speed limits mode", lambda: client.transfer.speed_limits_mode)
step("main log", lambda: len(client.log.main(last_known_id=10**6)))
step("peer log", lambda: client.log.peers())
step("unknown endpoint", lambda: status("GET", "nothing/here"))
step("unknown torrents endpoint", lambda: status("GET", "torrents/nothing"))
step("set global limits", lambda: (client.transfer_set_download_limit(limit=4096000), client.transfer_set_upload_limit(limit=0)))
step("global limits", lambda: (client.transfer_download_limit(), client.transfer_upload_limit()))
step("unset global limits", lambda: client.transfer_set_download_limit(limit=0))
step("toggle speed limits mode", lambda: [client.transfer_toggle_speed_limits_mode() for _ in ("on", "off")])

# ── Adding ───────────────────────────────────────────────

os.makedirs(ROOT + "/data", exist_ok=True)
with open(f"{ROOT}/data/{SEED_NAME}", "wb") as file:
    file.write(SEED_DATA)
with open(f"{ROOT}/data/seed-mode.bin", "wb") as file:
    file.write(b"m" * 1_000)
os.makedirs(ROOT + "/data/folder")
with open(ROOT + "/data/folder/only.bin", "wb") as file:
    file.write(b"o" * 20_000)

step(
    "add a stopped file with every option",
    lambda: (
        client.torrents_add(
            torrent_files={"any name": SEED.data},
            save_path=ROOT + "/data",
            category="tv",
            tags="b,a",
            is_stopped=True,
            upload_limit=100_000,
            download_limit=200_000,
            ratio_limit=2,
            seeding_time_limit=60,
            inactive_seeding_time_limit=-1,
            is_sequential_download=True,
            is_first_last_piece_priority=True,
            use_auto_torrent_management=False,
            content_layout="Original",
        )
    ),
)
step("info when added stopped", lambda: settled(SEED.hash) and info(SEED.hash))
step("properties when added stopped", lambda: dict(client.torrents_properties(torrent_hash=SEED.hash)))
step("files when added stopped", lambda: client.torrents_files(torrent_hash=SEED.hash)[0])
step("a stopped torrent does not announce", lambda: Tracker.announce_count())
step(
    "add two files with the older names",
    lambda: raw(
        "POST",
        "torrents/add",
        data={"paused": "true", "savepath": ROOT + "/data", "root_folder": "true", "skip_checking": "false"},
        files=[
            ("fileselect[]", ("multi.torrent", MULTI.data)),
            ("fileselect[]", ("small.torrent", SMALL.data)),
        ],
    )["status"],
)
step("both files are added", lambda: wait_for(lambda: len(names()) == 3, description="3 torrents") and sorted(names()))
step("old name for stopped", lambda: settled_many([MULTI.hash, SMALL.hash]))
step("add a file that contains form text", lambda: client.torrents_add(torrent_files={"torrents": FORM_TEXT.data}, is_stopped=True))
step(
    "form text in a file does nothing",
    lambda: wait_for(lambda: len(names()) == 4, description="4 torrents")
    and wait_state(FORM_TEXT.hash, "stoppedDL", "save_path"),
)
step("delete the file that contains form text", lambda: client.torrents_delete(torrent_hashes=FORM_TEXT.hash))
step("add a folder with one file", lambda: client.torrents_add(torrent_files={"torrents": LONE.data}, save_path=ROOT + "/data", is_stopped=True))
step(
    "a folder with one file",
    lambda: wait_for(lambda: len(names()) == 4, description="4 torrents")
    and wait_state(LONE.hash, "stoppedDL", "content_path", "root_path"),
)
step("files of a folder with one file", lambda: [f.name for f in client.torrents_files(torrent_hash=LONE.hash)])
step("find the file in its folder", lambda: client.torrents_recheck(torrent_hashes=LONE.hash))
step("found the file in its folder", lambda: wait_for(lambda: info(LONE.hash)["progress"] == 1) and settled(LONE.hash, "progress", "amount_left"))
step("delete the folder with one file", lambda: client.torrents_delete(torrent_hashes=LONE.hash, delete_files=True))
step("the folder is gone", lambda: wait_for(lambda: not os.path.exists(ROOT + "/data/folder")) and wait_for(lambda: len(names()) == 3))
step("add a duplicate", lambda: client.torrents_add(torrent_files={"torrents": SEED.data}))
step("duplicate add raw status", lambda: raw("POST", "torrents/add", files={"torrents": ("duplicate.torrent", SEED.data)}))
step("add garbage", lambda: client.torrents_add(torrent_files={"torrents": b"nonsense"}))
step("add nothing", lambda: status("POST", "torrents/add", data={"savepath": ROOT + "/data"}))
step("add by URL", lambda: client.torrents_add(urls=TRACKER + "/by-url.torrent", is_stopped=True, rename="given name", category="url"))
step("added by URL", lambda: wait_state(BY_URL.hash, "stoppedDL", "name", "category"))
step("add a magnet link", lambda: client.torrents_add(urls=MAGNET, is_stopped=True))
step("info of a magnet link", lambda: settled(MAGNET_HASH) and info(MAGNET_HASH))
step("properties of a magnet link", lambda: dict(client.torrents_properties(torrent_hash=MAGNET_HASH)))
step("files of a magnet link", lambda: client.torrents_files(torrent_hash=MAGNET_HASH))
step("pieces of a magnet link", lambda: (client.torrents_piece_hashes(torrent_hash=MAGNET_HASH), client.torrents_piece_states(torrent_hash=MAGNET_HASH)))
step("export a magnet link", lambda: client.torrents_export(torrent_hash=MAGNET_HASH))

# qBittorrent 5.3.2 renamed skip_checking to seedMode. Sent alone, with the
# files on disk, it must skip the check and show the torrent complete.
step("add with seedMode", lambda: raw("POST", "torrents/add", files={"torrents": ("seed-mode.torrent", SEED_MODE.data)}, data={"savepath": ROOT + "/data", "seedMode": "true"}))
step("seedMode skips the check", lambda: settled(SEED_MODE.hash, "state", "progress", "amount_left") and fields(SEED_MODE.hash, "state", "progress", "amount_left"))
step("delete the seedMode torrent", lambda: client.torrents_delete(torrent_hashes=SEED_MODE.hash))

# ── Stop, start, recheck ─────────────────────────────────

step("recheck a stopped torrent", lambda: client.torrents_recheck(torrent_hashes=SEED.hash))
step("rechecked", lambda: wait_for(lambda: info(SEED.hash)["progress"] == 1) and settled(SEED.hash, "progress", "amount_left", "completed"))
step("start", lambda: client.torrents_start(torrent_hashes=SEED.hash))
step("idle seed", lambda: wait_for(lambda: info(SEED.hash)["state"] == "stalledUP") and info(SEED.hash))
step("a started torrent announces", lambda: wait_for(lambda: Tracker.announce_count(SEED.hash) > 0, description="seed announce"))
step("properties of a seed", lambda: dict(client.torrents_properties(torrent_hash=SEED.hash)))
step("trackers of a seed", lambda: wait_for(lambda: client.torrents_trackers(torrent_hash=SEED.hash)[-1].status == 2) and client.torrents_trackers(torrent_hash=SEED.hash))
step("start an idle download", lambda: client.torrents_start(torrent_hashes=[MULTI.hash, SMALL.hash]))
step("idle download", lambda: wait_for(lambda: info(MULTI.hash)["state"] == "stalledDL") and info(MULTI.hash))
step("files of an idle download", lambda: client.torrents_files(torrent_hash=MULTI.hash))
step("properties of an idle download", lambda: dict(client.torrents_properties(torrent_hash=MULTI.hash)))
step("stop with the older name", lambda: status("POST", "torrents/pause", data={"hashes": SMALL.hash}))
step("start with the older name", lambda: status("POST", "torrents/resume", data={"hashes": SMALL.hash}))
step("started with the older name", lambda: settled(SMALL.hash))
step("stop unknown and known", lambda: client.torrents_stop(torrent_hashes=[UNKNOWN, SMALL.hash]))
step("stopped", lambda: settled(SMALL.hash))
seed_announces = Tracker.announce_count(SEED.hash)
step("reannounce", lambda: client.torrents_reannounce(torrent_hashes=SEED.hash))
step("reannounced", lambda: wait_for(lambda: Tracker.announce_count(SEED.hash) > seed_announces, description="seed reannounce"))

# ── Listing ──────────────────────────────────────────────
# Now: one seed, one idle download, and stopped: one file, one URL, one magnet.

for state in (
    "all downloading seeding completed paused stopped resumed running active inactive stalled "
    "stalled_uploading stalled_downloading checking moving errored nonsense"
).split():
    step(f"filter {state}", lambda: sorted(t.hash[:4] + t.name for t in client.torrents_info(status_filter=state)))
step("filter category", lambda: names(category="tv"))
step("filter no category", lambda: sorted(names(category="")))
step("filter unknown category", lambda: names(category="nope"))
step("filter tag", lambda: names(tag="a"))
step("filter no tag", lambda: sorted(names(tag="")))
step("filter private", lambda: names(private=True))
step("filter hashes", lambda: sorted(names(torrent_hashes=[SEED.hash, UNKNOWN, SMALL.hash])))
step("sort by name", lambda: names(sort="name"))
step("sort by size in reverse", lambda: names(sort="size", reverse=True)[:2])
step("limit and offset", lambda: names(sort="name", limit=2, offset=1))
step("offset from the end", lambda: names(sort="name", offset=-2))
step("limit zero", lambda: len(names(limit=0)))
step("sort by an unknown field", lambda: names(sort="nonsense"))
step("sort by share limits mode", lambda: status("GET", "torrents/info", params={"sort": "share_limits_mode"}))
step("count", lambda: int(client.torrents_count()))

# ── Changing torrents ────────────────────────────────────

step("set share limits", lambda: status("POST", "torrents/setShareLimits", data={"hashes": SEED.hash, "ratioLimit": 3, "seedingTimeLimit": 90, "inactiveSeedingTimeLimit": 30, "shareLimitAction": "RemoveWithContent", "shareLimitsMode": "Default"}))
step("share limits", lambda: fields(SEED.hash, "ratio_limit", "seeding_time_limit", "inactive_seeding_time_limit", "share_limit_action", "max_ratio", "max_seeding_time", "max_inactive_seeding_time"))
step("set share limits without values", lambda: status("POST", "torrents/setShareLimits", data={"hashes": SEED.hash}))
step("set download limit", lambda: client.torrents_set_download_limit(limit=1000, torrent_hashes=SEED.hash))
step("set upload limit", lambda: client.torrents_set_upload_limit(limit=0, torrent_hashes="all"))
step("download limits", lambda: client.torrents_download_limit(torrent_hashes=[SEED.hash, MULTI.hash, UNKNOWN]))
step("upload limits", lambda: client.torrents_upload_limit(torrent_hashes=SEED.hash))
step("limits in info", lambda: fields(SEED.hash, "dl_limit", "up_limit"))
step("priority without queueing", lambda: client.torrents_top_priority(torrent_hashes=SEED.hash))
step("enable queueing", lambda: client.app_set_preferences({"queueing_enabled": True, "max_active_downloads": 7}))
step("queueing preferences", lambda: {k: client.app.preferences[k] for k in ("queueing_enabled", "max_active_downloads")})
step("top priority", lambda: client.torrents_top_priority(torrent_hashes=MULTI.hash))
step("priority is 1", lambda: wait_for(lambda: info(MULTI.hash)["priority"] == 1))
step("decrease priority", lambda: client.torrents_decrease_priority(torrent_hashes=MULTI.hash))
step("disable queueing", lambda: client.app_set_preferences({"queueing_enabled": False}))
step("force start", lambda: client.torrents_set_force_start(enable=True, torrent_hashes=SEED.hash))
step("forced", lambda: wait_state(SEED.hash, "forcedUP", "force_start", extra=lambda v: bool(v.get("force_start"))))
step("stop forcing", lambda: client.torrents_set_force_start(enable=False, torrent_hashes=SEED.hash))
step("not forced", lambda: wait_state(SEED.hash, "stalledUP", "force_start", extra=lambda v: not v.get("force_start")))
step("turn auto management off", lambda: client.torrents_set_auto_management(enable=False, torrent_hashes=SEED.hash))
step("toggle sequential", lambda: client.torrents_toggle_sequential_download(torrent_hashes=SEED.hash))
step("toggle first and last piece", lambda: client.torrents_toggle_first_last_piece_priority(torrent_hashes=SEED.hash))
step("piece order", lambda: fields(SEED.hash, "seq_dl", "f_l_piece_prio"))
step("super seeding", lambda: client.torrents_set_super_seeding(enable=False, torrent_hashes=SEED.hash))
step("file priority", lambda: client.torrents_file_priority(torrent_hash=MULTI.hash, file_ids=[1], priority=0))
step("file priorities", lambda: wait_for(lambda: client.torrents_files(torrent_hash=MULTI.hash)[1].priority == 0) and [f.priority for f in client.torrents_files(torrent_hash=MULTI.hash)])
step("size without a skipped file", lambda: wait_for(lambda: info(MULTI.hash)["size"] < 60_000) and fields(MULTI.hash, "size", "total_size", "amount_left"))
step("file priority of a missing file", lambda: client.torrents_file_priority(torrent_hash=MULTI.hash, file_ids=9, priority=0))
step("file priority of a bad file", lambda: status("POST", "torrents/filePrio", data={"hash": MULTI.hash, "id": "x", "priority": 1}))
step("files by index", lambda: [f.name for f in client.torrents_files(torrent_hash=MULTI.hash, indexes=[1])])
step("piece hashes", lambda: client.torrents_piece_hashes(torrent_hash=MULTI.hash))
step("piece states", lambda: client.torrents_piece_states(torrent_hash=SEED.hash))
step("web seeds", lambda: client.torrents_webseeds(torrent_hash=SEED.hash))
step("export", lambda: exported_hash(SEED) == SEED.hash)

# ── Trackers ─────────────────────────────────────────────

step("add trackers", lambda: client.torrents_add_trackers(torrent_hash=SEED.hash, urls=[TRACKER + "/b/announce", TRACKER + "/c/announce"]))
step("add trackers to two torrents", lambda: raw("POST", "torrents/addTrackers", data={"hash": SEED.hash + "|" + MULTI.hash, "urls": TRACKER + "/multi/announce"})["status"])
step("remove trackers from two torrents", lambda: raw("POST", "torrents/removeTrackers", data={"hash": SEED.hash + "|" + MULTI.hash, "urls": TRACKER + "/multi/announce"})["status"])


def edit_tracker(data):
    # qBittorrent 5.2 calls the first URL `url`.
    return status("POST", "torrents/editTracker", data=data | {"url": data["origUrl"]})


step("edit tracker", lambda: edit_tracker({"hash": SEED.hash, "origUrl": TRACKER + "/b/announce", "newUrl": TRACKER + "/d/announce"}))
step("edit a missing tracker", lambda: edit_tracker({"hash": SEED.hash, "origUrl": TRACKER + "/x/announce", "newUrl": TRACKER + "/y/announce"}))
step("edit tracker to one in use", lambda: edit_tracker({"hash": SEED.hash, "origUrl": TRACKER + "/c/announce", "newUrl": TRACKER + "/d/announce"}))
step("remove tracker", lambda: client.torrents_remove_trackers(torrent_hash=SEED.hash, urls=TRACKER + "/c/announce"))
step("tracker URLs", lambda: sorted(t.url for t in client.torrents_trackers(torrent_hash=SEED.hash)))

# ── Categories and tags ──────────────────────────────────

NAME = 'c "2"'
step("create category", lambda: client.torrents_create_category(name=NAME, save_path=ROOT + "/c2"))
step("create category again", lambda: client.torrents_create_category(name=NAME))
step("create category without a name", lambda: client.torrents_create_category(name=""))
step("create category with a bad name", lambda: client.torrents_create_category(name="a//b"))
step("edit category", lambda: client.torrents_edit_category(name=NAME, save_path=ROOT + "/c3"))
step("edit category without a savePath", lambda: client.torrents_edit_category(name=NAME))
step("edit a missing category", lambda: client.torrents_edit_category(name="missing", save_path=ROOT + "/c3"))
step("categories", lambda: {k: dict(v) for k, v in client.torrents_categories().items()})
step("set category", lambda: client.torrents_set_category(category=NAME, torrent_hashes=[MULTI.hash, SMALL.hash]))
step("set a missing category", lambda: client.torrents_set_category(category="missing", torrent_hashes=SEED.hash))
step("category in info", lambda: fields(MULTI.hash, "category", "save_path"))
step("unset category", lambda: client.torrents_set_category(category="", torrent_hashes=SMALL.hash))
step("category is unset", lambda: fields(SMALL.hash, "category"))
step("create tags", lambda: client.torrents_create_tags(tags=["z", 't "q"']))
step("set tags on two torrents", lambda: raw("POST", "torrents/setTags", data={"hashes": MULTI.hash + "|" + BY_URL.hash, "tags": "z"})["status"])
step("tags after setTags", lambda: [sorted(info(h)["tags"].split(", ")) for h in (MULTI.hash, BY_URL.hash)])
step("add tags", lambda: client.torrents_add_tags(tags=["z", 't "q"'], torrent_hashes=[SEED.hash, SMALL.hash]))
step("remove tags", lambda: client.torrents_remove_tags(tags="b", torrent_hashes=SEED.hash))
step("remove all tags", lambda: client.torrents_remove_tags(torrent_hashes=SMALL.hash))
step("tags", lambda: sorted(client.torrents_tags()))
step("tags in info", lambda: [sorted(info(h)["tags"].split(", ")) for h in (SEED.hash, SMALL.hash)])

# ── Rename and move ──────────────────────────────────────

step("rename", lambda: client.torrents_rename(torrent_hash=SEED.hash, new_torrent_name='n "q"\nx'))
step("renamed", lambda: fields(SEED.hash, "name", "content_path", "root_path"))
step("rename to nothing", lambda: client.torrents_rename(torrent_hash=SEED.hash, new_torrent_name=""))
step("move", lambda: client.torrents_set_location(location=ROOT + "/moved", torrent_hashes=SEED.hash))
step("moved", lambda: wait_for(lambda: info(SEED.hash)["save_path"].rstrip("/") == ROOT + "/moved" and os.path.exists(f"{ROOT}/moved/{SEED_NAME}")))
step("after the move", lambda: wait_for(lambda: info(SEED.hash)["state"] == "stalledUP") and fields(SEED.hash, "state", "progress", "save_path", "content_path"))
step("old file is gone", lambda: not os.path.exists(f"{ROOT}/data/{SEED_NAME}"))
step("move a stopped torrent", lambda: client.torrents_set_location(location=ROOT + "/moved", torrent_hashes=SMALL.hash))
step(
    "moved while stopped",
    lambda: wait_state(
        SMALL.hash,
        "stoppedDL",
        extra=lambda v: v.get("save_path", "").rstrip("/") == ROOT + "/moved",
    ),
)
step("move to nowhere", lambda: client.torrents_set_location(location="", torrent_hashes=SEED.hash))
step("move to a bad place", lambda: client.torrents_set_location(location="/proc/varuna", torrent_hashes=SEED.hash))
step("after a move to a bad place", lambda: settled(SEED.hash, "save_path"))

# ── Unknown torrents ─────────────────────────────────────

for path in ("properties", "files", "trackers", "webseeds", "pieceStates", "pieceHashes", "export"):
    step(f"{path} of an unknown torrent", lambda: status("GET", f"torrents/{path}?hash={UNKNOWN}"))
    step(f"{path} without a hash", lambda: status("GET", f"torrents/{path}"))
for path in ("stop", "start", "recheck", "reannounce", "topPrio", "toggleFirstLastPiecePrio"):
    step(f"{path} without hashes", lambda: status("POST", f"torrents/{path}"))
step("rename an unknown torrent", lambda: client.torrents_rename(torrent_hash=UNKNOWN, new_torrent_name="x"))
step("delete an unknown torrent", lambda: client.torrents_delete(torrent_hashes=UNKNOWN))
step("a GET cannot stop torrents", lambda: status("GET", "torrents/stop?hashes=all"))

# ── Sync ─────────────────────────────────────────────────


class Sync:
    """Applies maindata deltas to one state, as clients do."""

    def __init__(self):
        self.rid = 0
        self.state = {}

    def update(self):
        delta = json.loads(json.dumps(client.sync_maindata(rid=self.rid)))
        self.rid = delta["rid"]
        if delta.get("full_update"):
            self.state = {}
        for name in ("torrents", "categories", "tags", "trackers"):
            merged = self.state.setdefault(name, [] if name == "tags" else {})
            if name == "tags":
                merged += [t for t in delta.get(name, []) if t not in merged]
            elif name == "torrents":
                for key, value in delta.get(name, {}).items():
                    merged.setdefault(key, {}).update(value)
            else:
                merged.update(delta.get(name, {}))
            for key in delta.get(name + "_removed", []):
                merged.remove(key) if name == "tags" else merged.pop(key, None)
        self.state.setdefault("server_state", {}).update(delta.get("server_state", {}))
        return delta

    def torrent(self, torrent_hash, *keys):
        """Fetches a delta, then returns fields from the merged state."""
        self.update()
        return {k: self.state["torrents"][torrent_hash].get(k) for k in keys}


step(
    "free space",
    lambda: wait_for(lambda: abs(client.sync_maindata().server_state.free_space_on_disk / shutil.disk_usage(ROOT).free - 1) < 0.1),
)
sync = Sync()
step("sync is full at first", lambda: sync.update()["full_update"])
step("sync server state", lambda: sync.state["server_state"])
step("sync trackers", lambda: {url: sorted(hashes) for url, hashes in sync.state["trackers"].items()})
step("sync torrent", lambda: sync.state["torrents"][SEED.hash])
step("sync tags and categories", lambda: (sorted(sync.state["tags"]), sorted(sync.state["categories"])))
step("sync is partial later", lambda: bool(sync.update().get("full_update")))
step("sync with an unknown rid", lambda: client.sync_maindata(rid=12345).get("full_update"))


def synced(name, change, torrent_hash, expected):
    """Makes a change, then checks that a delta carries the expected fields."""
    step(name, change)
    keys = tuple(expected.keys())

    def check():
        got = sync.torrent(torrent_hash, *keys)
        return got if got == expected else None

    step(name + ", in sync", lambda: wait_for(check, description=f"sync {name}"))


synced("rename again", lambda: client.torrents_rename(torrent_hash=SEED.hash, new_torrent_name="second"), SEED.hash, {"name": "second"})
synced(
    "change ratio",
    lambda: status(
        "POST",
        "torrents/setShareLimits",
        data={
            "hashes": SEED.hash,
            "ratioLimit": 4,
            "seedingTimeLimit": -2,
            "inactiveSeedingTimeLimit": -2,
            "shareLimitAction": "RemoveWithContent",
            "shareLimitsMode": "Default",
        },
    ),
    SEED.hash,
    {"ratio_limit": 4, "share_limit_action": "RemoveWithContent"},
)
synced("change limit", lambda: client.torrents_set_download_limit(limit=5000, torrent_hashes=SEED.hash), SEED.hash, {"dl_limit": 5000})
synced("toggle order", lambda: client.torrents_toggle_sequential_download(torrent_hashes=SEED.hash), SEED.hash, {"seq_dl": True})
synced("stop all", lambda: client.torrents_stop(torrent_hashes="all"), MULTI.hash, {"state": "stoppedDL"})
synced("delete a tag", lambda: client.torrents_delete_tags(tags="z"), SEED.hash, {"tags": 'a, t "q"'})
step("tags after the delete, in sync", lambda: sorted(sync.state["tags"]))
step("remove categories", lambda: client.torrents_remove_categories(categories=[NAME, "tv"]))
step("categories after the removal, in sync", lambda: sync.update() and sorted(sync.state["categories"]))
step("category of a torrent after the removal, in sync", lambda: sync.torrent(SEED.hash, "category"))
step("delete with files", lambda: client.torrents_delete(torrent_hashes=SEED.hash, delete_files=True))
step("deleted, in sync", lambda: wait_for(lambda: sync.update() and SEED.hash not in sync.state["torrents"]))
step("files are gone", lambda: wait_for(lambda: not os.path.exists(f"{ROOT}/moved/{SEED_NAME}")))
step("trackers, in sync", lambda: sorted(sync.state["trackers"]))
step("delete without deleteFiles", lambda: status("POST", "torrents/delete", data={"hashes": SMALL.hash}))
step("delete all", lambda: client.torrents_delete(torrent_hashes="all"))
step("nothing left", lambda: wait_for(lambda: names() == []))

# Placement preferences and category options have their own strict record;
# the general preference comparison tolerates unrelated missing settings.
TMM_KEYS = ("auto_tmm_enabled", "torrent_changed_tmm_enabled",
            "category_changed_tmm_enabled", "save_path_changed_tmm_enabled")
step("AutoTMM defaults", lambda: {k: client.app.preferences[k] for k in TMM_KEYS})
step("AutoTMM enable", lambda: status("POST", "app/setPreferences",
     data={"json": json.dumps({"auto_tmm_enabled": True, "category_changed_tmm_enabled": True})}))
step("AutoTMM settings", lambda: {k: client.app.preferences[k] for k in TMM_KEYS})
step("AutoTMM create", lambda: status("POST", "torrents/createCategory", data={
    "category": "Films", "savePath": "movies", "downloadPathEnabled": "false",
    "ratioLimit": "2.5", "seedingTimeLimit": "42", "inactiveSeedingTimeLimit": "15",
    "shareLimitAction": "RemoveWithContent", "shareLimitsMode": "MatchAll"}))
step("AutoTMM disabled", lambda: client.torrents_categories()["Films"])
for label, enabled, path in (("empty", "true", ""), ("path", "true", ROOT + "/scratch"), ("inherit", "", "")):
    step("AutoTMM edit " + label, lambda: status("POST", "torrents/editCategory",
         data={"category": "Films", "downloadPathEnabled": enabled, "downloadPath": path}))
    step("AutoTMM " + label, lambda: client.torrents_categories()["Films"])
step("AutoTMM add", lambda: status("POST", "torrents/add",
     files={"torrents": ("small.torrent", SMALL.data)}, data={
         "category": "Films", "autoTMM": "true", "savepath": ROOT + "/ignored", "stopped": "true"}))
step("AutoTMM added", lambda: wait_state(SMALL.hash, "stoppedDL", "auto_tmm", "category", "save_path"))
for enabled in ("false", "true"):
    step("AutoTMM set " + enabled, lambda: status("POST", "torrents/setAutoManagement",
         data={"hashes": SMALL.hash, "enable": enabled}))
    step("AutoTMM after " + enabled, lambda: fields(SMALL.hash, "auto_tmm", "save_path"))
step("AutoTMM missing enable", lambda: status("POST", "torrents/setAutoManagement", data={"hashes": "all"}))
step("AutoTMM set category", lambda: status("POST", "torrents/setCategory",
     data={"hashes": SMALL.hash, "category": ""}))
step("AutoTMM moved", lambda: wait_state(SMALL.hash, "stoppedDL", "auto_tmm", "category", "save_path",
     extra=lambda row: row["save_path"] == ROOT + "/data"))
step("logout", lambda: status("POST", "auth/logout"))
step("no access after logout", lambda: status("GET", "torrents/info"))

with open(OUT, "w") as file:
    json.dump(record, file, indent=1, sort_keys=True)

total_elapsed = time.monotonic() - script_start
print(f"total {total_elapsed:6.3f}s ({len(step_timings)} steps)", file=sys.stderr)
print("top 10 slowest steps:", file=sys.stderr)
for elapsed, name in sorted(step_timings, reverse=True)[:10]:
    print(f"  {elapsed:6.3f}s  {name}", file=sys.stderr)
