#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
vobsub_forced.py - Liest ein VobSub-Paar (.idx/.sub) und prueft pro Untertitel
(Subpicture/SPU), ob das DVD-Forced-Flag gesetzt ist.

DVD-SPU Display-Control-Befehle:
   0x00 FSTA_DSP  Forced Start Display  -> forced!
   0x01 STA_DSP   Start Display         -> normal
Ein Subpicture gilt als forced, wenn seine Control-Sequenz 0x00 enthaelt.

Aufruf:  python vobsub_forced.py BASIS   (ohne .idx/.sub-Endung)
Optionen: --list-forced  gibt die Zeitstempel der forced-Cues aus
Ausgabe (letzte Zeile): RESULT total=<n> forced=<m>
"""
import sys, struct, argparse, re


def read_idx(path):
    """Liest timestamp+filepos-Paare aus der .idx."""
    cues = []
    with open(path, "r", encoding="latin-1") as f:
        for line in f:
            m = re.match(r"timestamp:\s*(\d+):(\d+):(\d+):(\d+),\s*filepos:\s*([0-9a-fA-F]+)", line)
            if m:
                h, mi, s, ms, pos = m.groups()
                t = int(h) * 3600 + int(mi) * 60 + int(s) + int(ms) / 1000.0
                cues.append((t, int(pos, 16)))
    return cues


def read_spu_payload(sub, start, next_start):
    """Sammelt aus den MPEG-PS-Paketen ab 'start' die SPU-Nutzdaten
    (private_stream_1, substream 0x20-0x3F) bis zum naechsten Cue."""
    data = bytearray()
    pos = start
    end = next_start if next_start else len(sub)
    while pos < end and pos < len(sub):
        if sub[pos:pos + 3] != b"\x00\x00\x01":
            pos += 1
            continue
        sid = sub[pos + 3]
        if sid == 0xBA:          # Pack header
            pos += 14
            continue
        if sid == 0xBD:          # private_stream_1 (Subpictures)
            plen = struct.unpack(">H", sub[pos + 4:pos + 6])[0]
            hdr_len = sub[pos + 8]
            payload_start = pos + 9 + hdr_len
            payload_end = pos + 6 + plen
            # erstes Byte = substream-id (ueberspringen, nur beim ersten Paket)
            chunk = sub[payload_start:payload_end]
            if chunk and 0x20 <= chunk[0] <= 0x3F:
                chunk = chunk[1:]
            data += chunk
            pos = payload_end
        else:
            # anderes PES: ueberspringen
            if sub[pos + 4:pos + 6]:
                plen = struct.unpack(">H", sub[pos + 4:pos + 6])[0]
                pos += 6 + plen
            else:
                pos += 4
    return bytes(data)


def spu_is_forced(spu):
    """Parst die Display-Control-Sequenz und prueft auf 0x00 (FSTA_DSP)."""
    if len(spu) < 4:
        return False
    dcsqt_off = struct.unpack(">H", spu[2:4])[0]
    pos = dcsqt_off
    guard = 0
    while pos + 4 <= len(spu) and guard < 50:
        guard += 1
        # 2 Bytes delay, 2 Bytes naechster DCSQ-Offset
        next_off = struct.unpack(">H", spu[pos + 2:pos + 4])[0]
        i = pos + 4
        while i < len(spu):
            cmd = spu[i]; i += 1
            if cmd == 0x00:               # FSTA_DSP -> forced
                return True
            elif cmd == 0x01:             # STA_DSP
                pass
            elif cmd == 0x02:             # STP_DSP
                pass
            elif cmd == 0x03:             # SET_COLOR
                i += 2
            elif cmd == 0x04:             # SET_CONTR
                i += 2
            elif cmd == 0x05:             # SET_DAREA
                i += 6
            elif cmd == 0x06:             # SET_DSPXA
                i += 4
            elif cmd == 0x07:             # CHG_COLCON
                sz = struct.unpack(">H", spu[i:i + 2])[0]; i += sz
            elif cmd == 0xFF:             # CMD_END
                break
            else:
                break
        if next_off == pos or next_off == 0:
            break
        pos = next_off
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("base", help="Basisname ohne .idx/.sub")
    ap.add_argument("--list-forced", action="store_true")
    a = ap.parse_args()

    cues = read_idx(a.base + ".idx")
    with open(a.base + ".sub", "rb") as f:
        sub = f.read()

    total = len(cues)
    forced = []
    for idx, (t, pos) in enumerate(cues):
        nxt = cues[idx + 1][1] if idx + 1 < len(cues) else None
        spu = read_spu_payload(sub, pos, nxt)
        if spu_is_forced(spu):
            forced.append(t)

    if a.list_forced:
        for t in forced:
            print("  forced @ %02d:%02d:%06.3f" % (int(t // 3600), int((t % 3600) // 60), t % 60))
    print("RESULT total=%d forced=%d" % (total, len(forced)))


if __name__ == "__main__":
    main()
