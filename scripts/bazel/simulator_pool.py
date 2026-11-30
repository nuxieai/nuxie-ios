"""Isolated XCTest devices cloned from a bounded cache of prepared blank devices."""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import stat
import subprocess
import sys
import tempfile
import time
import uuid


MAX_SEEDS = 4


@contextmanager
def timed(step):
    """Print how long `step` took to stderr; stdout carries only the udid."""
    started = time.monotonic()
    try:
        yield
    finally:
        print("Simulator step %s took %.1fs" % (step, time.monotonic() - started), file=sys.stderr, flush=True)


def pool_directory():
    return Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library/Application Support/NuxieBuild/Simulators"


def simctl(arguments):
    result = subprocess.run(["/usr/bin/xcrun", "simctl", *arguments], check=True,
                            stdout=subprocess.PIPE, text=True, timeout=180)
    return result.stdout.strip()


def process_identity(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return None
    result = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "lstart="],
                            capture_output=True, text=True, timeout=30,
                            env={**os.environ, "TZ": "UTC", "LC_ALL": "C"})
    if result.returncode == 1 and not result.stdout.strip():
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        raise RuntimeError("live simulator owner birth observation unavailable")
    result.check_returncode()
    return result.stdout.strip() or None


def process_sample():
    rows = {}
    for line in subprocess.check_output(["/bin/ps", "-axo", "pid,ppid,time,command"], text=True, timeout=30).splitlines()[1:]:
        fields = line.strip().split(None, 3)
        if len(fields) != 4:
            continue
        duration = fields[2]; days, _, duration = duration.rpartition("-") if "-" in duration else ("0", "", duration)
        seconds = int(days) * 86400
        for power, part in enumerate(reversed(duration.split(":"))):
            seconds += float(part) * 60 ** power
        rows[int(fields[0])] = (int(fields[1]), seconds, fields[3])
    return rows


def device_processes(identifier, rows):
    # A device in Xcode's own set for parallel testing lives under
    # XCTestDevices/<udid>/ rather than CoreSimulator/Devices/<udid>/.
    owned = {pid for pid, (_, _, command) in rows.items()
             if command.startswith("launchd_sim ")
             and ("/Devices/" + identifier + "/" in command or "/XCTestDevices/" + identifier + "/" in command)}
    while True:
        children = {pid for pid, row in rows.items() if row[0] in owned} - owned
        if not children:
            return owned
        owned.update(children)


def device_in_use(identifier):
    rows = process_sample()
    for _, _, command in rows.values():
        if ((re.search(r"(?:^|\s)(?:[^\s]*/)?xcodebuild(?:\s|$)", command) and "id=" + identifier in command)
                or (re.search(r"(?:^|\s)(?:[^\s]*/)?simctl\s", command) and identifier in command)):
            return True
    # A cancelled host runner can leave XCTest alive inside launchd_sim.
    return any(re.search(r"(?:^|[/\s])(?:xctest|[^/\s]*XCTRunner|[^/\s]*-Runner)(?:\s|$)|\.xctest/", rows[pid][2])
               for pid in device_processes(identifier, rows))


def cpu_sample(identifier):
    rows = process_sample()
    owned = device_processes(identifier, rows)
    if not owned:
        raise RuntimeError("prepared simulator launchd observation unavailable")
    return {pid: rows[pid][1] for pid in owned}


