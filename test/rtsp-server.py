#!/usr/bin/env python3
"""Test-only RTSP/1.0 server for scripts/smoke.sh (Python stdlib only; never shipped).

Serves one MPEG-TS fixture (H.264 + ADTS AAC) as an RTSP session so the FFmpeg RTSP *client*
(DESCRIBE / SETUP / PLAY, as used by qhd-live-stream-input against IP cameras) can be exercised:
  - H.264 as RFC 6184 (single NAL / FU-A), AAC as RFC 3640 mpeg4-generic AAC-hbr
  - RTP over TCP (interleaved) or UDP, whichever transport the client requests in SETUP
  - optional HTTP Digest authentication (no qop) on DESCRIBE / SETUP / PLAY
  - media paced in real time, then one RTCP BYE per track so the client reaches EOF
Binds 127.0.0.1 only, accepts a single client connection and exits when it closes.

usage: rtsp-server.py <port> <fixture.ts> <ready-file> <events-file> [<credentials-file>]
  credentials-file: a single line "user:password" (Digest auth is required when given)
  events-file:      receives non-secret lines such as auth=ok, auth=rejected, transport=udp, sent=...
"""
import base64
import hashlib
import re
import secrets
import socket
import struct
import sys
import threading
import time

AAC_RATES = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 7350]
RTP_MTU = 1400
REALM = "qhd-live-smoke"


def parse_ts(path):
    """Returns ([(pts90k, h264_annexb_bytes)], [(pts90k, adts_bytes)]) from a single-program MPEG-TS."""
    data = open(path, "rb").read()
    pmt_pid = vpid = apid = None
    pes = {}
    for off in range(0, len(data) - 187, 188):
        pkt = data[off:off + 188]
        if pkt[0] != 0x47:
            raise ValueError("lost MPEG-TS sync")
        pusi = pkt[1] & 0x40
        pid = ((pkt[1] & 0x1F) << 8) | pkt[2]
        afc = (pkt[3] >> 4) & 3
        i = 4 + (1 + pkt[4] if afc & 2 else 0)
        if not afc & 1:
            continue
        payload = pkt[i:]
        if pid == 0 and pusi:
            sec = payload[1 + payload[0]:]
            end = 3 + (((sec[1] & 0x0F) << 8) | sec[2]) - 4
            for j in range(8, end, 4):
                if (sec[j] << 8) | sec[j + 1]:
                    pmt_pid = ((sec[j + 2] & 0x1F) << 8) | sec[j + 3]
        elif pid == pmt_pid and pusi and vpid is None:
            sec = payload[1 + payload[0]:]
            end = 3 + (((sec[1] & 0x0F) << 8) | sec[2]) - 4
            j = 12 + (((sec[10] & 0x0F) << 8) | sec[11])
            while j < end:
                es_pid = ((sec[j + 1] & 0x1F) << 8) | sec[j + 2]
                if sec[j] == 0x1B:
                    vpid = es_pid
                elif sec[j] == 0x0F:
                    apid = es_pid
                j += 5 + (((sec[j + 3] & 0x0F) << 8) | sec[j + 4])
        elif pid in (vpid, apid):
            units = pes.setdefault(pid, [])
            if pusi:
                b = payload[9:14]
                pts = ((b[0] >> 1) & 7) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1
                units.append([pts, bytearray(payload[9 + payload[8]:])])
            elif units:
                units[-1][1] += payload
    if vpid is None or apid is None:
        raise ValueError("fixture must contain one H.264 and one ADTS AAC stream")
    return pes.get(vpid, []), pes.get(apid, [])


def split_nals(buf):
    starts, i = [], buf.find(b"\x00\x00\x01")
    while i != -1:
        starts.append(i + 3)
        i = buf.find(b"\x00\x00\x01", i + 3)
    nals = []
    for k, s in enumerate(starts):
        e = starts[k + 1] - 3 if k + 1 < len(starts) else len(buf)
        nal = bytes(buf[s:e]).rstrip(b"\x00")
        if nal:
            nals.append(nal)
    return nals


