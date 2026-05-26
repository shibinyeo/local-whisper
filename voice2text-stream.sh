#!/bin/bash

################################################################################
# Voice-to-Text Stream: chunked transcription while recording (mic + desktop)
#
# Toggle: first keypress starts recording (ffmpeg segment muxer + mixed Pulse
# inputs); second keypress stops capture. Whisper runs per completed segment;
# final text is merged into ~/recordings/whisper-recordings/YYYY-MM-DD/transcript_N.txt
#
# Pulse device hints:
#   pactl list short sources
#   wpctl status
# Set STREAM_PULSE_MIC / STREAM_PULSE_MONITOR if desktop or mic is wrong.
#
# STREAM_DEBUG=1  — print pactl/wpctl and verbose hints to stderr.
# STREAM_SEGMENT_SEC — chunk length in seconds (default 25, minimum 10).
################################################################################

set -euo pipefail

STATE_DIR="${XDG_RUNTIME_DIR:-/tmp}/voice2text-stream"
STATE_FILE="$STATE_DIR/state"

WHISPER_CPP="${WHISPER_CPP:-$HOME/.local/bin/whisper.cpp}"
WHISPER_MODEL="${WHISPER_MODEL:-$HOME/.local/share/whisper.cpp/ggml-small.en-q5_1.bin}"
WHISPER_LANGUAGE="${WHISPER_LANGUAGE:-en}"

SAMPLE_RATE=16000
CHANNELS=1
STREAM_PULSE_MIC="${STREAM_PULSE_MIC:-default}"
# Default monitor: works on many PipeWire+pulse setups; override if silent.
STREAM_PULSE_MONITOR="${STREAM_PULSE_MONITOR:-@DEFAULT_SINK@.monitor}"

OUTPUT_ROOT="${VOICE2TEXT_STREAM_OUT:-$HOME/recordings/whisper-recordings}"

STREAM_SEGMENT_SEC="${STREAM_SEGMENT_SEC:-25}"
STREAM_DEBUG="${STREAM_DEBUG:-0}"
STREAM_LOG_FFMPEG_CMD="${STREAM_LOG_FFMPEG_CMD:-1}"

USE_NOTIFICATIONS=true

################################################################################
# CLI (optional): --interval SEC
################################################################################

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --interval)
                STREAM_SEGMENT_SEC="${2:?--interval requires a number}"
                shift 2
                ;;
            *)
                echo "Unknown option: $1" >&2
                echo "Usage: $0 [--interval SEC]" >&2
                exit 1
                ;;
        esac
    done
}

################################################################################
# stderr diagnostics (no log file)
################################################################################

notify() {
    if [[ "$USE_NOTIFICATIONS" == "true" ]] && command -v notify-send &> /dev/null; then
        notify-send "Voice2Text-Stream" "$1" --urgency=low --expire-time=3000
    fi
}

tail_file_to_stderr() {
    local path="$1"
    local label="$2"
    local n="${3:-40}"
    echo "[voice2text-stream] $label ($path):" >&2
    if [[ -f "$path" ]] && [[ -s "$path" ]]; then
        tail -n "$n" "$path" | while IFS= read -r line || [[ -n "$line" ]]; do
            echo "  | $line" >&2
        done
    else
        echo "  (missing or empty)" >&2
    fi
}

################################################################################
# State
################################################################################

init_state() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    if [[ ! -f "$STATE_FILE" ]]; then
        echo "stopped" > "$STATE_FILE"
    fi
}

get_state() {
    {
        flock -s 3
        tr -d '\n' < "$STATE_FILE"
    } 3< "$STATE_FILE"
}

set_state() {
    local new_state="$1"
    {
        flock -x 3
        echo "$new_state" > "$STATE_FILE"
    } 3< "$STATE_FILE"
}

################################################################################
# Dependencies
################################################################################

