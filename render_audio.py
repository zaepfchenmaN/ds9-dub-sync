#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
render_audio.py - Setzt den Segment-Plan in einen ffmpeg-filter_complex um und
baut die finale deutsche Tonspur (5.1) sample-genau zusammen.

Eingang : bereits PAL-gestreckte deutsche 5.1-Spur (FLAC) + Plan-CSV
Plan-Ops: SEG;start;end   Segment aus der gestreckten Spur (Sekunden)
          SIL;dauer        Stille (5.1) einfuegen
Ausgang : filter_complex-String (stdout), den das Bash-Skript an ffmpeg gibt.

Stille wird mit anullsrc im selben Channel-Layout/Samplerate erzeugt und an der
richtigen Stelle einkonkateniert -> keine Tonhoehen-/Tempo-Artefakte.
"""
import sys, argparse


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("plan")
    ap.add_argument("--layout", default="5.1")
    ap.add_argument("--rate", type=int, default=48000)
    ap.add_argument("--pre-stretch", type=float, default=0.0,
                    help="PAL-Faktor: streckt die Quelle vor dem Schneiden "
                         "in DEMSELBEN Lauf (spart das Zwischen-FLAC). 0=aus.")
    ap.add_argument("--in", dest="instream", default="0:a",
                    help="Eingangs-Stream-Label fuer den filter (z.B. 0:1 oder 0:a)")
    a = ap.parse_args()

    # Plan einlesen
    ops = []
    with open(a.plan, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            p = line.split(";")
            if p[0] == "SEG" and float(p[2]) - float(p[1]) > 0.001:
                ops.append(("SEG", float(p[1]), float(p[2])))
            elif p[0] == "SIL" and float(p[1]) > 0.001:
                ops.append(("SIL", float(p[1])))
    if not ops:
        print("FEHLER: leerer Plan", file=sys.stderr); sys.exit(1)

    n_seg = sum(1 for o in ops if o[0] == "SEG")
    parts = []

    # Quelle bereitstellen: optional vorstrecken, dann via asplit je SEG kopieren.
    # So wird die Quelle nur EINMAL dekodiert/gestreckt (kein Zwischen-FLAC).
    if a.pre_stretch > 0:
        newrate = int(a.rate * a.pre_stretch)
        src = f"[{a.instream}]asetrate={newrate},aresample={a.rate}"
    else:
        src = f"[{a.instream}]anull"
    split_labels = "".join(f"[src{i}]" for i in range(n_seg))
    parts.append(f"{src},asplit={n_seg}{split_labels}")

    labels = []
    seg_i = sil_i = 0
    for op in ops:
        if op[0] == "SEG":
            lbl = f"s{seg_i}"
            parts.append(f"[src{seg_i}]atrim=start={op[1]:.3f}:end={op[2]:.3f},"
                         f"asetpts=PTS-STARTPTS[{lbl}]")
            labels.append(lbl); seg_i += 1
        else:
            lbl = f"g{sil_i}"
            parts.append(f"anullsrc=channel_layout={a.layout}:sample_rate={a.rate},"
                         f"atrim=duration={op[1]:.3f},asetpts=PTS-STARTPTS[{lbl}]")
            labels.append(lbl); sil_i += 1

    concat_in = "".join(f"[{l}]" for l in labels)
    parts.append(f"{concat_in}concat=n={len(labels)}:v=0:a=1[out]")
    sys.stdout.write(";".join(parts))


if __name__ == "__main__":
    main()
