#!/bin/bash
# Remakes video.mp4 (3.2 s, H.264, 64x64) and audio.m4a (2.975 s, AAC) as fragmented MP4 whose
# moov declares the full duration, as YouTube's DASH streams do; AVFoundation then reads each
# as twice its length (decision 0005). Needs ffmpeg; the files are committed, so tests do not.
set -euo pipefail
cd "$(dirname "$0")"
ffmpeg -loglevel error -y -f lavfi -i testsrc=size=64x64:rate=10 -t 3 -c:v libx264 -pix_fmt yuv420p -g 10 \
    -movflags frag_keyframe+dash+global_sidx -f mp4 video.mp4
ffmpeg -loglevel error -y -f lavfi -i sine=frequency=440:sample_rate=44100 -t 3 -c:a aac -b:a 32k \
    -movflags frag_keyframe+dash+global_sidx -f mp4 audio.m4a
python3 -I declare.py video.mp4 3.2
python3 -I declare.py audio.m4a 2.975
