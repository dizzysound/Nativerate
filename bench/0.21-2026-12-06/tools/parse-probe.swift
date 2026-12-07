let enc = "2026-12-06 16:29:19.888 Df Music[42555:359077d] [com.apple.coreaudio:ac]   ACMP4AACBaseEncoder.cpp:311   (0x77afceca40) Input format:  2 ch,  44100 Hz, Float32, interleaved"
print("encoder line ->", DecoderInputFormat.parse(enc) as Any)
let alacFull = "2026-12-06 16:29:20.001 Df Music[42555:359077d] [com.apple.coreaudio:ac]   ACAppleLosslessDecoder.cpp:123   (0x77afceca40) Input format:  2 ch,  96000 Hz, 'alac' (0x00000000) from 24-bit source, 4096 frames/packet"
print("alac line ->", DecoderInputFormat.parse(alacFull) as Any)
let aacDec = "2026-12-06 16:29:20.001 Df Music[42555:359077d] [com.apple.coreaudio:ac]   ACMP4AACBaseDecoder.cpp:200   (0x77afceca40) Input format:  2 ch,  44100 Hz, 'aac ' (0x00000000) 0 bits/channel, 1024 frames/packet"
print("aac decoder line ->", DecoderInputFormat.parse(aacDec) as Any)
