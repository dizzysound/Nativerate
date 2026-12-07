let enc = "2026-12-06 16:29:19.888 Df Music[42555:359077d] [com.apple.coreaudio:ac]   ACMP4AACBaseEncoder.cpp:311   (0x77afceca40) Input format:  2 ch,  44100 Hz, Float32, interleaved"
print("encoder line ->", DecoderInputFormat.parse(enc) as Any)
