"""Pick disjoint free TCP/UDP triples for canary probes, checking real binds."""
import random
import socket


def free_blocks(count):
    held = []
    ports = []
    try:
        for _ in range(count):
            for attempt in range(1000):
                # Keep triples outside the OS ephemeral range used by outgoing connections.
                port = random.SystemRandom().randrange(12000, 30000)
                block = []
                try:
                    for number in range(port, port + 3):
                        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
                            sock = socket.socket(socket.AF_INET, kind)
                            block.append(sock)
                            sock.bind(('127.0.0.1', number))
                    held.extend(block)
                    ports.append(port)
                    break
                except OSError:
                    for sock in block:
                        sock.close()
            else:
                raise RuntimeError('no free canary port block')
        return ports
    finally:
        for sock in held:
            sock.close()


if __name__ == '__main__':
    import sys
    print(' '.join(map(str, free_blocks(int(sys.argv[1])))))
