#!/usr/bin/env python3
"""Inspect the default Galley Proof profile without claiming a workspace or reading drafts."""

import argparse
import json
from pathlib import Path
import socket
import uuid


def endpoint():
    return Path.home() / "Library/Application Support/Galley Proof/control.sock"


def exchange(path, request):
    line = json.dumps(request, separators=(",", ":")).encode() + b"\n"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(5)
        client.connect(str(path))
        client.sendall(line)
        with client.makefile("rb") as stream:
            data = stream.readline(8 * 1024 * 1024)
    if not data.endswith(b"\n"):
        raise ValueError("Missing or oversized reply")
    reply = json.loads(data)
    if reply.get("protocolVersion") != 3 or reply.get("profile") != "default":
        raise ValueError("Expected protocol 3 on the default profile")
    if reply.get("ok") is not True or reply.get("running") is not True:
        raise ValueError(reply.get("error", "Viewer unavailable"))
    return reply


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path, nargs="?", help="Check for unsaved edits to this file")
    args = parser.parse_args()
    path = endpoint()
    try:
        exchange(path, {"command": "list", "listDetail": "probe"})
        # This example has no prior state and does not take out an editing lease.
        response = exchange(path, {
            "command": "review", "protocolVersion": 3, "profile": "default",
            "sessionID": str(uuid.uuid4()), "clientID": str(uuid.uuid4()),
            "requestID": str(uuid.uuid4()), "review": {"action": "state"},
        })
        print("Protocol 3, default profile. Workspaces for this new session:",
              len(response["review"].get("workspaces", [])))
        if args.file:
            result = exchange(path, {"command": "checkDirty", "protocolVersion": 3,
                                     "path": str(args.file.resolve())})
            if type(result.get("dirty")) is not bool:
                raise ValueError("Viewer did not report an editor state")
            print("Unsaved edits" if result["dirty"] else "No unsaved edits reported")
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"Galley Proof: {error}\n")


if __name__ == "__main__":
    main()
