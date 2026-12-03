"""A selftest fixture whose adjacent canary ports cannot be reused by bind(0)."""
from pathlib import Path
import shlex

PORT_PICK = '''  canary_port=$(kit_python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
')'''
BIN_PICK = 'BIN_DIR="$(cd "$(dirname "$0")" && pwd -P)"'


def copy_selftest(source, destination):
    source, destination = Path(source).resolve(), Path(destination)
    text = source.read_text()
    # Keep the real CLI and real canaries; only the test's port fixture changes.
    # Refuse a changed source rather than silently testing an unadapted copy.
    assert text.count(PORT_PICK) == text.count(BIN_PICK) == 1, 'selftest selectors changed'
    selector = '  canary_port=$(/usr/bin/python3 -B %s 1)' % shlex.quote(
        str(Path(__file__).resolve().parent / 'free_ports.py'))
    text = text.replace(PORT_PICK, selector).replace(BIN_PICK, 'BIN_DIR=' + shlex.quote(str(source.parent)))
    destination.write_text(text)
    destination.chmod(source.stat().st_mode & 0o777)


if __name__ == '__main__':
    import sys
    copy_selftest(sys.argv[1], sys.argv[2])
