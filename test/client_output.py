"""Check final attach output using private terminals and controlled daemons."""

import argparse
import fcntl
import os
import pathlib
import pty
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest


GUARD = 30
ZMX = None
CLEAR = b"\x1b[0m\x1b[2J\x1b[H"
RESTORE = b"\x1bc\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\"


def frame(tag, payload=b""):
    return struct.pack("<BBHI", tag, 1, 0, len(payload)) + payload


def read_exact(connection, count):
    result = bytearray()
    while len(result) < count:
        data = connection.recv(count - len(result))
        if not data:
            raise AssertionError("connection closed before the message finished")
        result.extend(data)
    return bytes(result)


def read_frame(connection):
    tag, version, reserved, count = struct.unpack("<BBHI", read_exact(connection, 8))
    assert version == 1 and reserved == 0
    assert count < 1024 * 1024
    return tag, read_exact(connection, count)


class Daemon:
    def __init__(self, directory, name, handler):
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(str(pathlib.Path(directory) / name))
        self.listener.listen()
        self.listener.settimeout(GUARD)
        self.connections = []
        self.errors = []

        def serve():
            try:
                handler(self)
            except BaseException as error:
                self.errors.append(error)
                for connection in self.connections:
                    connection.close()
                self.listener.close()

        self.thread = threading.Thread(target=serve, daemon=True)
        self.thread.start()

    def accept(self):
        connection, _ = self.listener.accept()
        connection.settimeout(GUARD)
        self.connections.append(connection)
        return connection

    def finish(self):
        self.thread.join(GUARD)
        for connection in self.connections:
            connection.close()
        self.listener.close()
        assert not self.thread.is_alive(), "daemon did not finish"
        if self.errors:
            raise self.errors[0]


