#!/usr/bin/env python3
"""UDP syslog in, one JSON object per line out (/events/events.json).

Everything before the first "{" (the syslog header) is dropped. In Falco events
the dots in the names of output_fields become underscores: Wazuh's decoders read
a dot as a level ("k8s.ns.name"). Standard library only.
"""
import json
import logging.handlers
import socketserver
import time

LIMIT = 60000  # bytes; the agent cuts longer lines
seen = {"written": 0, "dropped": 0}

out = logging.getLogger("events")
out.setLevel(logging.INFO)
out.propagate = False
out.addHandler(logging.handlers.RotatingFileHandler("/events/events.json", maxBytes=40_000_000, backupCount=1))


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        text = self.request[0].decode("utf-8", errors="replace")
        try:
            event = json.loads(text[text.index("{"):].strip("\x00\r\n "))
        except ValueError:
            event = None
        if not isinstance(event, dict):
            seen["dropped"] += 1
            print(f"dropped a datagram of {len(text)} characters without a JSON object", flush=True)
            return
        fields = event.get("output_fields")
        if isinstance(fields, dict):
            event["output_fields"] = {k.replace(".", "_"): v for k, v in fields.items()}
        # Not needed by any rule, and long.
        event.pop("annotations", None)
        line = json.dumps(event, separators=(",", ":"))
        if len(line) > LIMIT:
            seen["dropped"] += 1
            print(f"dropped an event of {len(line)} characters", flush=True)
            return
        out.info(line)
        seen["written"] += 1


class Server(socketserver.UDPServer):
    max_packet_size = 65535
    allow_reuse_address = True
    last = 0.0

    def service_actions(self):
        if time.time() - self.last > 3600:
            print(f"last hour: {seen['written']} written, {seen['dropped']} dropped", flush=True)
            seen.update(written=0, dropped=0)
            self.last = time.time()


if __name__ == "__main__":
    Server(("", 5514), Handler).serve_forever()
