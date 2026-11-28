#!/bin/bash
set -euo pipefail

if [[ $# -ne 5 || $1 != insert || $2 != --format || $4 != --device-id ]]; then
    printf 'Usage: bash %s insert --format {bitwig-native|vst3|clap|vst2} --device-id <ID>\n' "$0" >&2
    exit 2
fi

format=$3
device_id=$5
case "$format" in
    bitwig-native)
        if [[ ! $device_id =~ ^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$ ]]; then
            printf 'error invalid_device_id\n' >&2
            exit 2
        fi
        ;;
    vst3|clap|vst2) ;;
    *) printf 'error unsupported_format\n' >&2; exit 2 ;;
esac

curl_options=(--silent --show-error --fail-with-body --noproxy '*' --max-time 5
    --request POST --header 'X-Bitwig-Device-Launcher: 1')
if [[ $format == bitwig-native ]]; then
    exec curl "${curl_options[@]}" "http://127.0.0.1:43187/insert/$device_id"
fi
printf '%s' "$device_id" | curl "${curl_options[@]}" --data-binary @- "http://127.0.0.1:43187/insert/$format"
