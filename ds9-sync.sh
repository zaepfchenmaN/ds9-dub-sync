#!/usr/bin/env bash
# ============================================================================
#  ds9-sync.sh  –  DS9 Deutsch-Audio/UT auf englische Laserdisc synchronisieren
# ----------------------------------------------------------------------------
#  Pipeline:
#    1. Matching      englische <-> deutsche Datei per SxxExx (+ mapping.csv)
#    2. Analyse       ffprobe: fps/PAL, Audio- und UT-Spuren der dt. Quelle
#    3. Sync messen   ffsubsync richtet die EN-Laserdisc-SRT am ENGLISCHEN Ton
#                     der DEUTSCHEN Datei aus -> liefert Skalierung S + Offset O
#    4. Audio bauen   dt. Tonspur per Resample (PAL-Inverse, Pitch korrekt) +
#                     Offset -> verlustfreies FLAC -> Zielcodec (AC3 640k)
#    5. Untertitel    EN-SRT direkt; dt. VobSub per mkvmerge --sync retimen
#    6. Muxing        mkvmerge: EN-Video + EN-Audio(default) + DE-Audio +
#                     EN-UT + DE-UT
#    7. Verifikation  ffprobe auf Ausgabe, Laufzeiten vergleichen
#
#  Aufruf:
#    ./ds9-sync.sh                 alle gematchten Episoden, alle Schritte
#    ./ds9-sync.sh --dry-run       nur analysieren + loggen, nichts schreiben
#    ./ds9-sync.sh --episode S01E01  nur diese Episode
#    ./ds9-sync.sh --config pfad/config.sh
#  Bereits vorhandene Ausgabedateien werden uebersprungen (Resume).
# ============================================================================

set -o pipefail

# ----------------------------------------------------------------------------
#  Konfiguration laden
# ----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$SCRIPT_DIR/config.sh"
DRY_RUN=0
ONLY_EP=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)  DRY_RUN=1 ;;
    --episode)  ONLY_EP="$2"; shift ;;
    --config)   CONFIG="$2"; shift ;;
    -h|--help)  grep -E '^#' "$0" | sed 's/^#//'; exit 0 ;;
    *) echo "Unbekannte Option: $1" >&2; exit 1 ;;
  esac
  shift
done

# shellcheck source=/dev/null
[ -f "$CONFIG" ] || { echo "FEHLER: Config nicht gefunden: $CONFIG" >&2; exit 1; }
source "$CONFIG"

mkdir -p "$WORK_DIR" "$LOG_DIR" "$OUT_DIR"

# ----------------------------------------------------------------------------
#  Logging  (Konsole + Sammel-Log; pro Staffel separates Log via set_log)
# ----------------------------------------------------------------------------
LOGFILE="$LOG_DIR/run_$(date +%Y%m%d_%H%M%S).log"
set_log() { LOGFILE="$1"; }
log()  { local m; m="[$(date +%H:%M:%S)] $*"; echo "$m"; echo "$m" >> "$LOGFILE"; }
warn() { log "WARNUNG: $*"; }
err()  { log "FEHLER:  $*"; }

# ----------------------------------------------------------------------------
#  Tool-Check
# ----------------------------------------------------------------------------
check_tools() {
  local ok=1
  for pair in "FFMPEG:$FFMPEG" "FFPROBE:$FFPROBE" "FFSUBSYNC:$FFSUBSYNC" "MKVMERGE:$MKVMERGE"; do
    local name="${pair%%:*}" path="${pair#*:}"
    if ! command -v "$path" >/dev/null 2>&1 && [ ! -f "$path" ]; then
      err "Werkzeug fehlt: $name ($path)"; ok=0
    fi
  done
  [ "$ok" = 1 ] || { err "Bitte fehlende Werkzeuge installieren (siehe config.sh)."; exit 1; }
  log "Werkzeuge OK."
}

# ----------------------------------------------------------------------------
#  Hilfsfunktionen
# ----------------------------------------------------------------------------

