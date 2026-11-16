#!/usr/bin/env python3
"""Stand in for the phone on redil-voice's audio port.

Streams a wav as one spoken segment, in real time like a phone would, saves
the conductor's spoken answer as a wav and reports the time from
`speech_end` to the first audio frame back.

    scripts/voice_probe.py <wav> [--port 7463] [--out answer.wav] [--then <wav> ...]
        [--barge-after 0.5] [--listen 30]

The wav must be mono 16-bit; it is resampled to 16 kHz if it is not. Needs
libopus (libopus.so.0) only: Opus goes through ctypes.
"""
import argparse
import ctypes
import json
import socket
import struct
import sys
import threading
import time
import wave
from array import array

MIC_RATE = 16000
SPEAKER_RATE = 24000
PACKET_MS = 20

opus = ctypes.CDLL("libopus.so.0")
opus.opus_encoder_create.restype = ctypes.c_void_p
opus.opus_decoder_create.restype = ctypes.c_void_p
opus.opus_encode.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_char_p, ctypes.c_int32]
opus.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int]
OPUS_APPLICATION_VOIP = 2048

KINDS = {0x81: "ready", 0x82: "thinking", 0x83: "say_start", 0x84: "audio", 0x85: "say_end", 0x86: "error", 0x87: "about"}


def frame(kind, payload=b""):
    return struct.pack(">BI", kind, len(payload)) + payload


def read_frame(sock_file):
    """(kind, payload), or None once the host hangs up."""
    head = sock_file.read(5)
    if len(head) < 5:
        return None
    kind, length = struct.unpack(">BI", head)
    return kind, sock_file.read(length)


def load_pcm16k(path):
    with wave.open(path, "rb") as w:
        if w.getnchannels() != 1 or w.getsampwidth() != 2:
            sys.exit(f"{path}: needs mono 16-bit")
        rate = w.getframerate()
        samples = array("h", w.readframes(w.getnframes()))
    if rate == MIC_RATE:
        return samples
    out = array("h")
    step = rate / MIC_RATE
    n = int(len(samples) / step)
    for i in range(n):
        out.append(samples[min(int(i * step), len(samples) - 1)])
    return out


def encoder():
    err = ctypes.c_int()
    enc = opus.opus_encoder_create(MIC_RATE, 1, OPUS_APPLICATION_VOIP, ctypes.byref(err))
    if err.value != 0:
        sys.exit(f"opus encoder: {err.value}")
    return enc


def packets(enc, pcm):
    size = MIC_RATE * PACKET_MS // 1000
    buf = ctypes.create_string_buffer(1500)
    for at in range(0, len(pcm), size):
        chunk = pcm[at:at + size]
        chunk.extend([0] * (size - len(chunk)))
        arr = (ctypes.c_int16 * size)(*chunk)
        n = opus.opus_encode(enc, arr, size, buf, 1500)
        if n < 0:
            sys.exit(f"opus encode: {n}")
        yield buf.raw[:n]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("wav")
    parser.add_argument("--then", nargs="*", default=[], help="more segments, each sent after the answer before it ends")
    parser.add_argument("--port", type=int, default=7463)
    parser.add_argument("--out", default="answer.wav")
    parser.add_argument("--listen", type=float, default=30, help="seconds of quiet after say_end before hanging up")
    parser.add_argument("--barge-after", type=float, help="talk over the first answer this many seconds into it")
    parser.add_argument("--codec", choices=["opus", "pcm16"], default="opus")
    args = parser.parse_args()

    sock = socket.create_connection(("127.0.0.1", args.port))
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    reader = sock.makefile("rb")
    sock.sendall(frame(0x01, json.dumps({"proto": 1, "device": "voice-probe", "codec": args.codec}).encode()))
    first = read_frame(reader)
    if first is None or first[0] != 0x81:
        sys.exit(f"expected ready, got {first!r}")
    print("ready", flush=True)

    err = ctypes.c_int()
    dec = opus.opus_decoder_create(SPEAKER_RATE, 1, ctypes.byref(err))
    enc = encoder()
    pcm_out = array("h")
    marks = {"speech_end": None, "first_audio": [], "events": []}
    lock = threading.Lock()
    last_frame = [time.time()]
    first_say = threading.Event()
    quiet = threading.Event()

    def receive():
        out = (ctypes.c_int16 * (SPEAKER_RATE * 120 // 1000))()
        waiting_first = True
        while True:
            got = read_frame(reader)
            if got is None:
                quiet.set()
                return
            kind, payload = got
            now = time.time()
            last_frame[0] = now
            name = KINDS.get(kind, hex(kind))
            with lock:
                if name == "audio":
                    if waiting_first and marks["speech_end"] is not None:
                        marks["first_audio"].append(now - marks["speech_end"])
                        waiting_first = False
                    if args.codec == "pcm16":
                        pcm_out.frombytes(payload)
                    else:
                        n = opus.opus_decode(dec, payload, len(payload), out, len(out), 0)
                        if n > 0:
                            pcm_out.extend(out[:n])
                    continue
                marks["events"].append((now, name, payload.decode(errors="replace")))
            print(f"{name} {payload.decode(errors='replace')}", flush=True)
            if name == "say_start":
                first_say.set()
            if name == "say_end":
                waiting_first = True
            if name == "error":
                quiet.set()
                return

    threading.Thread(target=receive, daemon=True).start()

    def send_segment(path):
        pcm = load_pcm16k(path)
        sock.sendall(frame(0x02))
        start = time.time()
        size = MIC_RATE * PACKET_MS // 1000
        chunks = packets(enc, pcm) if args.codec == "opus" else (pcm[at:at + size].tobytes() for at in range(0, len(pcm), size))
        for n, packet in enumerate(chunks):
            target = start + n * PACKET_MS / 1000
            delay = target - time.time()
            if delay > 0:
                time.sleep(delay)
            sock.sendall(frame(0x03, packet))
        with lock:
            marks["speech_end"] = time.time()
        sock.sendall(frame(0x04))
        print(f"sent {path}: {len(pcm) / MIC_RATE:.1f} s", flush=True)

    send_segment(args.wav)
    if args.barge_after is not None:
        first_say.wait(120)
        time.sleep(args.barge_after)
        sock.sendall(frame(0x05))
        print("barge_in", flush=True)
    for path in args.then:
        if args.barge_after is None:
            first_say.wait(120)
        first_say.clear()
        send_segment(path)
    while not quiet.is_set():
        time.sleep(0.2)
        if time.time() - last_frame[0] > args.listen:
            break
    sock.sendall(frame(0x06))
    sock.close()

    with wave.open(args.out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SPEAKER_RATE)
        w.writeframes(pcm_out.tobytes())
    firsts = ", ".join(f"{t * 1000:.0f} ms" for t in marks["first_audio"]) or "none"
    print(f"answer: {len(pcm_out) / SPEAKER_RATE:.1f} s of audio in {args.out}; speech_end to first audio: {firsts}")


if __name__ == "__main__":
    main()