check_dependencies() {
    local missing=()

    if [[ ! -x "$WHISPER_CPP" ]]; then
        missing+=("whisper.cpp not found at $WHISPER_CPP")
    fi
    if [[ ! -f "$WHISPER_MODEL" ]]; then
        missing+=("model not found at $WHISPER_MODEL")
    fi
    if ! command -v ffmpeg &> /dev/null; then
        missing+=("ffmpeg is required for voice2text-stream")
    fi
    if ! command -v flock &> /dev/null; then
        missing+=("flock required for state locking")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: Missing dependencies:" >&2
        printf '%s\n' "${missing[@]}" >&2
        exit 1
    fi
}

get_ffmpeg_pid() {
    if [[ -f "$STATE_DIR/ffmpeg.pid" ]]; then
        local pid
        pid=$(cat "$STATE_DIR/ffmpeg.pid" 2>/dev/null || echo "")
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    return 1
}

################################################################################
# Debug helpers
################################################################################

log_audio_discovery() {
    if [[ "$STREAM_DEBUG" != "1" ]]; then
        return 0
    fi
    echo "[voice2text-stream] STREAM_DEBUG: pactl list short sources" >&2
    if command -v pactl &> /dev/null; then
        pactl list short sources 2>&1 | while IFS= read -r line || [[ -n "$line" ]]; do
            echo "  pactl: $line" >&2
        done
    else
        echo "[voice2text-stream] STREAM_DEBUG: pactl not in PATH" >&2
    fi
    if command -v wpctl &> /dev/null; then
        echo "[voice2text-stream] STREAM_DEBUG: wpctl status" >&2
        wpctl status 2>&1 | while IFS= read -r line || [[ -n "$line" ]]; do
            echo "  wpctl: $line" >&2
        done
    fi
}

clamp_segment_sec() {
    local s="$STREAM_SEGMENT_SEC"
    if ! [[ "$s" =~ ^[0-9]+$ ]]; then
        echo "[voice2text-stream] STREAM_SEGMENT_SEC invalid ($s), using 25" >&2
        STREAM_SEGMENT_SEC=25
        return
    fi
    if [[ "$s" -lt 10 ]]; then
        echo "[voice2text-stream] STREAM_SEGMENT_SEC=$s below minimum 10; clamping to 10" >&2
        STREAM_SEGMENT_SEC=10
    fi
}

################################################################################
# Recording (ffmpeg: mic + monitor -> amix -> segmented WAV)
################################################################################