def wait_quiet(identifier, timeout=180):
    started = time.monotonic(); previous = None; sampled_at = None; quiet = 0
    # Measured only, for the log: rates taken, rates at or over the limit,
    # when the last of those was, and the highest, in cores busy per second.
    samples = busy = 0; last_busy = None; highest = 0.0

    def report():
        print("Simulator quiet wait: %d samples, %d busy, last busy %s, highest %.2f cores"
              % (samples, busy, "never" if last_busy is None else "%.1fs in" % last_busy, highest),
              file=sys.stderr, flush=True)

    while time.monotonic() - started < timeout:
        try:
            current = cpu_sample(identifier)
        except subprocess.TimeoutExpired:
            # A transient host stall is not proof of an unhealthy device.
            # Keep the boot queue owned and start a fresh quiet window.
            previous = None; quiet = 0
            print("Simulator process observation is slow; waiting for a fresh quiet window", file=sys.stderr, flush=True)
            continue
        observed = time.monotonic()
        if previous is not None:
            used = sum(max(0, value - previous.get(pid, 0)) for pid, value in current.items())
            rate = used / max(observed - sampled_at, .001)
            samples += 1; highest = max(highest, rate)
            if rate >= .75:
                busy += 1; last_busy = observed - started
            quiet = quiet + 1 if rate < .75 else 0
            if quiet >= 5:
                report()
                return
        previous = current; sampled_at = observed
        time.sleep(1)
    report()
    raise TimeoutError("simulator first-boot services did not settle within 180s")


# English first, then the Japanese Romaji keyboard, as Settings writes them.
ENGLISH_AND_JAPANESE_ROMAJI = ("en_US@sw=QWERTY;hw=Automatic", "ja_JP-Romaji@sw=QWERTY-Japanese;hw=Automatic")


def developer_identity():
    developer = os.environ.get("DEVELOPER_DIR") or subprocess.check_output(
        ["/usr/bin/xcode-select", "-p"], text=True, timeout=30).strip()
    info = Path(developer).parent / "Info.plist"
    return hashlib.sha256(str(developer).encode() + info.read_bytes()).hexdigest()