def h264_payloads(nals):
    out = []
    for nal in nals:
        if len(nal) <= RTP_MTU:
            out.append(nal)
            continue
        fu_indicator = (nal[0] & 0x60) | 28
        data, first = nal[1:], True
        while data:
            chunk, data = data[:RTP_MTU - 2], data[RTP_MTU - 2:]
            fu_header = (nal[0] & 0x1F) | (0x80 if first else 0) | (0x40 if not data else 0)
            out.append(bytes([fu_indicator, fu_header]) + chunk)
            first = False
    return out


def adts_frames(buf):
    frames, cfg, i = [], None, 0
    while i + 7 <= len(buf):
        if buf[i] != 0xFF or (buf[i + 1] & 0xF6) != 0xF0:
            raise ValueError("bad ADTS header")
        header_len = 7 if buf[i + 1] & 1 else 9
        cfg = ((buf[i + 2] >> 6) + 1, (buf[i + 2] >> 2) & 0x0F, ((buf[i + 2] & 1) << 2) | (buf[i + 3] >> 6))
        frame_len = ((buf[i + 3] & 3) << 11) | (buf[i + 4] << 3) | (buf[i + 5] >> 5)
        frames.append(bytes(buf[i + header_len:i + frame_len]))
        i += frame_len
    return frames, cfg