# Extrahiert das Episoden-Token (z.B. S01E01 oder S01E01E02) aus einem Namen.
ep_token() {
  echo "$1" | grep -oiE 'S[0-9]{2}E[0-9]{2}(E[0-9]{2})*' | head -1 | tr 'a-z' 'A-Z'
}
# Normalisierter Match-Schluessel = nur erstes SxxExx (fuer Doppelfolgen).
ep_key() {
  echo "$1" | grep -oiE 'S[0-9]{2}E[0-9]{2}' | head -1 | tr 'a-z' 'A-Z'
}
# Episodentitel = zweites Feld zwischen " - " im EN-Dateinamen.
ep_title() {
  local base; base="$(basename "$1")"; base="${base%.*}"
  echo "$base" | awk -F ' - ' '{print $2}' | sed 's/^ *//;s/ *$//'
}

# ffprobe: erster Audiostream mit gewuenschtem Sprach-Tag (Rueckgabe: index)
find_audio_stream() {
  local file="$1" lang="$2"
  "$FFPROBE" -v error -select_streams a -show_entries stream=index:stream_tags=language \
    -of csv=p=0 "$file" | awk -F, -v L="$lang" '$2==L{print $1; exit}'
}
# ffprobe: erster Audiostream ueberhaupt
first_audio_stream() {
  "$FFPROBE" -v error -select_streams a:0 -show_entries stream=index -of csv=p=0 "$1"
}
# ffprobe: Video-Framerate als Dezimalzahl
video_fps() {
  "$FFPROBE" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$1" \
    | awk -F/ '{ if ($2>0) printf "%.3f", $1/$2; else print $1 }'
}
# ffprobe: Containerlaufzeit in Sekunden
duration_sec() {
  "$FFPROBE" -v error -show_entries format=duration -of csv=p=0 "$1"
}
# mkvmerge-TrackID des deutschen VobSub (dvd_subtitle, Sprache ger); leer wenn keiner
find_de_vobsub_tid() {
  "$MKVMERGE" -J "$1" 2>/dev/null | python -c '
import sys,json
d=json.load(sys.stdin)
for t in d.get("tracks",[]):
    p=t.get("properties",{})
    if t["type"]=="subtitles" and p.get("language") in ("ger","deu") \
       and "VOBSUB" in (t.get("codec","").upper()+p.get("codec_id","").upper()):
        print(t["id"]); break
'
}