class Pool:
    def __init__(self, root=None, *, control=simctl, identity=process_identity,
                 quiet=wait_quiet, in_use=device_in_use, developer=developer_identity):
        self.root = pool_directory() if root is None else root
        self.control, self.identity, self.quiet = control, identity, quiet
        self.in_use, self.developer = in_use, developer
        for path in (self.root, self.root / "seeds", self.root / "leases"):
            path.mkdir(mode=0o700, parents=True, exist_ok=True)
            info = path.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                raise ValueError("private owned simulator pool directories required")

    @contextmanager
    def lock(self):
        fd = os.open(self.root / "boot.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077:
                raise ValueError("private owned simulator boot lock required")
            started = time.monotonic(); announced = -1
            with timed("lock wait"):
                while True:
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); break
                    except BlockingIOError:
                        elapsed = time.monotonic() - started
                        if elapsed > 600:
                            raise TimeoutError("simulator preparation queue exceeded 600s")
                        if int(elapsed // 5) != announced:
                            print("Simulator preparation queued %.1fs; another device is booting" % elapsed, file=sys.stderr, flush=True)
                            announced = int(elapsed // 5)
                        time.sleep(.2)
            yield
        finally:
            os.close(fd)

    def write(self, path, value):
        with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as stream:
            pending = Path(stream.name)
            try:
                json.dump(value, stream); stream.flush(); pending.replace(path)
            finally:
                pending.unlink(missing_ok=True)

    def read(self, path):
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("private owned simulator receipt required")
        return json.loads(path.read_text())

    def inventory(self):
        return json.loads(self.control(["list", "-j"]))

    def device(self, record):
        matches = [device for runtime, devices in self.inventory()["devices"].items()
                   for device in devices if runtime == record["runtime"] and device["name"] == record["name"]
                   and (not record.get("udid") or device["udid"] == record["udid"])]
        if len(matches) > 1:
            raise ValueError("ambiguous owned simulator identity")
        return matches[0] if matches else None

    def remove(self, path, record):
        with timed("in-use check"):
            if self.in_use(record.get("udid") or record["name"]):
                return False
            device = self.device(record)
            if device and self.in_use(device["udid"]):
                return False
        if device:
            with timed("delete"):
                self.control(["delete", device["udid"]])
                if self.device(record):
                    raise RuntimeError("owned simulator deletion was not verified")
                print("Simulator deleted %s (%s)" % (device["name"], device["udid"]), file=sys.stderr, flush=True)
        with timed("delete testing clones"):
            if not self.remove_testing_clones(record):
                return False
        path.unlink(missing_ok=True)
        return True

    def testing_clones(self, record):
        """Xcode's parallel-testing clones of this record's device, in Xcode's
        own device set, which names each "Clone <n> of <the device's name>"."""
        suffix = " of " + record["name"]
        devices = json.loads(self.control(["--set", "testing", "list", "-j", "devices"]))["devices"]
        return [device for runtime in devices.values() for device in runtime if device["name"].endswith(suffix)]

    def remove_testing_clones(self, record):
        busy = False
        clones = self.testing_clones(record)
        print("Xcode testing clones of %s: %d found" % (record["name"], len(clones)), file=sys.stderr, flush=True)
        for clone in clones:
            if self.in_use(clone["udid"]):
                busy = True
                print("Xcode testing clone %s (%s) is still in use; kept" % (clone["name"], clone["udid"]),
                      file=sys.stderr, flush=True)
            else:
                self.control(["--set", "testing", "delete", clone["udid"]])
                print("Xcode testing clone deleted: %s (%s)" % (clone["name"], clone["udid"]), file=sys.stderr, flush=True)
        if busy:
            return False
        if self.testing_clones(record):
            raise RuntimeError("Xcode testing clone deletion was not verified")
        return True

    def discard_failed_preparation(self, path, record):
        try:
            self.remove(path, record)
        except Exception as error:
            print("Simulator preparation cleanup deferred: " + str(error), file=sys.stderr, flush=True)

    def reap(self):
        for path in (self.root / "leases").glob("*.json"):
            record = self.read(path)
            if self.identity(record["ownerPid"]) != record["ownerBirth"]:
                self.remove(path, record)

    def boot(self, identifier, tests_on_xcode_clones=False):
        with timed("bootstatus"):
            self.control(["bootstatus", identifier, "-b"])
        # The quiet wait is for the device the tests run on. With Xcode's
        # parallel testing they run on Xcode's clones, none on this device.
        if tests_on_xcode_clones:
            print("Simulator quiet wait skipped: the tests run on Xcode's clones of this device",
                  file=sys.stderr, flush=True)
            return
        with timed("quiet wait"):
            self.quiet(identifier)

    def write_keyboards(self, record, keyboards):
        """The keyboards a person adds in Settings, written to the clone's
        global preferences while it is shut down, so it boots with them."""
        device = self.device(record)
        if device is None or device["state"] != "Shutdown":
            raise RuntimeError("keyboards are written only to a shut-down clone")
        path = Path(device["dataPath"]) / "Library" / "Preferences" / ".GlobalPreferences.plist"
        preferences = plistlib.loads(path.read_bytes()) if path.exists() else {}
        preferences.update(AppleKeyboards=list(keyboards), AppleKeyboardsExpanded=1)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps(preferences, fmt=plistlib.FMT_BINARY))
        print("Simulator keyboards set: " + ", ".join(keyboards), file=sys.stderr, flush=True)

    def seed(self, key, runtime, device_type):
        path = self.root / "seeds" / (key + ".json")
        if path.exists():
            record = self.read(path); device = self.device(record)
            if record.get("ready") and device and device["state"] == "Shutdown":
                record["lastUsed"] = time.time(); self.write(path, record)
                return record["udid"]
            if record.get("ready") and device:
                raise RuntimeError("prepared blank simulator is unexpectedly in use")
            if not self.remove(path, record):
                raise RuntimeError("incomplete blank simulator preparation is still in use")
        seeds = sorted(((self.read(p).get("lastUsed", 0), p) for p in (self.root / "seeds").glob("*.json")))
        while len(seeds) >= MAX_SEEDS:
            _, oldest = seeds.pop(0)
            if not self.remove(oldest, self.read(oldest)):
                raise RuntimeError("old blank simulator is still in use")
        record = {"name": "NuxieSDKBlank-" + uuid.uuid4().hex, "runtime": runtime, "ready": False}
        self.write(path, record)
        try:
            record["udid"] = self.control(["create", record["name"], device_type, runtime])
            self.write(path, record)
            print("Preparing blank iOS simulator once for this Xcode/runtime/viewport", file=sys.stderr, flush=True)
            self.boot(record["udid"])
            self.control(["shutdown", record["udid"]])
            deadline = time.monotonic() + 15
            while self.device(record)["state"] != "Shutdown":
                if time.monotonic() >= deadline:
                    raise TimeoutError("blank simulator shutdown did not complete")
                time.sleep(.2)
            record.update(ready=True, lastUsed=time.time()); self.write(path, record)
            return record["udid"]
        except BaseException:
            self.discard_failed_preparation(path, record)
            raise

    def create(self, version, device_type, owner, tests_on_xcode_clones=False, keyboards=()):
        if type(owner) is not int or owner <= 1:
            raise ValueError("live Apple test runner identity required")
        birth = self.identity(owner)
        if not birth:
            raise ValueError("live Apple test runner identity required")
        with self.lock():
            if self.identity(owner) != birth:
                raise RuntimeError("Apple test runner ended while queued for simulator preparation")
            with timed("reap"):
                self.reap()
            runtime = next((r for r in self.inventory()["runtimes"]
                            if r.get("isAvailable") and r["version"] == version and ".iOS-" in r["identifier"]), None)
            if runtime is None:
                raise ValueError("requested iOS runtime is unavailable")
            key = hashlib.sha256(json.dumps([self.developer(), runtime["identifier"], runtime["buildversion"],
                                            device_type], separators=(",", ":")).encode()).hexdigest()
            with timed("seed"):
                seed = self.seed(key, runtime["identifier"], device_type)
            token = uuid.uuid4().hex; path = self.root / "leases" / (token + ".json")
            record = {"name": "NuxieSDKTest-" + token, "runtime": runtime["identifier"],
                      "ownerPid": owner, "ownerBirth": birth}
            self.write(path, record)
            try:
                with timed("clone"):
                    record["udid"] = self.control(["clone", seed, record["name"]])
                self.write(path, record)
                if keyboards:
                    with timed("keyboards"):
                        self.write_keyboards(record, keyboards)
                self.boot(record["udid"], tests_on_xcode_clones)
                if self.identity(owner) != birth:
                    raise RuntimeError("Apple test runner ended during simulator preparation")
                print("Isolated simulator ready from prepared blank device", file=sys.stderr, flush=True)
                return record["udid"]
            except BaseException:
                self.discard_failed_preparation(path, record)
                raise

    def cleanup(self, identifier, owner):
        with self.lock():
            for path in (self.root / "leases").glob("*.json"):
                record = self.read(path)
                if record.get("udid") == identifier:
                    if record["ownerPid"] != owner or self.identity(owner) != record["ownerBirth"]:
                        raise ValueError("simulator belongs to another test runner")
                    return self.remove(path, record)
            raise ValueError("simulator is not owned by this controller")


def main(operation, keyboards=()):
    owner = int(os.environ["SIMULATOR_RUNNER_PID"])
    pool = Pool()
    if operation == "create":
        # The runner sets 1 when its xcodebuild arguments turn on parallel
        # testing; anything else, or nothing, waits for the device to settle.
        clones = os.environ.get("SIMULATOR_TESTS_ON_XCODE_CLONES") == "1"
        print(pool.create(os.environ["SIMULATOR_OS_VERSION"], os.environ["SIMULATOR_DEVICE_TYPE"], owner, clones,
                          keyboards=keyboards))
    else:
        if not pool.cleanup(os.environ["SIMULATOR_UDID"], owner):
            print("Simulator cleanup deferred until its XCTest process ends", file=sys.stderr)
