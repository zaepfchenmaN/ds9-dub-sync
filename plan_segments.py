#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
plan_segments.py - Erkennt Schnittunterschiede per Audio-Kreuzkorrelation und
erzeugt einen Assemblierungs-Plan, um den deutschen Ton stueckweise auf die
englische Zeitachse zu legen.

Modell:  englische_Zeit = deutsche_Zeit + L(deutsche_Zeit)
L ist eine Treppenfunktion (innerhalb eines Plateaus konstant -> kein Drift,
nur Schnittunterschiede). Pro Stufe:
   delta > 0  -> Englisch hat Mehr-Material -> Stille in den dt. Ton einfuegen
   delta < 0  -> Deutsch hat Mehr-Material  -> dt. Ton dort kuerzen

Eingaben: REF.wav (englischer Laserdisc-Ton, 16k mono) und
          TGT.wav (englischer Ton der dt. Datei, bereits PAL-gestreckt, 16k mono)
Ausgabe:  Plan-Datei (CSV, eine Operation je Zeile) + Klartext-Report.
   SEG;<g_start>;<g_end>   Segment aus dem korrigierten dt. Ton (Sekunden)
   SIL;<dauer>             Stille einfuegen (Sekunden)
"""
import sys, argparse, json
import numpy as np
import wave


def read_wav_mono16(path):
    with wave.open(path, "rb") as w:
        sr = w.getframerate(); n = w.getnframes(); ch = w.getnchannels()
        raw = w.readframes(n)
    a = np.frombuffer(raw, dtype=np.int16).astype(np.float32)
    if ch > 1:
        a = a.reshape(-1, ch).mean(axis=1)
    return a, sr


def lag_quality(ref, tgt, sr, center_s, win_s, max_lag_s):
    """Lag (Sek) + Guete in einem Fenster. Positiver Lag: tgt frueher als ref."""
    half = int(win_s * sr // 2)
    c = int(center_s * sr)
    a = ref[max(0, c - half): c + half]
    b = tgt[max(0, c - half): c + half]
    m = min(len(a), len(b))
    if m < sr:
        return None, 0.0
    a = a[:m] - np.mean(a[:m]); b = b[:m] - np.mean(b[:m])
    nfft = 1 << int(np.ceil(np.log2(2 * m)))
    corr = np.fft.irfft(np.fft.rfft(a, nfft) * np.conj(np.fft.rfft(b, nfft)), nfft)
    ml = int(max_lag_s * sr)
    corr = np.concatenate((corr[-ml:], corr[:ml + 1]))
    lags = np.arange(-ml, ml + 1)
    idx = int(np.argmax(corr))
    q = (corr[idx] - np.mean(corr)) / (np.std(corr) + 1e-9)
    return lags[idx] / sr, float(q)


def dense_curve(ref, tgt, sr, dur, win, step, max_lag, qmin):
    pts = []
    t = 0.04 * dur
    while t < 0.97 * dur:
        L, q = lag_quality(ref, tgt, sr, t, win, max_lag)
        if L is not None and q >= qmin:
            pts.append((t, L, q))
        t += step
    return median_filter(pts)


def median_filter(pts, k=2):
    """Gleitender Median (Fenster 2k+1) gegen isolierte Einzelfenster-Ausreisser.
    Ein einzelnes verrutschtes Fenster (Fehlpeak) wuerde sonst einen Phantom-
    Schnitt erzeugen und echten Dialog loeschen."""
    if len(pts) < 2 * k + 1:
        return pts
    lags = [p[1] for p in pts]
    out = []
    for i, (t, L, q) in enumerate(pts):
        lo = max(0, i - k); hi = min(len(lags), i + k + 1)
        Lf = float(np.median(lags[lo:hi]))
        out.append((t, Lf, q))
    return out


def segment(pts, merge_tol):
    """Gruppiert Fenster in Plateaus gleichen Lags."""
    segs = []  # [t0, t1, [lags]]
    for t, L, q in pts:
        if segs and abs(L - np.median(segs[-1][2])) <= merge_tol:
            segs[-1][1] = t; segs[-1][2].append(L)
        else:
            segs.append([t, t, [L]])
    # Mini-Plateaus (<2 Fenster, vermutlich Ausreisser) verwerfen
    segs = [s for s in segs if len(s[2]) >= 2]
    return [(s[0], s[1], float(np.median(s[2]))) for s in segs]


def drop_notches(segs, threshold, min_plateau):
    """Entfernt schmale 'Loch'-Plateaus (Artefakte): ein kurzes Plateau, dessen
    beide Nachbarn untereinander fast denselben Lag haben, kann kein echter
    Schnitt sein (man kann nicht X wegschneiden und kurz darauf X exakt wieder
    einfuegen). Solche Notches werden verworfen, die Nachbarn verschmolzen.
    Mehrfachdurchlauf, bis keine Aenderung mehr."""
    changed = True
    while changed and len(segs) >= 3:
        changed = False
        for i in range(1, len(segs) - 1):
            prev, cur, nxt = segs[i - 1], segs[i], segs[i + 1]
            width = cur[1] - cur[0]
            if (width < min_plateau
                    and abs(prev[2] - nxt[2]) < threshold
                    and abs(cur[2] - prev[2]) >= threshold):
                merged = (prev[0], nxt[1], (prev[2] + nxt[2]) / 2.0)
                segs = segs[:i - 1] + [merged] + segs[i + 2:]
                changed = True
                break
    return segs


def refine_cut(ref, tgt, sr, t_left, t_right, lagA, lagB, max_lag):
    """Lokalisiert den Schnitt zwischen zwei Plateaus auf ~0.5s genau."""
    mid = (lagA + lagB) / 2.0
    best = (t_left + t_right) / 2.0
    t = t_left
    while t <= t_right:
        L, q = lag_quality(ref, tgt, sr, t, 10.0, max_lag)
        if L is not None and ((lagB > lagA and L >= mid) or (lagB < lagA and L <= mid)):
            best = t; break
        t += 0.5
    return best


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ref"); ap.add_argument("target")
    ap.add_argument("--out", required=True, help="Plan-CSV Ausgabepfad")
    ap.add_argument("--threshold", type=float, default=0.25, help="Mindest-Stufe fuer Schnitt (s)")
    ap.add_argument("--win", type=float, default=24.0)
    ap.add_argument("--step", type=float, default=3.0)
    ap.add_argument("--max-lag", type=float, default=10.0)
    ap.add_argument("--qmin", type=float, default=10.0)
    ap.add_argument("--min-plateau", type=float, default=25.0,
                    help="Plateaus schmaler als dies gelten als Artefakt (s)")
    a = ap.parse_args()

    ref, sr = read_wav_mono16(a.ref)
    tgt, sr2 = read_wav_mono16(a.target)
    assert sr == sr2, "Sampleraten unterschiedlich"
    g_dur = len(tgt) / sr

    pts = dense_curve(ref, tgt, sr, min(len(ref), len(tgt)) / sr,
                      a.win, a.step, a.max_lag, a.qmin)
    if len(pts) < 3:
        print("FEHLER: zu wenige verwertbare Korrelationsfenster", file=sys.stderr)
        sys.exit(1)
    segs = segment(pts, merge_tol=max(0.12, a.threshold * 0.5))
    segs = drop_notches(segs, a.threshold, min_plateau=a.min_plateau)

    # Plateaus zusammenfassen: aufeinanderfolgende mit aehnlichem Lag verschmelzen
    merged = [segs[0]]
    for s in segs[1:]:
        if abs(s[2] - merged[-1][2]) < a.threshold:
            merged[-1] = (merged[-1][0], s[1], (merged[-1][2] + s[2]) / 2)
        else:
            merged.append(s)
    segs = merged

    # Schnittpunkte (deutsche Zeit) + Plateau-Lags
    lags = [segs[0][2]]
    cuts = []          # (german_time, delta)
    for i in range(1, len(segs)):
        lagA, lagB = segs[i - 1][2], segs[i][2]
        cp = refine_cut(ref, tgt, sr, segs[i - 1][1], segs[i][0], lagA, lagB, a.max_lag)
        cuts.append((cp, lagB - lagA))
        lags.append(lagB)

    L0 = lags[0]

    # ---- Assemblierungs-Plan in deutscher Zeit aufbauen ----
    plan = []
    g = 0.0
    # Anfang: L0>0 -> Stille voran; L0<0 -> vorne kuerzen
    if L0 > 0:
        plan.append(("SIL", L0))
    elif L0 < 0:
        g = -L0  # diese Sekunden vom dt. Ton-Anfang verwerfen
    prev_cut_g = g
    for idx, (cp, delta) in enumerate(cuts):
        # Segment bis zum Schnittpunkt
        plan.append(("SEG", prev_cut_g, cp))
        if delta > 0:
            plan.append(("SIL", delta))
            prev_cut_g = cp
        else:  # delta < 0: |delta| dt. Material verwerfen
            prev_cut_g = cp + (-delta)
    # letztes Segment bis zum Ende
    plan.append(("SEG", prev_cut_g, g_dur))

    # ---- Schreiben + Report ----
    with open(a.out, "w", encoding="utf-8") as f:
        for op in plan:
            if op[0] == "SEG":
                f.write(f"SEG;{op[1]:.3f};{op[2]:.3f}\n")
            else:
                f.write(f"SIL;{op[1]:.3f}\n")

    print(f"# Plateaus erkannt: {len(segs)}  | Schnitte: {len(cuts)}")
    print(f"# Anfangs-Offset L0 = {L0:+.3f}s")
    for cp, delta in cuts:
        art = "Englisch hat Mehr-Material (Stille)" if delta > 0 else "Deutsch hat Mehr-Material (kuerzen)"
        print(f"#  Schnitt bei dt. t={cp:7.1f}s  delta={delta:+.3f}s  -> {art}")
    total_sil = sum(op[1] for op in plan if op[0] == "SIL")
    total_seg = sum(op[2] - op[1] for op in plan if op[0] == "SEG")
    print(f"# Summe Stille={total_sil:.2f}s  Summe Segmente={total_seg:.2f}s  "
          f"Ziel-Laenge~{total_sil + total_seg:.1f}s")
    print(f"# Plan geschrieben: {a.out}")


if __name__ == "__main__":
    main()
