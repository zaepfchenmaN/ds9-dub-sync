# Dual-Anchor Dub Sync Pipeline

**TL;DR (EN):** Precisely re-syncs a localized dub (e.g. a PAL/25fps German
DVD-rip) onto a high-quality original-language master (e.g. an English
laserdisc/Blu-ray upscale at 23.976fps) and muxes everything into one MKV.

The trick: both sources contain the **original-language (English) track**. Instead
of unreliably matching German-against-English, the pipeline cross-correlates
**English-against-English** at sample accuracy and transfers the resulting time
transform onto the German audio. That transform is not just a constant PAL speed
factor but a **step function** – at edit differences (censorship, different scene
transitions, intro/outro lengths) the offset jumps. The pipeline detects these
steps and lays the dub onto the original timeline **piecewise**, filling gaps with
silence. Measured on the DS9 pilot "Emissary" (90 min): 8 edits detected, residual
drift after correction **16 ms** (down from up to 5.6 s).

Although built for *Star Trek: Deep Space Nine*, the method is **generic**: it works
for any localized dub whose source retains the original-language audio as a second
track (the sync anchor). Adjust `LANG_DE`/`LANG_EN` and the paths in the config.

Requires nothing copyrighted – this repo is the **technique only** (scripts + docs),
no media. See `config.example.sh` to get started.

---

## DS9 Sync-Pipeline (DE)

Synchronisiert deutsche Audiospuren (PAL-DVDRip) auf englische Laserdisc-Upscales
von Star Trek: Deep Space Nine und muxt alles in eine MKV.

## Kernidee

Beide Quellen enthalten eine **englische Tonspur**. Statt unzuverlässig
Deutsch-gegen-Englisch zu synchronisieren, wird **Englisch-gegen-Englisch** per
Wellenform-Kreuzkorrelation abgeglichen (sample-genau). Der so gefundene
Zeit-Transform wird auf den deutschen Ton übertragen.

Der Transform ist nicht nur ein PAL-Speedup (Faktor 0.95904 = 23.976/25),
sondern eine **Treppenfunktion**: An Schnittunterschieden (Zensur, andere
Szenenübergänge, Vor-/Abspannlängen) springt der Versatz. Die Pipeline erkennt
diese Stufen und setzt den deutschen Ton **stückweise** auf die englische
Zeitachse – Lücken werden mit Stille gefüllt.

Messergebnis Emissary (S01E01E02): 8 Schnitte erkannt, Rest-Versatz nach
Korrektur **16 ms über 90 Minuten** (vorher bis 5,6 s Drift).

## Dateien

| Datei | Zweck |
|-------|-------|
| `ds9-sync.sh` | Hauptscript (alle Schritte, Funktionen einzeln aufrufbar) |
| `config.example.sh` | Vorlage → nach `config.sh` kopieren und anpassen |
| `mapping.example.csv` | Vorlage fuer manuelles EN→DE-Mapping (Fallback) |
| `xcorr.py` | Wellenform-Kreuzkorrelation (Offset/Drift messen) |
| `plan_segments.py` | erkennt Schnitte, erzeugt Segment-Plan |
| `render_audio.py` | Plan → ffmpeg-filter_complex |
| `vobsub_forced.py` | VobSub-Hilfen (forced/Untertitel) |

## Abhaengigkeiten

ffmpeg (+rubberband), ffprobe, mkvmerge (MKVToolNix), ffsubsync (`pip install
ffsubsync`), python3 + numpy. alass optional. Getestet unter Windows/Git-Bash.

## Benutzung

```bash
# 1. Vorlage kopieren und anpassen (EN_DIR, DE_DIR, OUT_DIR, Tool-Pfade)
cp config.example.sh config.sh
# 2. Trockenlauf: Zuordnung + Schnitt-Pläne, ohne Audio zu bauen
bash ds9-sync.sh --dry-run
# 3. Eine Episode testen
bash ds9-sync.sh --episode S01E01
# 4. Alles bauen (überspringt fertige Dateien = Resume)
bash ds9-sync.sh
# eigene Config-Datei:  bash ds9-sync.sh --config pfad/config.sh
```

## Ausgabe pro Episode

- Video: englische Laserdisc (Stream-Copy)
- Audio 1: Englisch (Laserdisc, Default)
- Audio 2: Deutsch (PAL-korrigiert + segment-synchronisiert, AC3 640k 5.1)
- UT 1: Englisch (Laserdisc-SRT, bereits perfekt getimt)
- UT 2: Deutsch (VobSub) – siehe Einschränkung

## Einschränkung: deutsche Untertitel

Die deutschen UT liegen nur als **VobSub-Bitmap** vor (die SRT-ger-Spur der
Quelle ist leer). mkvmerge kann auf Bitmaps nur eine **lineare** Zeitkorrektur
anwenden (Streckung + ein Offset) – die stückweisen Schnitte lassen sich darauf
nicht abbilden. Daher: Best-Effort linear, im Log als solche markiert.

**Für perfekte deutsche UT-Sync:** VobSub per OCR (z.B. Subtitle Edit /
`vobsubocr`) in SRT wandeln, dann denselben Segment-Plan (`*.plan`) per Skript
auf die Text-Zeitstempel anwenden. Vorbereitet über `INCLUDE_DE_VOBSUB=0` +
separaten OCR-Schritt.

## Lizenz

MIT – siehe `LICENSE`. Enthaelt nur Code/Doku, keine Medien.
