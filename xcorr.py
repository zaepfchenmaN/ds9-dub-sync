#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
xcorr.py - Praezise Offset- und Drift-Messung per Wellenform-Kreuzkorrelation.

Vergleicht zwei 16-kHz-Mono-WAV-Dateien (gleicher englischer Toninhalt) und
bestimmt den zeitlichen Versatz (Lag) in mehreren Fenstern ueber die Laufzeit.
Damit laesst sich Englisch-gegen-Englisch sample-genau ausrichten - viel
genauer als untertitelbasierte Schaetzung.

Aufruf:
    python xcorr.py REF.wav TARGET.wav [--max-lag SEK] [--win SEK] [--n FENSTER]

Ausgabe (stdout, maschinenlesbar als letzte Zeile):
    RESULT median_lag=<sek> spread=<sek> drift_ok=<0|1>
Positiver Lag = TARGET laeuft dem REF HINTERHER (Target spaeter) ->
zur Korrektur muss TARGET um diesen Betrag nach VORNE (frueher) geschoben werden.
"""
import sys, wave, argparse
import numpy as np


def read_wav_mono16(path):
    """Liest eine 16-Bit-Mono-WAV als float32-Array + Samplerate."""
    with wave.open(path, "rb") as w:
        sr = w.getframerate()
        n = w.getnframes()
        ch = w.getnchannels()
        raw = w.readframes(n)
    a = np.frombuffer(raw, dtype=np.int16).astype(np.float32)
    if ch > 1:
        a = a.reshape(-1, ch).mean(axis=1)
    return a, sr


def lag_in_window(ref, tgt, sr, center_s, win_s, max_lag_s):
    """Kreuzkorrelation in einem Fenster; gibt Lag in Sekunden zurueck.
    Positiver Lag: tgt ist gegenueber ref nach hinten verschoben (spaeter)."""
    half = int(win_s * sr // 2)
    c = int(center_s * sr)
    a = ref[max(0, c - half): c + half]
    b = tgt[max(0, c - half): c + half]
    m = min(len(a), len(b))
    if m < sr:  # zu wenig Material
        return None
    a = a[:m] - np.mean(a[:m])
    b = b[:m] - np.mean(b[:m])
    # FFT-Kreuzkorrelation mit Zero-Padding
    nfft = 1 << int(np.ceil(np.log2(2 * m)))
    fa = np.fft.rfft(a, nfft)
    fb = np.fft.rfft(b, nfft)
    corr = np.fft.irfft(fa * np.conj(fb), nfft)
    corr = np.concatenate((corr[-(max_lag_s * sr):], corr[:max_lag_s * sr + 1]))
    lags = np.arange(-max_lag_s * sr, max_lag_s * sr + 1)
    idx = np.argmax(corr)
    peak = lags[idx]
    # Guete: Peak-Hoehe relativ zur Standardabweichung der Korrelation
    cval = corr[idx]
    quality = (cval - np.mean(corr)) / (np.std(corr) + 1e-9)
    return peak / sr, float(quality)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ref"); ap.add_argument("target")
    ap.add_argument("--max-lag", type=float, default=5.0)
    ap.add_argument("--win", type=float, default=90.0)
    ap.add_argument("--n", type=int, default=7)
    a = ap.parse_args()

    ref, sr1 = read_wav_mono16(a.ref)
    tgt, sr2 = read_wav_mono16(a.target)
    if sr1 != sr2:
        print(f"FEHLER: Sampleraten unterschiedlich ({sr1} vs {sr2})", file=sys.stderr)
        sys.exit(2)
    sr = sr1
    dur = min(len(ref), len(tgt)) / sr

    # Fensterzentren gleichmaessig verteilen (Raender meiden)
    centers = np.linspace(0.04 * dur, 0.96 * dur, a.n)
    lags = []
    print(f"# Dauer ~{dur:.1f}s, {a.n} Fenster a {a.win:.0f}s, max-lag +-{a.max_lag}s")
    for c in centers:
        res = lag_in_window(ref, tgt, sr, c, a.win, int(a.max_lag))
        if res is not None:
            L, q = res
            mark = "  (schwach!)" if q < 8 else ""
            lags.append(L)
            print(f"#  t={c:7.1f}s  ->  lag={L:+.3f}s   guete={q:5.1f}{mark}")
    if not lags:
        print("RESULT median_lag=nan spread=nan drift_ok=0"); sys.exit(1)
    lags = np.array(lags)
    median = float(np.median(lags))
    spread = float(lags.max() - lags.min())
    # Drift ok, wenn alle Fenster nah am Median (gleicher Versatz ueberall)
    drift_ok = 1 if spread <= 0.30 else 0
    print(f"RESULT median_lag={median:.3f} spread={spread:.3f} drift_ok={drift_ok}")


if __name__ == "__main__":
    main()
