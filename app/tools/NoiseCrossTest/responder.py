"""公式 SDK の NoiseXXResponder で Swift initiator を検証する。
Swift 側は Mac mini 上で動き、ファイル受け渡しは tssh 経由で行う。"""
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, "/home/hatch/workspace/iphone-se2-muse-gadget/sdk-src/linux/src")
from musegadget.noise.noise_xx import NoiseXXResponder

REMOTE_DIR = "/tmp/noisework"
TSSH = "/home/hatch/workspace/bin/tssh"


def remote_read(name: str, tries: int = 150) -> bytes:
    for _ in range(tries):
        r = subprocess.run(
            [TSSH, "go@mini", f"cat {REMOTE_DIR}/{name} 2>/dev/null"],
            capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            return bytes.fromhex(r.stdout.strip())
        time.sleep(0.2)
    raise TimeoutError(name)


def remote_write(name: str, data: bytes) -> None:
    subprocess.run(
        [TSSH, "go@mini", f"cat > {REMOTE_DIR}/{name}.tmp && mv {REMOTE_DIR}/{name}.tmp {REMOTE_DIR}/{name}"],
        input=data.hex(), capture_output=True, text=True, check=True)


msg1 = remote_read("msg1.hex")
responder = NoiseXXResponder()
responder.initialize()
msg2 = responder.read_message1_and_write_message2(msg1)
remote_write("msg2.hex", msg2)

msg3 = remote_read("msg3.hex")
responder.read_message3(msg3)
responder_hash = responder.handshake_hash()  # split() が h を消す前に取る
_send, recv = responder.split()  # responder.split は (c2, c1) を返す

ct = remote_read("transport.hex")
plain = recv.decrypt_with_ad(b"", ct)
assert plain == b"hello noise", plain

swift_hash = remote_read("hash.hex")
assert swift_hash == responder_hash, "handshake hash mismatch"
print("PYTHON-OK transport decrypted, handshake hash matches")
