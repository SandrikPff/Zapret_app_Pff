"""Exercise the real helper and its temporary, per-user PF rules on an isolated macOS runner."""
import base64
import json
import os
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import time


def receive_exact(connection, size):
    output = bytearray()
    while len(output) < size:
        block = connection.recv(size - len(output))
        if not block:
            raise RuntimeError("The Flowseal helper closed the channel")
        output.extend(block)
    return bytes(output)


def receive(connection):
    size, = struct.unpack("!I", receive_exact(connection, 4))
    if not 0 < size <= 17 * 1024 * 1024:
        raise RuntimeError("Invalid helper reply size")
    return json.loads(receive_exact(connection, size))


def request(connection, action, **fields):
    data = json.dumps({"action": action, **fields}).encode()
    connection.sendall(struct.pack("!I", len(data)) + data)
    reply = receive(connection)
    if "error" in reply:
        raise RuntimeError(reply["error"])
    return reply


def probe(url):
    result = subprocess.run(
        ["/usr/bin/curl", "-q", "--ipv4", "--noproxy", "*", "--silent", "--show-error",
         "--head", "--connect-timeout", "6", "--max-time", "10",
         "--output", "/dev/null", "--write-out", "%{http_code}", url],
        capture_output=True, text=True, timeout=12,
    )
    return result.returncode == 0 and result.stdout != "000"


def rules(detail="-sr"):
    return subprocess.check_output(
        ["/usr/bin/sudo", "-n", "/sbin/pfctl", "-a", "com.apple/zapret-app-pff", detail],
        stderr=subprocess.DEVNULL, text=True, timeout=10,
    )


def main():
    helper, directory = sys.argv[1:]
    package = Path(directory) / "flowseal"
    tag = json.loads((package / "release.json").read_text())["tag"]
    archive = base64.b64encode((package / "flowseal-archive").read_bytes()).decode()
    urls = ["https://discord.com/", "https://www.youtube.com/"]
    baseline = {url: probe(url) for url in urls}
    connection, child = socket.socketpair()
    connection.settimeout(50)
    engine = subprocess.Popen(
        ["/usr/bin/sudo", "-n", helper, str(os.getuid())],
        stdin=child, stdout=child, stderr=subprocess.PIPE,
    )
    child.close()
    try:
        ready = receive(connection)
        if "error" in ready:
            raise RuntimeError(ready["error"])
        request(connection, "prepare", tag=tag, archive=archive)
        status = request(connection, "start", strategy="general-simple-fake", ipset="none")
        assert status["running"], "utunws must report an active tunnel"
        active = rules()
        assert "route-to" in active and "443" in active and " user " in active, active
        for url in urls:
            reached = probe(url)
            print(f"Browser target {url}: baseline={baseline[url]}, Flowseal={reached}")
            if baseline[url]:
                assert reached, f"Flowseal broke access to {url}"
        packets = [int(value) for value in re.findall(r"Packets:\s+(\d+)", rules("-vvsr"))]
        if any(baseline.values()):
            assert sum(packets) > 0, "The Flowseal rules must actually route browser probes"
        # A local health check must not replace the live tunnel or clear its packet counts.
        for _ in range(3):
            assert request(connection, "status")["running"]
        counts = [int(value) for value in re.findall(r"Packets:\s+(\d+)", rules("-vvsr"))]
        assert sum(counts) >= sum(packets), "A status request reset the PF rules"
        assert request(connection, "start", strategy="general", ipset="none")["running"]
        assert "route-to" in rules(), "Switching directly to another profile must keep PF active"
        print("Checked the live tunnel without a restart, then switched to another profile.")
        request(connection, "stop")
        assert not request(connection, "status")["running"]
        assert "route-to" not in rules(), "The helper must clear its own rules on stop"
        request(connection, "start", strategy="general", ipset="none")
    finally:
        connection.close()
        try:
            _, errors = engine.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            engine.terminate()
            _, errors = engine.communicate(timeout=5)
        if errors:
            print(errors.decode(errors="replace"), file=sys.stderr)
    for _ in range(10):
        if "route-to" not in rules():
            break
        time.sleep(0.2)
    assert "route-to" not in rules(), "Closing the app must release the tunnel and rules"
    print("The official Flowseal engine started, applied its rules and cleaned up after disconnect and app exit.")


if __name__ == "__main__":
    main()
