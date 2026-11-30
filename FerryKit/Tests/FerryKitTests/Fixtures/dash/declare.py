"""Writes the full duration into a fragmented MP4's moov (mvhd, tkhd, mdhd), as YouTube's
DASH files declare it; ffmpeg's fragmented output declares 0."""
import struct, sys

def boxes(d, start, end):
    at = start
    while at + 8 <= end:
        size, kind = struct.unpack('>I4s', d[at:at + 8])
        header = 8
        if size == 1:
            size = struct.unpack('>Q', d[at + 8:at + 16])[0]; header = 16
        elif size == 0:
            size = end - at
        yield kind.decode('latin-1'), at + header, at + size
        at += size

def patch(path, seconds):
    d = bytearray(open(path, 'rb').read())
    moov = next(b for b in boxes(d, 0, len(d)) if b[0] == 'moov')
    def put(body, off0, off1, value):
        v = d[body]
        if v == 1:
            d[body + off1:body + off1 + 8] = struct.pack('>Q', value)
        else:
            d[body + off0:body + off0 + 4] = struct.pack('>I', value)
    movie_scale = None
    for kind, body, end in boxes(d, moov[1], moov[2]):
        if kind == 'mvhd':
            v = d[body]
            movie_scale = struct.unpack('>I', d[body + (20 if v == 1 else 12):][:4])[0]
            put(body, 16, 24, round(seconds * movie_scale))
    for kind, body, end in boxes(d, moov[1], moov[2]):
        if kind != 'trak':
            continue
        for k2, b2, e2 in boxes(d, body, end):
            if k2 == 'tkhd':
                put(b2, 20, 28, round(seconds * movie_scale))
            if k2 == 'mdia':
                for k3, b3, e3 in boxes(d, b2, e2):
                    if k3 == 'mdhd':
                        v = d[b3]
                        scale = struct.unpack('>I', d[b3 + (20 if v == 1 else 12):][:4])[0]
                        put(b3, 16, 24, round(seconds * scale))
    open(path, 'wb').write(d)

patch(sys.argv[1], float(sys.argv[2]))
