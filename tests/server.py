"""A private PipeWire server and session manager, and sources with known content."""
import glob
import os
import pathlib
import shutil
import signal
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent


class Server:
    def __init__(self):
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="goose-pipewire-"))
        self.children = []
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("PIPEWIRE_", "WIREPLUMBER_", "XDG_"))}
        for name in ("run", "config", "state", "data", "cache"):
            (self.dir / name).mkdir(mode=0o700)
        self.env |= {
            "HOME": str(self.dir),
            "XDG_RUNTIME_DIR": str(self.dir / "run"),
            "XDG_CONFIG_HOME": str(self.dir / "config"),
            "XDG_STATE_HOME": str(self.dir / "state"),
            "XDG_DATA_HOME": str(self.dir / "data"),
            "XDG_CACHE_HOME": str(self.dir / "cache"),
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={self.dir}/run/bus",
        }

    def __enter__(self):
        try:
            self.start("dbus-daemon", "--session", "--nofork", f"--address=unix:path={self.dir}/run/bus")
            self.until(lambda: (self.dir / "run/bus").exists(), "the message bus")
            self.start("pipewire")
            self.until(lambda: (self.dir / "run/pipewire-0").exists(), "the server")
            self.session_manager()
            return self
        except BaseException:
            self.__exit__()
            raise

    def __exit__(self, *_):
        for child in reversed(self.children):
            self.stop(child)
        shutil.rmtree(self.dir, ignore_errors=True)

    def session_manager(self):
        """WirePlumber without Bluetooth and logind, which a test machine lacks."""
        if pathlib.Path("/usr/share/wireplumber/main.lua.d").exists():   # 0.4
            config = self.dir / "wireplumber"
            shutil.copytree("/usr/share/wireplumber", config)
            for path in glob.glob(f"{config}/bluetooth.lua.d/*.lua"):
                text = pathlib.Path(path).read_text()
                pathlib.Path(path).write_text(text.replace('["with-logind"] = true', '["with-logind"] = false'))
            self.env |= {"WIREPLUMBER_CONFIG_DIR": str(config), "WIREPLUMBER_DATA_DIR": str(config)}
        else:
            config = self.dir / "config/wireplumber/wireplumber.conf.d"
            config.mkdir(parents=True)
            (config / "test.conf").write_text(
                "wireplumber.profiles = { main = { hardware.bluetooth = disabled support.logind = disabled } }\n")
        self.start("wireplumber")
        self.until(lambda: "WirePlumber" in self.run("pw-cli", "ls", "Client").stdout, "the session manager")

    def start(self, *command):
        log = open(self.dir / f"{pathlib.Path(command[0]).name}-{len(self.children)}.log", "w+")
        with log:
            child = subprocess.Popen(command, env=self.env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
        child.log = log.name
        self.children.append(child)
        return child

    def stop(self, child):
        if child.poll() is None:
            child.send_signal(signal.SIGTERM)
            try:
                child.wait(3)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()

    def until(self, ready, what, seconds=10):
        end = time.monotonic() + seconds
        while not ready():
            if time.monotonic() > end:
                logs = "\n".join(pathlib.Path(c.log).read_text()[-2000:] for c in self.children)
                raise RuntimeError(f"{what} did not come up\n{logs}")
            time.sleep(0.02)

    def run(self, *command, timeout=20, text=True):
        return subprocess.run(command, env=self.env, capture_output=True, text=text, timeout=timeout)

    def source(self, kind, name, *more):
        """Starts tests/source.c. It is ready once it has a node id."""
        child = self.start(ROOT / "build/source", kind, name, *more)
        self.until(lambda: name in self.run("pw-cli", "ls", "Node").stdout, name)
        return child

    def speaker(self, name):
        """A sink that plays into nothing, for capturing what it plays."""
        child = self.start("pw-cli", "-m", "create-node", "adapter",
                           "{ factory.name=support.null-audio-sink node.name=%s media.class=Audio/Sink "
                           "audio.position=[FL FR] object.linger=true }" % name)
        self.until(lambda: name in self.run("pw-cli", "ls", "Node").stdout, name)
        return child