def build_media(path):
    """Returns (sdp_fmtp_video, aac_cfg, schedule) with schedule = sorted [(t_sec, track, [(payload, marker, rtp_ts)])]."""
    video, audio = parse_ts(path)
    base = min(video[0][0], audio[0][0])
    sps = pps = None
    schedule = []
    for pts, buf in video:
        nals = [n for n in split_nals(buf) if n[0] & 0x1F != 9]  # drop access unit delimiters
        for n in nals:
            if n[0] & 0x1F == 7:
                sps = n
            elif n[0] & 0x1F == 8:
                pps = n
        payloads = h264_payloads(nals)
        ts = (pts - base) & 0xFFFFFFFF
        schedule.append(((pts - base) / 90000.0, 0,
                         [(p, k == len(payloads) - 1, ts) for k, p in enumerate(payloads)]))
    cfg = None
    for pts, buf in audio:
        frames, cfg = adts_frames(buf)
        rate = AAC_RATES[cfg[1]]
        for k, frame in enumerate(frames):
            ts = ((pts - base) * rate // 90000 + k * 1024) & 0xFFFFFFFF
            au = struct.pack(">HH", 16, len(frame) << 3) + frame
            schedule.append(((pts - base) / 90000.0 + k * 1024.0 / rate, 1, [(au, True, ts)]))
    if sps is None or pps is None or cfg is None:
        raise ValueError("fixture lacks SPS/PPS or AAC frames")
    schedule.sort(key=lambda e: (e[0], e[1]))
    fmtp = "packetization-mode=1;profile-level-id=%s;sprop-parameter-sets=%s,%s" % (
        sps[1:4].hex(), base64.b64encode(sps).decode(), base64.b64encode(pps).decode())
    return fmtp, cfg, schedule


class Session:
    def __init__(self, conn, fixture, events, creds):
        self.conn = conn
        self.events = events
        self.creds = creds
        self.nonce = secrets.token_hex(16)
        self.lock = threading.Lock()
        self.fmtp, self.aac_cfg, self.schedule = build_media(fixture)
        self.tracks = {}  # track id -> dict(tcp=(rtp_ch, rtcp_ch)) or dict(udp=(rtp_sock, rtcp_sock, rtp_addr, rtcp_addr))
        self.sender = None
        self.closing = threading.Event()

    def log(self, line):
        with open(self.events, "a") as f:
            f.write(line + "\n")

    def send_raw(self, data):
        with self.lock:
            self.conn.sendall(data)

    def reply(self, cseq, status="200 OK", headers=(), body=b""):
        lines = ["RTSP/1.0 " + status, "CSeq: " + cseq, "Server: qhd-live-smoke"]
        lines += list(headers)
        if body:
            lines.append("Content-Length: %d" % len(body))
        self.send_raw(("\r\n".join(lines) + "\r\n\r\n").encode() + body)

    def authorized(self, method, headers):
        if self.creds is None:
            return True
        value = headers.get("authorization", "")
        if not value.lower().startswith("digest "):
            return False
        params = {m.group(1).lower(): m.group(3) if m.group(3) is not None else m.group(2)
                  for m in re.finditer(r'(\w+)=("([^"]*)"|[^,\s]+)', value[7:])}
        user, password = self.creds
        md5 = lambda s: hashlib.md5(s.encode()).hexdigest()
        ha1 = md5("%s:%s:%s" % (user, REALM, password))
        ha2 = md5("%s:%s" % (method, params.get("uri", "")))
        expected = md5("%s:%s:%s" % (ha1, self.nonce, ha2))
        return (params.get("username") == user and params.get("nonce") == self.nonce
                and secrets.compare_digest(params.get("response", ""), expected))

    def handle(self, method, uri, headers):
        cseq = headers.get("cseq", "0")
        if method in ("DESCRIBE", "SETUP", "PLAY"):
            if not self.authorized(method, headers):
                self.log("auth=rejected method=%s" % method)
                self.reply(cseq, "401 Unauthorized",
                           ['WWW-Authenticate: Digest realm="%s", nonce="%s"' % (REALM, self.nonce)])
                return
            if self.creds is not None:
                self.log("auth=ok method=%s" % method)
        if method == "OPTIONS":
            self.reply(cseq, headers=["Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN, GET_PARAMETER"])
        elif method == "DESCRIBE":
            obj, sr, ch = self.aac_cfg
            config = (obj << 11) | (sr << 7) | (ch << 3)
            sdp = "\r\n".join([
                "v=0", "o=- 0 0 IN IP4 127.0.0.1", "s=qhd-live-smoke", "c=IN IP4 127.0.0.1", "t=0 0",
                "a=control:*",
                "m=video 0 RTP/AVP 96", "a=rtpmap:96 H264/90000", "a=fmtp:96 " + self.fmtp, "a=control:trackID=0",
                "m=audio 0 RTP/AVP 97", "a=rtpmap:97 MPEG4-GENERIC/%d/%d" % (AAC_RATES[sr], ch),
                "a=fmtp:97 streamtype=5;profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;"
                "indexdeltalength=3;config=%04x" % config,
                "a=control:trackID=1", ""]).encode()
            self.reply(cseq, headers=["Content-Base: %s/" % uri.rstrip("/"), "Content-Type: application/sdp"],
                       body=sdp)
        elif method == "SETUP":
            track = 1 if uri.rstrip("/").endswith("trackID=1") else 0
            transport = headers.get("transport", "")
            m_tcp = re.search(r"interleaved=(\d+)-(\d+)", transport)
            m_udp = re.search(r"client_port=(\d+)-(\d+)", transport)
            if "RTP/AVP/TCP" in transport and m_tcp:
                self.tracks[track] = {"tcp": (int(m_tcp.group(1)), int(m_tcp.group(2)))}
                self.log("transport=tcp track=%d" % track)
                reply_transport = "RTP/AVP/TCP;unicast;interleaved=%s-%s" % m_tcp.groups()
            elif m_udp:
                rtp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                rtcp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                rtp_sock.bind(("127.0.0.1", 0))
                rtcp_sock.bind(("127.0.0.1", 0))
                self.tracks[track] = {"udp": (rtp_sock, rtcp_sock, ("127.0.0.1", int(m_udp.group(1))),
                                              ("127.0.0.1", int(m_udp.group(2))))}
                self.log("transport=udp track=%d" % track)
                reply_transport = "RTP/AVP;unicast;client_port=%s-%s;server_port=%d-%d" % (
                    m_udp.group(1), m_udp.group(2), rtp_sock.getsockname()[1], rtcp_sock.getsockname()[1])
            else:
                self.reply(cseq, "461 Unsupported Transport")
                return
            self.reply(cseq, headers=["Transport: " + reply_transport, "Session: 5f1e0001;timeout=60"])
        elif method == "PLAY":
            self.reply(cseq, headers=["Session: 5f1e0001", "Range: npt=0.000-"])
            if self.sender is None:
                self.sender = threading.Thread(target=self.stream, daemon=True)
                self.sender.start()
        elif method in ("TEARDOWN", "GET_PARAMETER"):
            self.reply(cseq, headers=["Session: 5f1e0001"])
            if method == "TEARDOWN":
                self.closing.set()
        else:
            self.reply(cseq, "405 Method Not Allowed")

    def emit(self, track, packet, rtcp=False):
        t = self.tracks.get(track)
        if t is None:
            return
        if "tcp" in t:
            ch = t["tcp"][1 if rtcp else 0]
            self.send_raw(struct.pack(">cBH", b"$", ch, len(packet)) + packet)
        else:
            rtp_sock, rtcp_sock, rtp_addr, rtcp_addr = t["udp"]
            (rtcp_sock if rtcp else rtp_sock).sendto(packet, rtcp_addr if rtcp else rtp_addr)

    def stream(self):
        ssrc = {0: 0x5EED0001, 1: 0x5EED0002}
        seq = {0: 1000, 1: 2000}
        counts = {0: 0, 1: 0}
        start = time.monotonic()
        try:
            for t_sec, track, packets in self.schedule:
                delay = start + t_sec - time.monotonic()
                if delay > 0:
                    time.sleep(delay)
                for payload, marker, ts in packets:
                    header = struct.pack(">BBHII", 0x80, (0x80 if marker else 0) | (96 + track),
                                         seq[track] & 0xFFFF, ts, ssrc[track])
                    seq[track] += 1
                    self.emit(track, header + payload)
                counts[track] += 1
            self.log("sent video_units=%d audio_frames=%d" % (counts[0], counts[1]))
            for attempt in range(2):  # a second BYE guards against a lost UDP datagram
                time.sleep(0.2)
                for track in (0, 1):
                    # Compound RTCP: empty RR + BYE (FFmpeg ignores RTCP datagrams shorter than 12 bytes).
                    rr_bye = struct.pack(">BBHI", 0x80, 201, 1, ssrc[track]) + struct.pack(">BBHI", 0x81, 203, 1, ssrc[track])
                    try:
                        self.emit(track, rr_bye, rtcp=True)
                    except OSError:
                        if attempt == 0:
                            raise  # the backup BYE may race the client closing after the first one
                if attempt == 0:
                    self.log("bye")
        except OSError as e:
            self.log("send_error=%s" % type(e).__name__)

    def run(self):
        buf = b""
        self.conn.settimeout(20.0)
        while not self.closing.is_set():
            try:
                data = self.conn.recv(65536)
            except (socket.timeout, OSError):
                break
            if not data:
                break
            buf += data
            while buf:
                if buf[:1] == b"$":  # interleaved RTCP from the client (receiver reports): discard
                    if len(buf) < 4:
                        break
                    size = struct.unpack(">H", buf[2:4])[0]
                    if len(buf) < 4 + size:
                        break
                    buf = buf[4 + size:]
                    continue
                end = buf.find(b"\r\n\r\n")
                if end < 0:
                    break
                lines = buf[:end].decode("utf-8", "replace").split("\r\n")
                headers = {}
                for line in lines[1:]:
                    if ":" in line:
                        k, v = line.split(":", 1)
                        headers[k.strip().lower()] = v.strip()
                body_len = int(headers.get("content-length", "0"))
                if len(buf) < end + 4 + body_len:
                    break
                buf = buf[end + 4 + body_len:]
                parts = lines[0].split(" ")
                if len(parts) >= 2:
                    self.handle(parts[0], parts[1], headers)
        if self.sender is not None:
            self.sender.join(timeout=5.0)
        self.conn.close()
        for t in self.tracks.values():
            for s in t.get("udp", ())[:2]:
                s.close()


def main():
    port, fixture, ready_file, events = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
    creds = None
    if len(sys.argv) > 5:
        user, _, password = open(sys.argv[5]).read().strip().partition(":")
        creds = (user, password)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(1)
    srv.settimeout(15.0)
    with open(ready_file, "w") as f:
        f.write("ready\n")
    try:
        conn, _ = srv.accept()
    except socket.timeout:
        sys.stderr.write("rtsp-server: timed out waiting for client\n")
        sys.exit(1)
    finally:
        srv.close()
    Session(conn, fixture, events, creds).run()


if __name__ == "__main__":
    main()