class ClientOutputFixtures(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="zmx-output-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.directory = temporary.name
        self.environment = dict(os.environ, ZMX_DIR=self.directory)
        for key in ("ZMX_SESSION", "ZMX_SESSION_PREFIX"):
            self.environment.pop(key, None)

    def daemon(self, name, handler):
        daemon = Daemon(self.directory, name, handler)
        self.addCleanup(daemon.finish)
        return daemon

    def start_attachment(self, daemon):
        # An attach first checks whether the socket already has a daemon.
        check = daemon.accept()
        self.assertEqual(check.recv(1), b"")
        check.close()
        connection = daemon.accept()
        while True:
            tag, _ = read_frame(connection)
            if tag == 7:
                return connection
            self.assertEqual(tag, 20)

    def attach(self, handler, *, name="source", before_read=None):
        ready = threading.Event()
        process = None

        def serve(daemon):
            self.assertTrue(ready.wait(GUARD))
            handler(daemon, process)

        self.daemon(name, serve)
        master, slave = pty.openpty()
        self.input_master = master
        original = termios.tcgetattr(slave)
        original_flags = fcntl.fcntl(slave, fcntl.F_GETFL)
        output = bytearray()
        try:
            process = subprocess.Popen(
                [ZMX, "attach", name], stdin=slave, stdout=slave,
                stderr=subprocess.PIPE, env=dict(self.environment, TERM="xterm-256color"),
            )
            ready.set()
            if before_read is not None:
                self.assertTrue(before_read.wait(GUARD), "daemon did not finish sending output")
            deadline = time.monotonic() + GUARD
            while process.poll() is None:
                self.assertLess(time.monotonic(), deadline, "attach did not exit")
                if select.select([master], [], [], 0.1)[0]:
                    output.extend(os.read(master, 65536))
            while select.select([master], [], [], 0)[0]:
                output.extend(os.read(master, 65536))
            errors = process.stderr.read()
            self.assertEqual(process.returncode, 0, errors)
            self.assertEqual(termios.tcgetattr(slave), original)
            self.assertEqual(
                fcntl.fcntl(slave, fcntl.F_GETFL) & os.O_NONBLOCK,
                original_flags & os.O_NONBLOCK,
            )
            return bytes(output)
        finally:
            ready.set()
            if process is not None:
                if process.poll() is None:
                    os.kill(process.pid, signal.SIGCONT)
                    process.kill()
                    process.wait(timeout=GUARD)
                process.stderr.close()
            os.close(master)
            os.close(slave)

    def send_before_close(self, connection, process, data, *, close_both=False):
        # Make the final data and EOF available before the client resumes reading.
        os.kill(process.pid, signal.SIGSTOP)
        _, status = os.waitpid(process.pid, os.WUNTRACED)
        self.assertTrue(os.WIFSTOPPED(status))
        try:
            connection.sendall(data)
            if close_both:
                connection.close()
                os.write(self.input_master, b"input-after-daemon-close")
            else:
                connection.shutdown(socket.SHUT_WR)
        finally:
            os.kill(process.pid, signal.SIGCONT)

    def test_large_final_frame_survives_daemon_close(self):
        payload = b"final-output-0123456789" * 250 + b"END-OF-FINAL-OUTPUT"

        def handle(daemon, process):
            connection = self.start_attachment(daemon)
            self.send_before_close(connection, process, frame(1, payload))

        self.assertEqual(self.attach(handle), CLEAR + payload + RESTORE)

    def test_multiple_final_frames_keep_order(self):
        payloads = [f"output-{index:04d}".encode() for index in range(300)]

        def handle(daemon, process):
            connection = self.start_attachment(daemon)
            data = b"".join(frame(1, payload) for payload in payloads)
            self.send_before_close(connection, process, data)

        self.assertEqual(self.attach(handle), CLEAR + b"".join(payloads) + RESTORE)

    def test_output_before_switch_reaches_terminal_first(self):
        marker = b"FINAL-OUTPUT-BEFORE-SWITCH"
        target_marker = b"TARGET-SESSION-OUTPUT"
        for ending in (b"", b"\n/tmp", b"\n"):
            with self.subTest(ending=ending):
                target_name = f"target-{len(ending)}"

                def target(daemon):
                    connection = self.start_attachment(daemon)
                    connection.sendall(frame(1, target_marker))
                    connection.shutdown(socket.SHUT_WR)

                self.daemon(target_name, target)

                def source(daemon, process):
                    connection = self.start_attachment(daemon)
                    data = frame(1, marker) + frame(11, target_name.encode() + ending)
                    data += frame(1, b"OLD-SESSION-AFTER-SWITCH")
                    self.send_before_close(connection, process, data)

                output = self.attach(source, name=f"source-{len(ending)}")
                self.assertEqual(output.count(marker), 1, output)
                self.assertEqual(output.count(target_marker), 1, output)
                self.assertLess(output.index(marker), output.index(target_marker))
                self.assertNotIn(b"OLD-SESSION-AFTER-SWITCH", output)

    def test_pending_terminal_output_drains_after_close_or_switch(self):
        payload = b"terminal-output-" * (128 * 1024)
        for switch in (False, True):
            with self.subTest(switch=switch):
                sent = threading.Event()
                target_name = f"blocked-target-{switch}"
                target_marker = b"NEXT-SESSION"
                if switch:
                    def target(daemon):
                        connection = self.start_attachment(daemon)
                        connection.sendall(frame(1, target_marker))
                        connection.shutdown(socket.SHUT_WR)

                    self.daemon(target_name, target)

                def source(daemon, process):
                    connection = self.start_attachment(daemon)
                    connection.sendall(frame(1, payload))
                    if switch:
                        data = frame(11, target_name.encode())
                        data += frame(1, b"OLD-SESSION-AFTER-SWITCH")
                        connection.sendall(data)
                    connection.shutdown(socket.SHUT_WR)
                    sent.set()

                output = self.attach(source, name=f"blocked-source-{switch}", before_read=sent)
                self.assertTrue(output.startswith(CLEAR + payload), len(output))
                self.assertEqual(output.count(payload), 1)
                if switch:
                    self.assertEqual(output.count(target_marker), 1)
                    self.assertGreater(output.index(target_marker), output.index(payload))
                    self.assertNotIn(b"OLD-SESSION-AFTER-SWITCH", output)
                else:
                    self.assertEqual(output, CLEAR + payload + RESTORE)

    def test_pending_input_does_not_discard_final_output(self):
        payload = b"final-output-after-broken-input" * 180

        def handle(daemon, process):
            connection = self.start_attachment(daemon)
            self.send_before_close(connection, process, frame(1, payload), close_both=True)

        self.assertEqual(self.attach(handle), CLEAR + payload + RESTORE)

    def test_truncated_final_frame_does_not_emit_partial_payload(self):
        marker = b"COMPLETE-OUTPUT"

        def handle(daemon, process):
            connection = self.start_attachment(daemon)
            data = frame(1, marker) + frame(1, b"INCOMPLETE")[:-2]
            self.send_before_close(connection, process, data)

        self.assertEqual(self.attach(handle), CLEAR + marker + RESTORE)

    def test_detach_key_still_exits(self):
        def handle(daemon, process):
            connection = self.start_attachment(daemon)
            connection.sendall(frame(1, b"READY"))
            os.write(self.input_master, b"\x1c")
            self.assertEqual(read_frame(connection), (3, b""))
            connection.shutdown(socket.SHUT_WR)

        self.assertIn(b"READY", self.attach(handle))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--zmx", required=True)
    parser.add_argument("case", nargs="?")
    arguments = parser.parse_args()
    ZMX = str(pathlib.Path(arguments.zmx).resolve())
    if arguments.case:
        suite = unittest.defaultTestLoader.loadTestsFromName(arguments.case, sys.modules[__name__])
    else:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(ClientOutputFixtures)
    raise SystemExit(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful())