start_stream_recording() {
    local st
    st=$(get_state)
    if [[ "$st" == "finalizing" ]]; then
        notify "Still finishing last session — try again shortly."
        return 1
    fi
    if [[ "$st" != "stopped" ]]; then
        notify "Stream busy (state=$st)."
        return 1
    fi

    if pid=$(get_ffmpeg_pid); then
        notify "Stream recorder already running."
        return 1
    fi

    clamp_segment_sec

    local day_dir out_day n final_txt work segdir
    day_dir=$(date +%Y-%m-%d)
    out_day="$OUTPUT_ROOT/$day_dir"
    mkdir -p "$out_day"
    n=1
    while [[ -f "$out_day/transcript_${n}.txt" ]]; do
        n=$((n + 1))
    done
    final_txt="$out_day/transcript_${n}.txt"
    work="$STATE_DIR/work/${day_dir}_$n"
    segdir="$work/segments"
    mkdir -p "$segdir"

    echo "${day_dir}/${n}" > "$STATE_DIR/current_session"
    echo "$out_day" > "$STATE_DIR/session_output_path"
    echo "$work" > "$STATE_DIR/session_work_path"

    log_audio_discovery

    local ffmpeg_stderr="$work/ffmpeg_stderr.log"
    : > "$ffmpeg_stderr"

    local filter_complex="[0:a]aresample=${SAMPLE_RATE},aformat=sample_fmts=s16:channel_layouts=mono[a0];[1:a]aresample=${SAMPLE_RATE},aformat=sample_fmts=s16:channel_layouts=mono[a1];[a0][a1]amix=inputs=2:duration=longest:dropout_transition=2[aout]"

    local -a ff_cmd=(
        ffmpeg -hide_banner -nostats
        -f pulse -i "$STREAM_PULSE_MIC"
        -f pulse -i "$STREAM_PULSE_MONITOR"
        -filter_complex "$filter_complex"
        -map "[aout]"
        -acodec pcm_s16le -ar "$SAMPLE_RATE" -ac "$CHANNELS"
        -f segment -segment_time "$STREAM_SEGMENT_SEC" -reset_timestamps 1
        "$segdir/chunk_%05d.wav"
    )

    if [[ "$STREAM_LOG_FFMPEG_CMD" == "1" ]] || [[ "$STREAM_DEBUG" == "1" ]]; then
        echo "[voice2text-stream] ffmpeg command: $(printf '%q ' "${ff_cmd[@]}")" >&2
    fi

    # stderr to work dir; with STREAM_DEBUG, stderr file grows (full ffmpeg messages).
    "${ff_cmd[@]}" 2>>"$ffmpeg_stderr" &

    local ff_pid=$!
    echo "$ff_pid" > "$STATE_DIR/ffmpeg.pid"

    sleep 0.35
    if ! kill -0 "$ff_pid" 2>/dev/null; then
        tail_file_to_stderr "$ffmpeg_stderr" "ffmpeg_stderr"
        rm -f "$STATE_DIR/ffmpeg.pid"
        rm -rf "$work"
        notify "Stream record failed (mic/monitor?). Run with STREAM_DEBUG=1 for device listing on stderr."
        return 1
    fi

    set_state "recording"
    notify "Stream recording started ($day_dir transcript $n)"

    ( run_segment_worker "$work" "$segdir" "$out_day" "$final_txt" "$ffmpeg_stderr" ) & disown
}

stop_stream_recording() {
    local pid=""
    if pid=$(get_ffmpeg_pid); then
        kill -INT "$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
        local timeout=50
        while kill -0 "$pid" 2>/dev/null && [[ $timeout -gt 0 ]]; do
            sleep 0.1
            timeout=$((timeout - 1))
        done
        rm -f "$STATE_DIR/ffmpeg.pid"
    fi

    set_state "finalizing"
    notify "Recording stopped; finalizing transcript."
}

################################################################################
# Worker: drain segments, whisper, merge
################################################################################

