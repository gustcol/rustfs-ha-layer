"""Stub for google.iam.v1.IAMPolicy/TestIamPermissions. Test profile only.

OpenBao's gcpckms seal calls TestIamPermissions on the crypto key at start to check that the
caller holds useToEncrypt, useToDecrypt and cloudkms.cryptoKeys.get (see the seal source), and
exits if one is missing. The community Cloud KMS emulator does not serve the IAM service, so this
stub answers it: it returns every requested permission that is listed in the file named by
ALLOWED_FILE (one permission per line), re-read on every call. Remove a line to simulate an
identity that lacks that permission. It checks nothing else and is not an IAM emulator.
"""
import os
import sys
from concurrent import futures

import grpc

ALLOWED_FILE = os.environ.get("ALLOWED_FILE", "/policy/allowed")


def read_varint(buf, i):
    value = shift = 0
    while True:
        b = buf[i]
        i += 1
        value |= (b & 0x7F) << shift
        shift += 7
        if not b & 0x80:
            return value, i


def requested_permissions(buf):
    perms, i = [], 0
    while i < len(buf):
        tag = buf[i]
        i += 1
        field, wire = tag >> 3, tag & 7
        if wire == 2:
            length, i = read_varint(buf, i)
            data = buf[i : i + length]
            i += length
            if field == 2:
                perms.append(data.decode())
        elif wire == 0:
            _, i = read_varint(buf, i)
        else:
            break
    return perms


def encode(perms):
    out = b""
    for p in perms:
        raw = p.encode()
        out += b"\x0a" + bytes([len(raw)]) + raw
    return out


def test_iam_permissions(request, context):
    try:
        allowed = {line.strip() for line in open(ALLOWED_FILE) if line.strip()}
    except OSError:
        allowed = set()
    wanted = requested_permissions(request)
    granted = [p for p in wanted if p in allowed]
    sys.stderr.write("iam stub: wanted=%d granted=%d\n" % (len(wanted), len(granted)))
    return encode(granted)


handler = grpc.method_handlers_generic_handler(
    "google.iam.v1.IAMPolicy",
    {"TestIamPermissions": grpc.unary_unary_rpc_method_handler(test_iam_permissions)},
)
server = grpc.server(futures.ThreadPoolExecutor(max_workers=4))
server.add_generic_rpc_handlers((handler,))
server.add_insecure_port("0.0.0.0:9091")
server.start()
server.wait_for_termination()
