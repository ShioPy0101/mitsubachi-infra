#!/usr/bin/env bash
set -Eeuo pipefail

# Preview の確認は deploy ユーザー、--ai-audio は Go のサービスユーザーで実行する。
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --ai-audio ) ]]; then
  printf 'Usage: %s [--ai-audio]\n' "$0" >&2
  exit 2
fi

resolve_tool() {
  local label="$1"
  local configured="$2"

  if [[ "${configured}" == */* ]]; then
    [[ -x "${configured}" ]] || {
      printf 'ERROR: %s is not executable: %s\n' "${label}" "${configured}" >&2
      return 1
    }
    printf '%s\n' "${configured}"
    return 0
  fi

  command -v "${configured}" 2>/dev/null || {
    printf 'ERROR: %s is not installed or is outside PATH: %s\n' \
      "${label}" "${configured}" >&2
    return 1
  }
}

version_line() {
  local label="$1"
  local path="$2"
  shift 2
  local output

  output="$("${path}" "$@" 2>&1)" || {
    printf 'ERROR: %s exists but version check failed: %s\n' "${label}" "${path}" >&2
    return 1
  }
  printf '%s: %s\n' "${label}" "${output%%$'\n'*}"
}

ffmpeg_path="$(resolve_tool ffmpeg "${MEDIA_FFMPEG_PATH:-ffmpeg}")"
ffprobe_path="$(resolve_tool ffprobe "${MEDIA_FFPROBE_PATH:-ffprobe}")"
version_line ffmpeg "${ffmpeg_path}" -version
version_line ffprobe "${ffprobe_path}" -version

if [[ "${1:-}" == --ai-audio ]]; then
  # 既知の無音で本番設定に必要なフィルターとエンコーダーを同時に実行し、
  # Go サービスのユーザーが生成物を FFprobe で読み戻せることを確認する。
  output_dir="$(mktemp -d)"
  trap 'rm -rf -- "${output_dir}"' EXIT
  "${ffmpeg_path}" -nostdin -nostats -hide_banner -loglevel info \
    -f lavfi -i 'anullsrc=r=44100:cl=mono' -t 1 \
    -af 'silencedetect=n=-35dB:d=0.2' \
    -c:a libmp3lame -b:a 96k "${output_dir}/check.mp3" 2>"${output_dir}/ffmpeg.log" || {
      cat "${output_dir}/ffmpeg.log" >&2
      exit 1
    }
  if ! grep -Fq 'silence_start:' "${output_dir}/ffmpeg.log" ||
     ! grep -Fq 'silence_end:' "${output_dir}/ffmpeg.log"; then
    printf 'ERROR: FFmpeg did not report both silence boundaries\n' >&2
    exit 1
  fi
  codec="$("${ffprobe_path}" -v error -select_streams a:0 -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 "${output_dir}/check.mp3")"
  if [[ "${codec}" != mp3 ]]; then
    printf 'ERROR: Expected MP3 output, got %s\n' "${codec}" >&2
    exit 1
  fi
  printf 'OK: silencedetect, libmp3lame and FFprobe MP3 readback\n'
  exit 0
fi

vips_path="$(resolve_tool vips "${MEDIA_VIPS_PATH:-vips}")"
version_line vips "${vips_path}" --version
