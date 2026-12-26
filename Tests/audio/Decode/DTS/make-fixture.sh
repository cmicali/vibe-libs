#!/bin/sh
# Six different tones in WAVE order. 1,344 kbps gives 1,792 bytes per
# packet, which also packs into a whole number of 14-bit words.
set -eu
cd "$(dirname "$0")"
ffmpeg -v error -y -f lavfi -i 'aevalsrc=0.25*sin(2*PI*400*t)|0.25*sin(2*PI*600*t)|0.25*sin(2*PI*800*t)|0.25*sin(2*PI*80*t)|0.25*sin(2*PI*1000*t)|0.25*sin(2*PI*1200*t):c=5.1:s=48000' \
    -c:a dca -strict -2 -b:a 1344k -frames:a 12 -f dts tones.dts

# No encoder here writes odd-size.dts, crc-14bit.dts, loud-joint.dts, or
# changing-bands.dts. Each is a few packets of random but valid fields.
# AudioFileHandleDTSTests holds a sample of ffmpeg's decode of each.

# A loud bass tone exercises both 24-bit limits in the predictor.
ffmpeg -v error -y -f lavfi -i 'aevalsrc=0.99*sin(2*PI*300*t):s=48000:c=mono' \
    -c:a dca -dca_adpcm 1 -strict -2 -b:a 768k -frames:a 2 -f dts peak.dts
