"""Local & LAN HTTP server for the Geo-to-Oxy mobile web app.

Binds to 0.0.0.0 on the first available port (avoiding Windows WinError 10013
excluded ports like 8080) so an Android phone on the same Wi-Fi network can
open and install the PWA.
"""

import http.server
import pathlib
import socket
import socketserver
import webbrowser
from functools import partial

WEB_DIR = pathlib.Path(__file__).resolve().parent
CANDIDATE_PORTS = [8765, 8766, 8888, 9000, 9090, 5500, 0]


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    pass


class ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True


def detect_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"


def start_server(open_browser: bool = True) -> None:
    handler = partial(QuietHandler, directory=str(WEB_DIR))
    httpd = None

    for port in CANDIDATE_PORTS:
        try:
            httpd = ReusableTCPServer(("0.0.0.0", port), handler)
            break
        except OSError:
            continue

    if httpd is None:
        raise RuntimeError("Could not bind any port on 0.0.0.0")

    bound_port = httpd.server_address[1]
    lan_ip = detect_lan_ip()
    local_url = f"http://localhost:{bound_port}"
    lan_url = f"http://{lan_ip}:{bound_port}"

    print(f"Serving {WEB_DIR}")
    print(f"  PC URL          : {local_url}")
    print(f"  Android Wi-Fi   : {lan_url}")
    print("\nAndroid 13 / MIUI 14 setup:")
    print(f"  1. On phone Chrome, open: {lan_url}")
    print("  2. Tap 'Install' inside the app for 1-tap Chrome flag & MIUI 14 permissions.")
    print("  3. If phone cannot reach PC, allow inbound TCP port", bound_port, "in Windows Firewall.")
    print("Press Ctrl+C to stop.")

    if open_browser:
        try:
            webbrowser.open(local_url)
        except Exception:
            pass

    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nServer stopped.")
    finally:
        httpd.server_close()


if __name__ == "__main__":
    start_server()