# ----------------------------------------------------------------------------
#  SCHRITT 1: Matching  ->  baut Array EPISODES[]="EN|DE|TOKEN|TITLE"
# ----------------------------------------------------------------------------
declare -a EPISODES
build_matches() {
  EPISODES=()
  # deutsche Dateien nach Match-Schluessel indexieren
  declare -A DE_BY_KEY
  local f key
  for f in "$DE_DIR"/*; do
    [ -f "$f" ] || continue
    case "$f" in *.mkv|*.avi|*.mp4|*.m4v|*.ts) ;; *) continue ;; esac
    key="$(ep_key "$f")"; [ -n "$key" ] && DE_BY_KEY["$key"]="$f"
  done

  # optionales manuelles Mapping einlesen (ueberschreibt Automatik)
  declare -A MAP_OVERRIDE
  if [ -f "$MAPPING_CSV" ]; then
    while IFS=';' read -r en de; do
      [ -z "$en" ] || [ "${en:0:1}" = "#" ] && continue
      MAP_OVERRIDE["$en"]="$de"
    done < "$MAPPING_CSV"
  fi

  for f in "$EN_DIR"/*.mkv; do
    [ -f "$f" ] || continue
    key="$(ep_key "$f")"; [ -z "$key" ] && continue
    local token title de_file en_base
    token="$(ep_token "$f")"; title="$(ep_title "$f")"; [ -z "$title" ] && title="$token"
    en_base="$(basename "$f")"
    if [ -n "${MAP_OVERRIDE[$en_base]:-}" ]; then
      de_file="$DE_DIR/${MAP_OVERRIDE[$en_base]}"
    else
      de_file="${DE_BY_KEY[$key]:-}"
    fi
    [ -z "$de_file" ] && { warn "Keine deutsche Entsprechung fuer $en_base ($key)"; continue; }
    # Selbst-Match verhindern (falls EN_DIR == DE_DIR): EN-Kandidat darf nicht
    # die deutsche Datei selbst sein. Heuristik zusaetzlich: "GERMAN" im Namen.
    [ "$(cd "$(dirname "$f")"&&pwd)/$(basename "$f")" = "$(cd "$(dirname "$de_file")"&&pwd)/$(basename "$de_file")" ] && continue
    echo "$en_base" | grep -qiE 'german|\.deutsch|GERMAN\.DL' && continue
    EPISODES+=("$f|$de_file|$token|$title")
  done
}

print_dry_table() {
  log "================ ZUORDNUNG (Trockenlauf-Uebersicht) ================"
  local row
  for row in "${EPISODES[@]}"; do
    IFS='|' read -r en de token title <<< "$row"
    log "  $token  \"$title\""
    log "     EN: $(basename "$en")"
    log "     DE: $(basename "$de")"
  done
  log "Gesamt: ${#EPISODES[@]} Episode(n)."
  log "===================================================================="
}

# ----------------------------------------------------------------------------
#  SCHRITT 3+4: Segmentbasierte Synchronisation und Tonspur-Bau
#
#  Verfahren (Englisch-gegen-Englisch, da beide Dateien englischen Ton haben):
#   a) Laserdisc-EN-Ton  -> 16k Mono  (en_ld.wav)             = Referenz
#   b) DE-EN-Ton         -> PAL-strecken -> 16k Mono          = Anker (gestreckt)
#   c) plan_segments.py vergleicht beide -> Plan mit Schnittpunkten
#   d) DE-5.1-Ton        -> PAL-strecken -> FLAC
#   e) render_audio.py erzeugt filter_complex -> Plan auf 5.1 anwenden -> FLAC
#   f) FLAC -> AC3 (Zielcodec)
#  Setzt globale Variablen PLAN_FILE (fuer UT-Sync) und SYNC_L0 (Anfangsoffset).
# ----------------------------------------------------------------------------
PLAN_FILE=""; SYNC_L0=""
build_audio_segmented() {
  local en_file="$1" de_file="$2" tag="$3" out_ac3="$4"
  local en_ld="$WORK_DIR/${tag}_en_ld.wav"
  local de_eng_str="$WORK_DIR/${tag}_de_eng_stretch.wav"
  PLAN_FILE="$WORK_DIR/${tag}.plan"

  # Korrelations-Samplerate: 8 kHz reicht fuer Sprach-Kreuzkorrelation und ist
  # ~doppelt so schnell wie 16 kHz (halbe FFT-Last).
  local CORR_SR=8000

  # Streams bestimmen
  local en_aud_idx de_eng_idx de_de_idx newrate
  en_aud_idx="$(find_audio_stream "$en_file" "$LANG_EN")"; [ -z "$en_aud_idx" ] && en_aud_idx="$(first_audio_stream "$en_file")"
  de_eng_idx="$(find_audio_stream "$de_file" "$LANG_EN")"
  de_de_idx="$(find_audio_stream "$de_file" "$LANG_DE")"; [ -z "$de_de_idx" ] && de_de_idx="$(find_audio_stream "$de_file" deu)"
  [ -z "$de_de_idx" ] && { warn "[$tag] kein dt. Sprach-Tag, nehme ersten Audiostream"; de_de_idx="$(first_audio_stream "$de_file")"; }
  [ -z "$de_eng_idx" ] && { err "[$tag] kein englischer Anker-Ton in DE-Datei -> Segment-Sync unmoeglich"; return 1; }
  log "[$tag] Streams: EN-Ton=$en_aud_idx  DE-EN-Anker=$de_eng_idx  DE-Ton=$de_de_idx"

  newrate="$(awk -v s="$PAL_FACTOR_NOMINAL" -v sr="$AUDIO_SAMPLERATE" 'BEGIN{printf "%d", sr*s}')"

  # a) Laserdisc-EN-Ton -> CORR_SR mono
  "$FFMPEG" -v error -y -i "$en_file" -map 0:$en_aud_idx -ac 1 -ar $CORR_SR -c:a pcm_s16le "$en_ld" || return 1
  # b) DE-EN-Anker -> PAL-strecken -> CORR_SR mono (Streckung vor Resample)
  "$FFMPEG" -v error -y -i "$de_file" -map 0:$de_eng_idx \
            -af "asetrate=${newrate},aresample=${AUDIO_SAMPLERATE},aresample=${CORR_SR}" \
            -ac 1 -c:a pcm_s16le "$de_eng_str" || return 1

  # c) Plan berechnen (groesserer Schritt = schneller; refine_cut verfeinert eh)
  log "[$tag] berechne Schnitt-Plan (Englisch-gegen-Englisch, ${CORR_SR}Hz) ..."
  python "$SCRIPT_DIR/plan_segments.py" "$en_ld" "$de_eng_str" --out "$PLAN_FILE" \
         --threshold "$CUT_THRESHOLD" --step 6 2>&1 | sed 's/^/[PLAN] /' | tee -a "$LOGFILE"
  [ -s "$PLAN_FILE" ] || { err "[$tag] Plan-Erstellung fehlgeschlagen"; return 1; }
  SYNC_L0="$(awk -F';' '/^SIL/{print $2; exit} /^SEG/{print "-"$2; exit}' "$PLAN_FILE")"

  if [ "$DRY_RUN" = 1 ]; then
    log "[$tag] DRY-RUN: Plan erstellt ($(grep -c '^SEG' "$PLAN_FILE") Segmente), kein Audio gebaut."
    return 0
  fi

  # Kanal-Layout fuer Stille-Bloecke aus der DE-Quelle bestimmen
  local nch layout
  nch="$("$FFPROBE" -v error -select_streams a:$de_de_idx -show_entries stream=channels -of csv=p=0 "$de_file")"
  case "$nch" in 6) layout="5.1";; 2) layout="stereo";; 1) layout="mono";; *) layout="5.1";; esac

  # d+e) Strecken UND Segmentieren in EINEM ffmpeg-Lauf direkt von der DE-Quelle
  #      (--pre-stretch im filter_complex; spart das verlustfreie Zwischen-FLAC).
  #      Direkt in den Zielcodec encodieren -> nur ein Audio-Durchlauf.
  local fc
  # filter referenziert den deutschen Stream gezielt ueber seinen absoluten
  # Index (--in 0:IDX); KEIN zusaetzliches -map 0:IDX (sonst doppelter Stream!).
  fc="$(python "$SCRIPT_DIR/render_audio.py" "$PLAN_FILE" --layout "$layout" \
        --rate "$AUDIO_SAMPLERATE" --pre-stretch "$PAL_FACTOR_NOMINAL" --in "0:$de_de_idx")"
  [ -z "$fc" ] && { err "[$tag] filter_complex leer"; return 1; }
  log "[$tag] strecke + segmentiere dt. $layout-Ton in einem Lauf -> $AUDIO_CODEC ..."
  "$FFMPEG" -v error -y -i "$de_file" -filter_complex "$fc" -map "[out]" \
            -c:a "$AUDIO_CODEC" -b:a "$AUDIO_BITRATE" "$out_ac3" \
            || { err "[$tag] Strecken/Segmentieren/Encode fehlgeschlagen"; return 1; }
  log "[$tag] korrigierte dt. Tonspur fertig: $(basename "$out_ac3")"
  return 0
}

# ----------------------------------------------------------------------------
#  SCHRITT 5b: Video vorbereiten (copy | nvenc | x265)
#    Gibt den Pfad der zu muxenden Videoquelle zurueck (stdout).
#    Bei copy = die EN-Datei selbst; sonst ein neu encodetes _video.mkv.
# ----------------------------------------------------------------------------
prepare_video() {
  local en_file="$1" tag="$2"
  case "$VIDEO_MODE" in
    copy)
      echo "$en_file"; return 0 ;;
    nvenc)
      local vout="$WORK_DIR/${tag}_video.mkv"
      log "[$tag] Video-Reencode mit NVENC HEVC (CQ $VIDEO_CQ, $NVENC_PRESET) ..." >&2
      "$FFMPEG" -v error -y -i "$en_file" -map 0:v:0 -an -sn \
        -c:v hevc_nvenc -preset "$NVENC_PRESET" -rc vbr -cq "$VIDEO_CQ" -b:v 0 \
        "$vout" >&2 || { err "[$tag] NVENC-Encode fehlgeschlagen"; return 1; }
      echo "$vout"; return 0 ;;
    x265)
      local vout="$WORK_DIR/${tag}_video.mkv"
      log "[$tag] Video-Reencode mit x265 (CRF $VIDEO_CRF, slow) ..." >&2
      "$FFMPEG" -v error -y -i "$en_file" -map 0:v:0 -an -sn \
        -c:v libx265 -preset slow -crf "$VIDEO_CRF" \
        "$vout" >&2 || { err "[$tag] x265-Encode fehlgeschlagen"; return 1; }
      echo "$vout"; return 0 ;;
    *)
      err "[$tag] unbekannter VIDEO_MODE: $VIDEO_MODE"; return 1 ;;
  esac
}

# ----------------------------------------------------------------------------
#  SCHRITT 6: Muxing
#    Standard (laut Nutzerwahl): nur Video + deutsche Tonspur (Default) +
#    voller deutscher VobSub (linear, default aus). Englisches Audio/UT nur,
#    wenn INCLUDE_EN_AUDIO / INCLUDE_EN_SUBS = 1.
# ----------------------------------------------------------------------------
mux_episode() {
  local en_file="$1" de_file="$2" de_ac3="$3" out_file="$4" tag="$5"
  local video_file en_aud_id en_sub_id de_vob_tid
  de_vob_tid="$(find_de_vobsub_tid "$de_file")"

  # Videoquelle bestimmen (copy = EN-Datei, sonst reencodetes File)
  video_file="$(prepare_video "$en_file" "$tag")" || return 1

  # deutsche Tonspur ist Default, ausser englisches Audio wird mitgenommen
  local de_default="yes"
  [ "$INCLUDE_EN_AUDIO" = "1" ] && de_default="no"

  local -a args=( -o "$out_file" --title "Star Trek Deep Space Nine - $tag" )

  # --- Quelle 1: Video (nur Video-Spur) ---
  args+=( --no-audio --no-subtitles --track-name "0:HEVC (Laserdisc)" )
  if [ "$video_file" = "$en_file" ] && [ "$INCLUDE_EN_AUDIO" = "1" ]; then
    # englisches Audio aus der EN-Datei mitnehmen (Default)
    en_aud_id="$(audio_first_id "$en_file")"
    args=( -o "$out_file" --title "Star Trek Deep Space Nine - $tag"
           --audio-tracks "$en_aud_id" --default-track "${en_aud_id}:yes"
           --track-name "${en_aud_id}:English (Laserdisc)" )
    if [ "$INCLUDE_EN_SUBS" = "1" ]; then
      en_sub_id="$(sub_first_lang_id "$en_file" "$LANG_EN")"
      [ -n "$en_sub_id" ] && args+=( --subtitle-tracks "$en_sub_id" --default-track "${en_sub_id}:no" ) \
                          || args+=( --no-subtitles )
    else
      args+=( --no-subtitles )
    fi
  fi
  args+=( "$video_file" )

  # --- Quelle 2: korrigierte deutsche Tonspur (extern) ---
  args+=( --language 0:"$LANG_DE" --track-name "0:Deutsch (synchronisiert)"
          --default-track "0:$de_default" "$de_ac3" )

  # --- Quelle 3: voller deutscher VobSub (linear synchronisiert, default aus) ---
  # VobSub ist Bitmap -> mkvmerge --sync kann nur LINEAR (Streckung + 1 Offset);
  # die stueckweisen Schnitte sind darauf nicht abbildbar. Bewusst akzeptiert.
  if [ -n "$de_vob_tid" ] && [ "$INCLUDE_DE_VOBSUB" = "1" ]; then
    local mul_num off_ms
    mul_num="$(awk -v s="$PAL_FACTOR_NOMINAL" 'BEGIN{printf "%d", (1/s)*1000000}')"
    off_ms="$(awk -v l="${SYNC_L0:-0}" 'BEGIN{printf "%d", l*1000}')"
    log "[$tag] dt. VobSub (voll, linear: off=${off_ms}ms, ${mul_num}/1000000)"
    args+=( --no-video --no-audio --no-chapters --no-attachments
            --subtitle-tracks "$de_vob_tid"
            --language "${de_vob_tid}:$LANG_DE"
            --track-name "${de_vob_tid}:Deutsch (voll, linear sync)"
            --default-track "${de_vob_tid}:no"
            --sync "${de_vob_tid}:${off_ms},${mul_num}/1000000"
            "$de_file" )
  elif [ -n "$de_vob_tid" ]; then
    log "[$tag] dt. VobSub vorhanden, aber INCLUDE_DE_VOBSUB=0 -> nicht eingebunden"
  else
    warn "[$tag] kein deutscher VobSub gefunden -> Ausgabe ohne deutschen Untertitel"
  fi

  "$MKVMERGE" "${args[@]}" >> "$LOGFILE" 2>&1
  local rc=$?
  # mkvmerge: rc=0 ok, rc=1 Warnungen (Ausgabe trotzdem erstellt), rc=2 Fehler
  if [ $rc -le 1 ] && [ -f "$out_file" ]; then
    [ $rc -eq 1 ] && warn "[$tag] mkvmerge mit Warnungen (rc=1), Ausgabe erstellt"
    log "[$tag] gemuxt: $(basename "$out_file")"; return 0
  fi
  err "[$tag] mkvmerge rc=$rc"; return 1
}
# mkvmerge-ID des ersten Audiostreams der EN-Datei
audio_first_id() {
  "$MKVMERGE" -J "$1" 2>/dev/null | python -c 'import sys,json;d=json.load(sys.stdin);print(next(t["id"] for t in d["tracks"] if t["type"]=="audio"))'
}
# mkvmerge-ID der ersten UT-Spur mit Sprache L
sub_first_lang_id() {
  "$MKVMERGE" -J "$1" 2>/dev/null | python -c '
import sys,json
L=sys.argv[1]; d=json.load(sys.stdin)
ids=[t["id"] for t in d["tracks"] if t["type"]=="subtitles" and t.get("properties",{}).get("language")==L]
print(ids[0] if ids else "")' "$2"
}

# ----------------------------------------------------------------------------
#  SCHRITT 7: Verifikation
# ----------------------------------------------------------------------------
# Laufzeit eines Streams in Sekunden; nutzt stream.duration ODER Matroska
# DURATION-Tag (HH:MM:SS.nnnnnnnnn). type=a|s|v, idx=0-basiert je Typ.
mkv_stream_seconds() {
  local file="$1" type="$2" idx="$3" d
  d="$("$FFPROBE" -v error -select_streams ${type}:${idx} -show_entries stream=duration -of csv=p=0 "$file" 2>/dev/null)"
  if [ -z "$d" ] || [ "$d" = "N/A" ]; then
    d="$("$FFPROBE" -v error -select_streams ${type}:${idx} -show_entries stream_tags=DURATION -of csv=p=0 "$file" 2>/dev/null \
        | awk -F: '{ if (NF==3) printf "%.3f", $1*3600+$2*60+$3 }')"
  fi
  echo "$d"
}

verify_output() {
  local out_file="$1" tag="$2"
  [ -f "$out_file" ] || { err "[$tag] Ausgabedatei fehlt"; return 1; }
  log "[$tag] --- Verifikation ---"
  "$FFPROBE" -v error -show_entries stream=index,codec_type,codec_name:stream_tags=language \
    -of default=noprint_wrappers=1:nokey=0 "$out_file" | sed 's/^/[VERIFY] /' >> "$LOGFILE"
  # Laufzeit: deutsche Tonspur gegen Video vergleichen (Matroska: DURATION-Tag).
  # Es gibt nur eine Audiospur (deutsch); Referenz ist das Video.
  local dur_vid dur_de
  dur_vid="$(mkv_stream_seconds "$out_file" v 0)"
  dur_de="$(mkv_stream_seconds "$out_file" a 0)"
  [ -z "$dur_vid" ] && dur_vid="$(duration_sec "$out_file")"
  [ -z "$dur_de" ] && dur_de="$dur_vid"
  local diff
  diff="$(awk -v a="$dur_vid" -v b="$dur_de" 'BEGIN{d=a-b; if(d<0)d=-d; printf "%.2f", d}')"
  log "[$tag] Laufzeit Video=$dur_vid s, DE-Audio=$dur_de s, Differenz=${diff}s"
  if awk -v d="$diff" -v m="$MAX_DURATION_DIFF" 'BEGIN{exit !(d>m)}'; then
    warn "[$tag] Laufzeitdifferenz ${diff}s > ${MAX_DURATION_DIFF}s -> bitte pruefen"
    return 1
  fi
  log "[$tag] Verifikation OK."
  return 0
}

# ----------------------------------------------------------------------------
#  Eine Episode komplett verarbeiten
# ----------------------------------------------------------------------------
process_episode() {
  local en="$1" de="$2" token="$3" title="$4"
  local tag="$token"
  local out_name="Star Trek Deep Space Nine - $token - $title.mkv"
  local out_file="$OUT_DIR/$out_name"
  # Matroska-Audio-Container (.mka): vertraegt filter_complex-Ausgabe robust,
  # mkvmerge bindet ihn problemlos ein (Codec ist AC3/E-AC3 darin).
  local de_ac3="$WORK_DIR/${tag}_de.mka"

  log ""
  log "######## EPISODE $token – \"$title\" ########"
  log "  EN: $(basename "$en")"
  log "  DE: $(basename "$de")"

  [ -f "$en" ] || { err "[$tag] EN-Datei fehlt, ueberspringe"; return 1; }
  [ -f "$de" ] || { err "[$tag] DE-Datei fehlt, ueberspringe"; return 1; }

  # Resume: fertige Ausgabe ueberspringen
  if [ -f "$out_file" ]; then
    log "[$tag] Ausgabe existiert bereits -> uebersprungen (Resume)."
    return 0
  fi

  # SCHRITT 2: Analyse
  log "[$tag] DE-fps=$(video_fps "$de")  EN-fps=$(video_fps "$en")"

  # SCHRITT 3+4: Segment-Sync + Audio bauen (im Dry-Run nur Plan)
  build_audio_segmented "$en" "$de" "$tag" "$de_ac3" \
    || { err "[$tag] Audio-Bau/Sync fehlgeschlagen, ueberspringe"; return 1; }

  if [ "$DRY_RUN" = 1 ]; then
    log "[$tag] DRY-RUN: Plan erstellt -> $out_name (kein Mux)."
    return 0
  fi
  # SCHRITT 6: Muxing
  mux_episode "$en" "$de" "$de_ac3" "$out_file" "$tag" || { err "[$tag] Muxing fehlgeschlagen, ueberspringe"; return 1; }
  # SCHRITT 7: Verifikation
  verify_output "$out_file" "$tag" || warn "[$tag] Verifikation mit Befund abgeschlossen."

  log "[$tag] FERTIG."
  return 0
}

# ----------------------------------------------------------------------------
#  Hauptablauf
# ----------------------------------------------------------------------------
main() {
  set_log "$LOG_DIR/run_$(date +%Y%m%d_%H%M%S).log"
  log "=== DS9 Sync-Pipeline gestartet  (DRY_RUN=$DRY_RUN) ==="
  log "EN_DIR=$EN_DIR  DE_DIR=$DE_DIR  OUT_DIR=$OUT_DIR"
  check_tools
  build_matches
  [ "${#EPISODES[@]}" -eq 0 ] && { err "Keine Episoden gematcht. Pruefe Verzeichnisse/mapping.csv."; exit 1; }
  print_dry_table

  local ok=0 fail=0 row
  for row in "${EPISODES[@]}"; do
    IFS='|' read -r en de token title <<< "$row"
    if [ -n "$ONLY_EP" ] && [ "$(echo "$token" | grep -oiE "$ONLY_EP")" = "" ]; then
      continue
    fi
    if process_episode "$en" "$de" "$token" "$title"; then ok=$((ok+1)); else fail=$((fail+1)); fi
  done

  log ""
  log "=== ZUSAMMENFASSUNG: $ok erfolgreich, $fail fehlgeschlagen ==="
  log "Log: $LOGFILE"
}

main
