"""Captures from a real PipeWire server and compares every byte with what was sent."""
import array
import json
import pathlib
import re
import struct
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from server import ROOT, Server

CAPTURE = str(ROOT / "build/capture")


def expected_frame(sequence, width, height):
    """What tests/source.c draws, inside its crop rectangle."""
    ramp = bytes(range(256)) * (width // 64 + 2)
    size = (width - 4) * 4
    rows = []
    for y in range(1, height - 1):
        start = (sequence * 7 + 8 + y * 3) & 255
        rows.append(ramp[start:start + size])
    return b"".join(rows)


class Capture(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = Server()
        cls.server.__enter__()
        cls.addClassCleanup(cls.server.__exit__)
        cls.server.source("video", "screen")
        cls.server.source("audio", "microphone")

    def capture(self, *arguments):
        result = self.server.run(CAPTURE, *arguments, text=False)
        return result.returncode, result.stdout, result.stderr.decode()

    def frames(self, *arguments):
        return self.check_frames(*self.capture("video", *arguments))

    def check_frames(self, status, data, info):
        self.assertEqual(status, 0, info)
        at, sequences, sizes = 0, [], []
        for line in info.splitlines():
            sequence, width, height, pixel = map(int, re.fullmatch(r"frame (\d+) (\d+)x(\d+) format (\d+)", line).groups())
            self.assertEqual(pixel, 8)
            size = width * height * 4
            self.assertTrue(data[at:at + size] == expected_frame(sequence, width + 4, height + 2), line)
            at += size
            sequences.append(sequence)
            sizes.append((width, height))
        self.assertEqual(at, len(data))
        self.assertEqual(sequences, sorted(set(sequences)))
        return sizes

    def ramp(self, sound, channels, peer=lambda channel, value: -value if channel % 2 else value):
        """Checks a ramp with no gap. Returns the length with leading silence."""
        # A cycle or two may pass before the source delivers its first sound.
        start = next(i for i, v in enumerate(sound) if v) // channels
        self.assertLess(start, 9600)
        sound = sound[start * channels:]
        left = sound[0::channels]
        steps = {(b - a) % 32768 for a, b in zip(left, left[1:])}
        self.assertEqual(steps, {1.0})
        for channel in range(channels):
            self.assertTrue(all(b == peer(channel, a) for a, b in zip(left, sound[channel::channels])))
        return start + len(left)

    def test_list(self):
        status, out, info = self.capture("list")
        self.assertEqual(status, 0, info)
        rows = [line.split("\t") for line in out.decode().splitlines()]
        found = {row[2]: row[1] for row in rows}
        self.assertEqual(found.get("screen"), "Video/Source")
        self.assertEqual(found.get("microphone"), "Audio/Source")

    def test_video(self):
        self.assertEqual(self.frames("screen", "30"), [(316, 198)] * 30)

    def test_video_4k(self):
        source = self.server.source("video", "large", "4k")
        self.assertEqual(self.frames("large", "10"), [(3836, 2158)] * 10)
        self.server.stop(source)

    def test_video_by_serial(self):
        rows = [line.split("\t") for line in self.capture("list")[1].decode().splitlines()]
        serial = next(row[0] for row in rows if row[2] == "screen")
        self.assertEqual(len(self.frames(serial, "3")), 3)

    def test_video_default(self):
        self.assertEqual(len(self.frames("", "3")), 3)

    def test_video_changes_size(self):
        source = self.server.source("video", "window", "shrink")
        sizes = self.frames("window", "60")
        self.server.stop(source)
        self.assertEqual(sizes[0], (316, 198))
        self.assertEqual(sizes[-1], (156, 118))
        self.assertEqual(len(set(sizes)), 2)

    def test_audio(self):
        status, data, info = self.capture("audio", "microphone", "96000")
        self.assertEqual((status, info), (0, "rate 48000 channels 2\n"))
        sound = [v * 65536 for v in array.array("f", data)]
        self.assertEqual(self.ramp(sound, 2), 96000)

    def test_playback(self):
        """Plays a file into a speaker and records the speaker."""
        speaker = self.server.speaker("speaker")
        with tempfile.NamedTemporaryFile(suffix=".wav") as file:
            body = array.array("f", (v for i in range(48000 * 8) for v in ((i % 32768) / 65536, -(i % 32768) / 65536))).tobytes()
            file.write(b"RIFF" + struct.pack("<I", 36 + len(body)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 3, 2, 48000, 384000, 8, 32)
                       + b"data" + struct.pack("<I", len(body)) + body)
            file.flush()
            player = self.server.start("pw-play", "--target", "speaker", "--volume", "1.0", file.name)
            time.sleep(0.5)
            status, data, info = self.capture("playback", "speaker", "48000")
            self.server.stop(player)
        self.server.stop(speaker)
        self.assertEqual((status, info), (0, "rate 48000 channels 2\n"))
        sound = [v * 65536 for v in array.array("f", data)]
        self.assertEqual(self.ramp(sound, 2), 48000)

    def test_mono(self):
        source = self.server.source("audio", "talker", "same")   # one voice on both channels
        status, data, info = self.capture("mono", "talker", "48000")
        self.server.stop(source)
        self.assertEqual((status, info), (0, "rate 48000 channels 1\n"))
        self.assertEqual(self.ramp([v * 65536 for v in array.array("f", data)], 1), 48000)

    def test_holding_frames(self):
        result = self.server.run(str(ROOT / "build/hold"), "screen")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertRegex(result.stdout, "^ok: ")

    def test_screen_and_sound_together(self):
        result = self.server.run(str(ROOT / "build/both"), "screen", "microphone")
        self.assertRegex(result.stdout, "^ok\n", result.stderr)

    def test_using_a_connection_again(self):
        result = self.server.run(str(ROOT / "build/reuse"), "microphone")
        self.assertEqual((result.returncode, result.stdout), (0, "ok\n"), result.stderr)

    def test_source_goes_away(self):
        for kind, amount in (("video", "100000"), ("audio", "100000000")):
            source = self.server.source(kind, "brief-" + kind)
            capture = self.server.start(CAPTURE, kind, "brief-" + kind, amount)
            time.sleep(1)
            self.assertIsNone(capture.poll())
            self.server.stop(source)
            self.assertEqual(capture.wait(7), 1)
            self.assertIn("capture: ", pathlib.Path(capture.log).read_bytes()[-200:].decode(errors="replace"))

    def portal(self, behaviour):
        """Captures through tests/portal.py. Returns the result and what the portal saw."""
        nodes = json.loads(self.server.run("pw-dump").stdout)
        node = next(o["id"] for o in nodes
                    if o["type"].endswith(":Node") and o["info"]["props"].get("node.name") == "screen")
        portal = self.server.start(sys.executable, "-B", ROOT / "tests/portal.py", str(node), behaviour)
        log = pathlib.Path(portal.log)
        self.server.until(lambda: "ready" in log.read_text(), "the portal")
        try:
            result = self.capture("share", "3")
            if behaviour == "share":   # the portal may handle Close after the program has ended
                self.server.until(lambda: "closed" in log.read_text(), "the end of the session")
            return result, log.read_text()
        finally:
            self.server.stop(portal)

    def test_portal(self):
        result, log = self.portal("share")
        self.assertEqual(self.check_frames(*result), [(316, 198)] * 3)
        self.assertEqual(log, "ready\nclosed\n")

    def test_portal_declined(self):
        (status, _, info), _ = self.portal("decline")
        self.assertEqual((status, info), (1, "capture: the user declined\n"))

    def test_portal_refuses(self):
        (status, _, info), _ = self.portal("refuse")
        self.assertEqual((status, info), (1, "capture: the desktop portal refused Start: no screens here\n"))

    def test_no_portal(self):
        status, _, info = self.capture("share", "1")
        self.assertEqual(status, 1)
        self.assertIn("the desktop portal refused CreateSession: ", info)

    def test_hostile_messages(self):
        with tempfile.NamedTemporaryFile() as memory:
            memory.write(bytes(8192))
            memory.flush()
            with open(memory.name, "r+b") as shared:
                result = subprocess.run([str(ROOT / "build/hostile")], stdin=shared, capture_output=True, text=True, timeout=60)
        self.assertEqual((result.returncode, result.stdout), (0, "ok: true\n"), result.stderr[-2000:])

    def test_no_server(self):
        result = self.server.run("env", "PIPEWIRE_REMOTE=nothing-here", CAPTURE, "list")
        self.assertEqual(result.returncode, 1)
        self.assertIn("cannot connect to ", result.stderr)

    def test_server_goes_away(self):
        with Server() as other:
            other.source("video", "screen")
            capture = other.start(CAPTURE, "video", "screen", "100000")
            time.sleep(1)
            self.assertIsNone(capture.poll())
            other.stop(other.children[1])
            self.assertEqual(capture.wait(5), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
