#!/usr/bin/env python3
from __future__ import annotations

import argparse
import base64
import http.client
import json
import re
import time
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

direct_http = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def read_define(source: str, name: str) -> str:
    match = re.search(
        rf'^\s*#define\s+{re.escape(name)}\s+"([^"]+)"\s*$',
        source,
        re.MULTILINE,
    )
    if not match:
        raise ValueError(f"{name} is missing from the OTA secrets file.")
    return match.group(1)


def fetch_info(host: str, timeout: float = 5) -> dict:
    with direct_http.open(f"http://{host}/api/info", timeout=timeout) as response:
        return json.load(response)


def validate_firmware(firmware: bytes, board: str) -> None:
    if len(firmware) < 4096 or firmware[0] != 0xE9:
        raise ValueError("The selected file is not an Espressif firmware image.")
    chip_id = int.from_bytes(firmware[12:14], "little")
    is_s3 = "esp32-s3" in board.lower()
    if not is_s3 and "esp8266" not in board.lower():
        raise ValueError("The device did not identify a supported board.")
    if is_s3 != (chip_id == 9):
        raise ValueError(f"The firmware image does not match board {board}.")


def multipart_body(firmware: bytes, boundary: str) -> bytes:
    prefix = (
        f"--{boundary}\r\n"
        'Content-Disposition: form-data; name="firmware"; filename="firmware.bin"\r\n'
        "Content-Type: application/octet-stream\r\n\r\n"
    ).encode()
    return prefix + firmware + f"\r\n--{boundary}--\r\n".encode()


def upload(host: str, firmware: bytes, username: str, password: str) -> None:
    boundary = f"aiclock-ota-{uuid.uuid4()}"
    request = urllib.request.Request(
        f"http://{host}/update",
        data=multipart_body(firmware, boundary),
        method="POST",
    )
    request.add_header("Content-Type", f"multipart/form-data; boundary={boundary}")
    token = base64.b64encode(f"{username}:{password}".encode()).decode()
    request.add_header("Authorization", f"Basic {token}")
    with direct_http.open(request, timeout=120) as response:
        if response.status < 200 or response.status >= 300:
            raise RuntimeError(f"The device returned HTTP {response.status}.")


def wait_until_online(host: str, attempts: int = 120, *, board: str | None = None,
                      version: str | None = None) -> dict:
    deadline = time.monotonic() + 360
    time.sleep(3)
    for _ in range(attempts):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            info = fetch_info(host, timeout=min(6, remaining))
            if (board is None or info.get("board") == board) and (version is None or info.get("fw") == version):
                return info
        except (OSError, http.client.HTTPException, json.JSONDecodeError):
            pass
        time.sleep(2)
    raise TimeoutError("Upload was accepted, but the expected board and firmware could not be confirmed.")


def restore_display(host: str, before: dict, after: dict) -> None:
    mode = before.get("mode")
    if after.get("mode") != "weather" or mode not in ("music", "stock", "portfolio", "salary", "printer"):
        return
    request = urllib.request.Request(f"http://{host}/api/display",
                                     data=urllib.parse.urlencode({"mode": mode}).encode(), method="POST")
    try:
        with direct_http.open(request, timeout=10) as response:
            response.read()
        if fetch_info(host, timeout=8).get("mode") != mode:
            raise OSError("display selection did not take effect")
    except (OSError, http.client.HTTPException, ValueError) as error:
        raise RuntimeError(f"Firmware is online. Could not confirm the previous display ({mode}).") from error
    print(f"Restored display: {mode}.")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Upload AIClock firmware over the authenticated local OTA endpoint."
    )
    parser.add_argument("host", help="Device IP address or hostname")
    parser.add_argument("firmware", type=Path, help="Matching firmware.bin")
    parser.add_argument("--expect-version", help="Wait until the device reports this firmware version")
    parser.add_argument(
        "--secrets",
        type=Path,
        default=Path("firmware/include/ota_secrets.h"),
        help="Header containing OTA_USERNAME and OTA_PASSWORD",
    )
    args = parser.parse_args()

    host = args.host.strip().removeprefix("http://").rstrip("/")
    firmware = args.firmware.expanduser().read_bytes()
    secrets = args.secrets.expanduser().read_text()
    username = read_define(secrets, "OTA_USERNAME")
    password = read_define(secrets, "OTA_PASSWORD")

    before = fetch_info(host)
    board = str(before.get("board", ""))
    validate_firmware(firmware, board)
    print(f"Uploading {len(firmware)} bytes to {host} ({board})...", flush=True)
    upload(host, firmware, username, password)
    print("Upload accepted. Waiting for the device to restart...", flush=True)
    after = wait_until_online(host, board=board, version=args.expect_version)
    print(f"Device online: firmware {after.get('fw', '?')}, IP {after.get('ip', host)}")
    restore_display(host, before, after)


if __name__ == "__main__":
    main()
