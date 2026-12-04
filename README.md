# kino-wav

Pure-Crystal streaming RIFF/WAVE audio encoder and decoder operating directly on Crystal `IO` streams.

## Features

- Zero C or FFmpeg runtime dependencies
- Streaming `IO` encode & decode (works on seekable and non-seekable streams)
- Formats: PCM8, PCM16, PCM24, PCM32, IEEE Float32, `WAVE_FORMAT_EXTENSIBLE`, G.711 A-law / u-law, IMA-ADPCM, MS-ADPCM
- Frame-accurate seeking on seekable `IO`s

G.711 companding is shared through the standalone `kino-pcm` shard.
Use `Kino::PCM::G711` for direct sample companding. Neither this shard nor
`kino-pcm` depends on the all-format `kino` facade.