run_segment_worker() {
    local work="$1"
    local segdir="$2"
    local out_day="$3"
    local final_txt="$4"
    local ffmpeg_stderr="$5"

    local ff_pid=""
    if [[ -f "$STATE_DIR/ffmpeg.pid" ]]; then
        ff_pid=$(cat "$STATE_DIR/ffmpeg.pid" 2>/dev/null || echo "")
    fi
    if [[ -z "$ff_pid" ]]; then
        merge_chunk_txts "$work" "$final_txt"
        rm -f "$work"/chunk_*.txt 2>/dev/null || true
        rm -rf "$work/segments" 2>/dev/null || true
        set_state "stopped"
        rm -rf "$work"
        notify "Nothing to transcribe."
        return 0
    fi

    local pending=0
    local ffmpeg_was_alive=true

    while true; do
        if [[ -n "$ff_pid" ]] && kill -0 "$ff_pid" 2>/dev/null; then
            ffmpeg_was_alive=true
        else
            ffmpeg_was_alive=false
        fi

        local curr next
        curr=$(printf '%s/chunk_%05d.wav' "$segdir" "$pending")
        next=$(printf '%s/chunk_%05d.wav' "$segdir" "$((pending + 1))")

        if [[ -f "$next" ]]; then
            if transcribe_segment_wav "$curr" "$work/chunk_$(printf '%05d' "$pending").txt" "$pending"; then
                rm -f "$curr"
            fi
            pending=$((pending + 1))
            continue
        fi

        if [[ "$ffmpeg_was_alive" == "false" ]]; then
            sleep 0.6
            if [[ -f "$curr" ]]; then
                if transcribe_segment_wav "$curr" "$work/chunk_$(printf '%05d' "$pending").txt" "$pending"; then
                    rm -f "$curr"
                fi
                pending=$((pending + 1))
                continue
            fi
            break
        fi

        sleep 0.25
    done

    if [[ "$ffmpeg_was_alive" == "false" ]] && [[ ! -f "$segdir/chunk_00000.wav" ]] && [[ "$pending" -eq 0 ]]; then
        tail_file_to_stderr "$ffmpeg_stderr" "ffmpeg_stderr"
    fi

    merge_chunk_txts "$work" "$final_txt"

    rm -f "$work"/chunk_*.txt 2>/dev/null || true

    if compgen -G "$segdir/*.wav" > /dev/null 2>&1; then
        mkdir -p "$out_day/debug_wavs"
        local orphan
        for orphan in "$segdir"/*.wav; do
            [[ -f "$orphan" ]] || continue
            local base_or
            base_or=$(basename "$orphan")
            mv -f "$orphan" "$out_day/debug_wavs/$base_or" 2>/dev/null || echo "[voice2text-stream] could not move failed wav: $orphan" >&2
        done
    fi
    rm -rf "$work/segments" 2>/dev/null || true

    set_state "stopped"
    rm -rf "$work"
    notify "Transcript saved: $final_txt"
}

transcribe_segment_wav() {
    local wav="$1"
    local transcript_txt="$2"
    local index="$3"
    local base="${transcript_txt%.txt}"
    local whisper_err="$base.whisper_stderr.log"
    : > "$whisper_err"

    set +e
    "$WHISPER_CPP" \
        --model "$WHISPER_MODEL" \
        --language "$WHISPER_LANGUAGE" \
        --output-txt \
        --output-file "$base" \
        "$wav" \
        2>>"$whisper_err"
    local code=$?
    set -e

    if [[ "$code" -ne 0 ]]; then
        tail_file_to_stderr "$whisper_err" "whisper_stderr" 60
        notify "Whisper failed chunk $index. Run from a terminal to see stderr tail."
        rm -f "$whisper_err"
        return 1
    fi

    if [[ ! -f "$transcript_txt" ]]; then
        tail_file_to_stderr "$whisper_err" "whisper_stderr" 60
        notify "Whisper failed chunk $index (missing output). Run from a terminal to see stderr tail."
        rm -f "$whisper_err"
        return 1
    fi

    rm -f "$whisper_err"
    return 0
}

merge_chunk_txts() {
    local work="$1"
    local final_txt="$2"

    mapfile -t files < <(find "$work" -maxdepth 1 -name 'chunk_[0-9][0-9][0-9][0-9][0-9].txt' -print | LC_ALL=C sort)

    if [[ ${#files[@]} -eq 0 ]]; then
        : > "$final_txt"
        notify "Warning: empty transcript (no audio captured?)."
        return 0
    fi

    : > "$final_txt"
    local i=0
    for f in "${files[@]}"; do
        if [[ $i -gt 0 ]]; then
            printf '\n\n' >>"$final_txt"
        fi
        cat "$f" >>"$final_txt"
        i=$((i + 1))
    done

    local blen
    blen=$(stat -c%s "$final_txt" 2>/dev/null || echo 0)
    if [[ "$blen" -eq 0 ]]; then
        notify "Warning: transcript is zero bytes."
    fi
}

################################################################################
# Main
################################################################################

main() {
    parse_args "$@"
    init_state
    check_dependencies

    local current_state
    current_state=$(get_state)

    case "$current_state" in
        stopped)
            start_stream_recording
            ;;
        recording)
            stop_stream_recording
            ;;
        finalizing)
            notify "Still finalizing last recording — try again shortly."
            ;;
        *)
            echo "[voice2text-stream] unknown state '$current_state' resetting to stopped" >&2
            set_state "stopped"
            exit 1
            ;;
    esac
}

main "$@"
