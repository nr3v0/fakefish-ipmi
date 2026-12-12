#!/usr/bin/env python3
"""ipmi-probe.py <bmc address>: exit 0 if the BMC answers IPMI over LAN, 1 if it does not.

Sends "Get Channel Authentication Capabilities", the first message of every IPMI session. It
carries no user name and no password, so it cannot count as a failed login. common.sh uses it to
tell a BMC that is there but refuses the session (a login problem) from one that does not answer.
"""
import socket
import sys

REQUEST = bytes.fromhex("0600ff07" "00" "00000000" "00000000" "09" "2018c88100388e04b5")
try:
    family, kind, proto, _, addr = socket.getaddrinfo(sys.argv[1], 623, type=socket.SOCK_DGRAM)[0]
    with socket.socket(family, kind, proto) as s:
        s.settimeout(1.5)
        for _ in range(2):
            s.sendto(REQUEST, addr)
            try:
                if s.recvfrom(512)[0][:4] == REQUEST[:4]:
                    sys.exit(0)
            except socket.timeout:
                pass
except OSError:
    pass
sys.exit(1)
