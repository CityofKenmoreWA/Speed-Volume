"""Start the dashboard (what the kenmore-dashboard systemd service runs).

Loads config.yaml, sets the environment, then replaces itself with Streamlit
listening on 127.0.0.1:<app_port>. nginx is what the outside world talks to, on
port 80, so the internal port is never exposed.

    .venv/bin/python launcher/serve.py
"""
from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import settings  # noqa: E402


def main() -> int:
    try:
        cfg = settings.load()
    except settings.ConfigError as e:
        print(f"config.yaml: {e}", file=sys.stderr, flush=True)
        return 3
    settings.apply(cfg)
    if not os.path.isdir(cfg["data_dir"]):
        # Start anyway: the page explains the problem, and the service does not
        # crash-loop while someone fixes the mount.
        print(f"WARNING: data_dir is not reachable: {cfg['data_dir']}", file=sys.stderr, flush=True)

    os.chdir(settings.ROOT)          # so Streamlit finds .streamlit/config.toml
    args = [sys.executable, "-m", "streamlit", "run", os.path.join("app", "streamlit_app.py"),
            "--server.address", "127.0.0.1",
            "--server.port", str(cfg["server"]["app_port"]),
            "--server.headless", "true"]
    pub = cfg["server"]["public_port"]
    link = "http://<server-ip>" + ("" if pub == 80 else f":{pub}")
    print(f"Starting dashboard. Public link: {link}  (nginx on port {pub}; the app itself "
          f"listens on 127.0.0.1:{cfg['server']['app_port']}, which is internal only)  "
          f"data: {cfg['data_dir']}", flush=True)
    os.execv(sys.executable, args)
    return 0  # not reached


if __name__ == "__main__":
    raise SystemExit(main())
