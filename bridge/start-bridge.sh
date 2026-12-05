#!/bin/bash
# Connects to D3200 Bridge's PCM tap and plays it into the
# "soundcore Work" virtual audio device.
# Usage: ./start-bridge.sh [port] [device-name]
set -uo pipefail
cd "$(dirname "$0")"

PORT="${1:-17890}"
DEVICE="${2:-soundcore Work}"

if [ ! -x ./pcm2blackhole ]; then
  echo "pcm2blackhole missing; build it with:"
  echo "  swiftc -swift-version 5 -o pcm2blackhole main.swift AudioProcessor.swift DriftResampler.swift -framework AVFoundation -framework CoreAudio"
  exit 1
fi

echo "Waiting for D3200 Bridge on 127.0.0.1:$PORT ..." >&2
while true; do
  # -d: don't read stdin (a pipe that immediately EOFs would half-close the
  # socket and make the app drop us). Restart to pick up the next app run.
  nc -d 127.0.0.1 "$PORT" | ./pcm2blackhole "$DEVICE"
  sleep 1
done
