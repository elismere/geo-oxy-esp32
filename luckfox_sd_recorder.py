#!/usr/bin/env python3
"""Listen for STM32 heartbeat packets on Luckfox UART and record video to SD card.

Packet format from STM32 USART2 (PA2/PA3 -> /dev/ttyS3, 256000 bps):
  [0] 0xAA, [1] 0x55, [2] 0x02 (msg_id), [3] 19 (len),
  [4] status (bit 7 = 0x80: STM_STATUS_AUTO_CAPTURE),
  [5..20] payload, [21] crc8_ccitt(bytes[2:21])

If your main Luckfox perception binary already owns /dev/ttyS3, integrate the
`STM_STATUS_AUTO_CAPTURE` (0x80) check into that binary or trigger recording via a
flag file (e.g. /tmp/auto_capture.flag) monitored by this script.
"""

import argparse
import datetime
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

STM_MAGIC_1 = 0xAA
STM_MAGIC_2 = 0x55
STM_HB_MSG_ID = 0x02
STM_HB_PAYLOAD_LEN = 19
STM_HB_FRAME_LEN = 22
STM_STATUS_AUTO_CAPTURE = 0x80


def crc8_ccitt(data: bytes) -> int:
    crc = 0x00
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if (crc & 0x80) else (crc << 1) & 0xFF
    return crc


def open_uart_raw(port: str, baud: int):
    import termios

    fd = os.open(port, os.O_RDONLY | os.O_NOCTTY | os.O_NONBLOCK)
    attrs = termios.tcgetattr(fd)
    attrs[0] = 0
    attrs[1] = 0
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[3] = 0
    attrs[6][termios.VMIN] = 0
    attrs[6][termios.VTIME] = 0

    baud_map = {
        9600: termios.B9600,
        57600: termios.B57600,
        115200: termios.B115200,
        230400: termios.B230400,
    }
    if hasattr(termios, "B256000"):
        baud_map[256000] = termios.B256000
    if baud not in baud_map:
        os.close(fd)
        raise ValueError(f"Unsupported baud rate in Python termios: {baud}")

    speed = baud_map[baud]
    termios.cfsetispeed(attrs, speed)
    termios.cfsetospeed(attrs, speed)
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    return fd


class SdRecorder:
    def __init__(self, video_dev: str, width: int, height: int, fps: int, out_dir: Path):
        self.video_dev = video_dev
        self.width = width
        self.height = height
        self.fps = fps
        self.out_dir = out_dir
        self.proc = None

    def is_recording(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def start(self) -> None:
        if self.is_recording():
            return
        self.out_dir.mkdir(parents=True, exist_ok=True)
        stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
        out_path = self.out_dir / f"capture_{stamp}.mp4"
        cmd = [
            "ffmpeg",
            "-y",
            "-f", "v4l2",
            "-framerate", str(self.fps),
            "-video_size", f"{self.width}x{self.height}",
            "-i", self.video_dev,
            "-c:v", "libx264",
            "-preset", "ultrafast",
            "-pix_fmt", "yuv420p",
            "-movflags", "+faststart",
            str(out_path),
        ]
        print(f"[REC] Starting video capture -> {out_path}", flush=True)
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    def stop(self) -> None:
        if not self.is_recording():
            self.proc = None
            return
        print("[REC] Stopping video capture...", flush=True)
        try:
            if self.proc.stdin:
                self.proc.stdin.write(b"q\n")
                self.proc.stdin.flush()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except Exception:
                self.proc.kill()
        self.proc = None


def parse_args():
    p = argparse.ArgumentParser(description="Luckfox SD video recorder controlled by STM32 Auto Capture")
    p.add_argument("--port", default="/dev/ttyS3", help="STM32 USART2 port on Luckfox")
    p.add_argument("--baud", type=int, default=256000, help="UART baud rate (default: 256000)")
    p.add_argument("--video", default="/dev/video15", help="V4L2 video device node")
    p.add_argument("--width", type=int, default=1280)
    p.add_argument("--height", type=int, default=720)
    p.add_argument("--fps", type=int, default=20)
    p.add_argument("--outdir", default="/mnt/sdcard/videos", help="SD card directory for video output")
    return p.parse_args()


def main() -> int:
    args = parse_args()
    recorder = SdRecorder(args.video, args.width, args.height, args.fps, Path(args.outdir))
    running = True

    def handle_sig(_sig, _frame):
        nonlocal running
        running = False

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    fd = open_uart_raw(args.port, args.baud)
    buf = bytearray()
    try:
        while running:
            try:
                chunk = os.read(fd, 256)
                if chunk:
                    buf.extend(chunk)
            except BlockingIOError:
                pass

            while len(buf) >= STM_HB_FRAME_LEN:
                if buf[0] != STM_MAGIC_1 or buf[1] != STM_MAGIC_2:
                    del buf[0]
                    continue
                if buf[2] != STM_HB_MSG_ID or buf[3] != STM_HB_PAYLOAD_LEN:
                    del buf[0]
                    continue

                frame = bytes(buf[:STM_HB_FRAME_LEN])
                if crc8_ccitt(frame[2:21]) != frame[21]:
                    del buf[0]
                    continue

                del buf[:STM_HB_FRAME_LEN]
                want_rec = (frame[4] & STM_STATUS_AUTO_CAPTURE) != 0
                if want_rec and not recorder.is_recording():
                    recorder.start()
                elif not want_rec and recorder.is_recording():
                    recorder.stop()

            time.sleep(0.02)
    finally:
        recorder.stop()
        os.close(fd)
    return 0


if __name__ == "__main__":
    sys.exit(main())
