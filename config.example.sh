# ============================================================================
#  config.example.sh  –  Vorlage fuer die Sync-Pipeline
#  Kopieren nach  config.sh  und anpassen. config.sh wird von git ignoriert.
#  Alle Pfade im Git-Bash-Stil ODER Windows-Form.
#
#  WICHTIG (Windows/Git-Bash): Verzeichnisse als  D:/pfad/...  angeben, NICHT
#  als  /d/pfad/...  – bei POSIX-Pfaden zerlegt die MSYS-Pfadkonvertierung
#  Argumente mit Apostroph (z.B. "Mullibok's") falsch, sodass ffmpeg die Datei
#  nicht findet. Unter Linux/macOS normale absolute Pfade verwenden.
# ============================================================================

# ----------------------------------------------------------------------------
#  Verzeichnisse
# ----------------------------------------------------------------------------
# EN_DIR : hochaufgeloeste Quelle mit Original-(englischer)-Tonspur (z.B. LD/BD)
# DE_DIR : lokalisierte Quelle (z.B. PAL-DVDRip) – MUSS die Original-Tonspur als
#          zweite Sprache enthalten (Dual-Language); diese ist der Sync-Anker.
# OUT_DIR: Zielverzeichnis fuer die fertigen MKVs
EN_DIR="./EN"
DE_DIR="./DE"
OUT_DIR="./out"

# Optionales manuelles Mapping (CSV: en_dateiname;de_dateiname).
# Nur Fallback, wenn die automatische SxxExx-Zuordnung nicht greift oder wenn
# Quelldateien vertauscht/falsch benannt sind. Siehe mapping.example.csv.
MAPPING_CSV="./mapping.csv"

# Arbeits- und Log-Verzeichnis
WORK_DIR="./tmp"
LOG_DIR="./logs"

# ----------------------------------------------------------------------------
#  Werkzeug-Pfade  (Standard: auf dem PATH. Bei Bedarf absolute Pfade setzen.)
# ----------------------------------------------------------------------------
FFMPEG="ffmpeg"
FFPROBE="ffprobe"
FFSUBSYNC="ffsubsync"                 # pip install ffsubsync
MKVMERGE="mkvmerge"                   # MKVToolNix
# Windows-Beispiel bei nicht gesetztem PATH:
#   FFSUBSYNC="/c/Users/<du>/AppData/Roaming/Python/Python3xx/Scripts/ffsubsync.exe"
#   MKVMERGE="/c/Program Files/MKVToolNix/mkvmerge.exe"
ALASS=""                              # optional, nicht erforderlich

# ----------------------------------------------------------------------------
#  Audio-Parameter
# ----------------------------------------------------------------------------
# Nominaler PAL-Faktor (25 -> 23.976 fps). Nur Plausibilitaets-Vergleich; der
# tatsaechliche Versatz wird je Episode per Kreuzkorrelation gemessen.
PAL_FACTOR_NOMINAL="0.95904"

# Zielformat der korrigierten lokalisierten Tonspur
AUDIO_CODEC="ac3"
AUDIO_BITRATE="448k"
AUDIO_SAMPLERATE="48000"

# Original-(englische)-Spur ins Ergebnis uebernehmen?
#  1 = ja (Original-Audio default, lokalisiert als zweite Spur) – zur Referenz
#  0 = nein (nur lokalisierte Spur)
INCLUDE_EN_AUDIO="1"
INCLUDE_EN_SUBS="0"

# Video-Modus: copy | nvenc | x265
VIDEO_MODE="copy"
VIDEO_CQ="24"      # nur nvenc
VIDEO_CRF="22"     # nur x265
NVENC_PRESET="p6"

# Sprach-Tags (ISO-639-2). LANG_EN ist der Anker/Original, LANG_DE das Ziel.
LANG_DE="ger"
LANG_EN="eng"

# Sicherheitsnetze
SCALE_TOLERANCE="0.02"     # erlaubte Abweichung vom PAL-Nominalwert
MAX_DURATION_DIFF="2.0"    # max. Laufzeitdifferenz in der Verifikation (s)
CUT_THRESHOLD="0.25"       # ab welcher Stufengroesse gilt ein Versatzsprung als Schnitt (s)

# Bitmap-Untertitel (VobSub) der lokalisierten Quelle einbinden?
#  1 = ja (nur LINEAR synchronisierbar, Bitmap; Schnitte nicht abbildbar)
#  0 = nein
INCLUDE_DE_VOBSUB="1"
