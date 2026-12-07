## Summary
A lossless Apple Music stream was labeled **lossy** for the whole track. Music sets up its AAC rendition again shortly after the track's own ALAC line. The engine took that AAC line as "the track's own decoder is lossy" and marked the source lossy, even though the track's own lossless line had already decided it. This is the long-standing user report that the bit depth "indicates lossy when it's clearly not". Seen 1 of 2 seek-test streams on a dev build of 0.21 plus the #123–#125 fixes (bad75e7); the code path is the same in 0.21 (607c08a).

## Log (Down In It, a 44.1k/16 lossless stream)
```
[  4.556] library: Apple Music AAC audio file, subscription, no file on disk
[  4.557] new track Down In It: Music says 44100 Hz for a streamed track …; holding at the gate …
[  5.079] decoder: 44100.0 Hz (lossy)
[  5.319] decoder: 44100.0 Hz (lossless)
[  5.321] new track Down In It: decoder 44100.0 Hz lossless …, DAC 88200 Hz -> switch to 44100
[  5.403] decoder: 44100.0 Hz (lossy)
[  5.403] the track's own decoder is lossy (44100 Hz)
[  5.403] source marked lossy: track's own decoder line 44100 Hz (lossy) within window
[  5.525] decoder line at 16 bit in the track's window ignored: its depth came from an earlier line (probably the next track's)
[ 14.235] source depth from the samples: neither 16 nor 24 bit (…: lossy (it started on a lossy decoder))
```
Music's raw log pairs each AAC setup with an ALAC one 0.1–0.4 s later and repeats the pair on every seek, rewind or rebuffer.

## Expected
Once the track's own lossless line has been seen, a later AAC line at the same rate shouldn't mark the source lossy; at most it should restart the depth measurement. A track whose only own lines are lossy should still read lossy.
