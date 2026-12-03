module Kino::WAV
  # G.711 mu-law / A-law and Microsoft / IMA-ADPCM sample codecs.
  module Codecs
    IMA_INDEX_TABLE = StaticArray[
      -1, -1, -1, -1, 2, 4, 6, 8,
      -1, -1, -1, -1, 2, 4, 6, 8,
    ]

    IMA_STEP_TABLE = StaticArray[
      7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
      19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
      50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
      130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
      337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
      876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
      2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
      5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
      15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]

    MS_ADAPT_TABLE = StaticArray[
      230, 230, 230, 230, 307, 409, 512, 614,
      768, 614, 512, 409, 307, 230, 230, 230,
    ]

    MS_COEFF1 = StaticArray[256, 512, 0, 192, 240, 460, 392]
    MS_COEFF2 = StaticArray[0, -256, 0, 64, 0, -208, -232]

    def self.decode_ulaw(u : UInt8) : Float32
      v = (~u).to_i32
      sign = v & 0x80
      exp = (v >> 4) & 0x07
      mant = v & 0x0F
      sample = ((mant << 3) + 0x84) << exp
      sample -= 0x84
      pcm = sign != 0 ? -sample : sample
      (pcm.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
    end

    def self.encode_ulaw(sample : Float32) : UInt8
      pcm = (sample.clamp(-1.0_f32, 1.0_f32) * 32767.0_f32).round.to_i32.clamp(-32768, 32767)
      sign = pcm < 0 ? 0x80 : 0
      mag = pcm < 0 ? -pcm : pcm
      mag = 32635 if mag > 32635
      mag += 0x84
      exp = 7
      mask = 0x4000
      while exp > 0 && (mag & mask) == 0
        exp -= 1
        mask >>= 1
      end
      mant = (mag >> (exp + 3)) & 0x0F
      (~(sign | (exp << 4) | mant) & 0xFF).to_u8
    end

    def self.decode_alaw(a : UInt8) : Float32
      v = (a ^ 0x55_u8).to_i32
      t = (v & 0x0F) << 4
      seg = (v & 0x70) >> 4
      case seg
      when 0 then t += 8
      when 1 then t += 0x108
      else
        t += 0x108
        t <<= (seg - 1)
      end
      pcm = (v & 0x80) != 0 ? t : -t
      (pcm.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
    end

    def self.encode_alaw(sample : Float32) : UInt8
      pcm = (sample.clamp(-1.0_f32, 1.0_f32) * 32767.0_f32).round.to_i32.clamp(-32768, 32767)
      sign = pcm >= 0 ? 0x80 : 0
      mag = pcm < 0 ? -pcm : pcm
      mag = 32767 if mag > 32767
      if mag >= 256
        exp = 7
        mask = 0x4000
        while exp > 1 && (mag & mask) == 0
          exp -= 1
          mask >>= 1
        end
        mant = (mag >> (exp + 3)) & 0x0F
        out_b = sign | (exp << 4) | mant
      else
        out_b = sign | (mag >> 4)
      end
      ((out_b ^ 0x55) & 0xFF).to_u8
    end

    def self.ima_step(nibble : Int32, predictor : Int32, step_idx : Int32) : Tuple(Int32, Int32)
      step = IMA_STEP_TABLE[step_idx]
      diff = step >> 3
      diff += step if (nibble & 4) != 0
      diff += step >> 1 if (nibble & 2) != 0
      diff += step >> 2 if (nibble & 1) != 0
      pred = (nibble & 8) != 0 ? (predictor - diff) : (predictor + diff)
      pred = pred.clamp(-32768, 32767)
      idx = (step_idx + IMA_INDEX_TABLE[nibble & 0x0F]).clamp(0, 88)
      {pred, idx}
    end

    def self.ima_encode_sample(target : Int32, predictor : Int32, step_idx : Int32) : Tuple(Int32, Int32, Int32)
      step = IMA_STEP_TABLE[step_idx]
      diff = target - predictor
      nibble = 0
      if diff < 0
        nibble = 8
        diff = -diff
      end
      vpdiff = step >> 3
      if diff >= step
        nibble |= 4
        diff -= step
        vpdiff += step
      end
      if diff >= (step >> 1)
        nibble |= 2
        diff -= step >> 1
        vpdiff += step >> 1
      end
      if diff >= (step >> 2)
        nibble |= 1
        vpdiff += step >> 2
      end
      pred = (nibble & 8) != 0 ? (predictor - vpdiff) : (predictor + vpdiff)
      pred = pred.clamp(-32768, 32767)
      idx = (step_idx + IMA_INDEX_TABLE[nibble]).clamp(0, 88)
      {nibble, pred, idx}
    end

    # Decodes one Microsoft IMA-ADPCM WAV block into interleaved Float32 samples.
    # Returns number of PCM frames decoded.
    def self.decode_ima_block(block : Bytes, channels : Int32, dst : Slice(Float32)) : Int32
      return 0 if block.size < channels * 4
      le = IO::ByteFormat::LittleEndian
      pred = Array(Int32).new(channels, 0)
      idx = Array(Int32).new(channels, 0)

      # Header: 4 bytes per channel (Int16 predictor, UInt8 step_idx, UInt8 reserved)
      channels.times do |channel|
        off = channel * 4
        pred[channel] = le.decode(Int16, block[off, 2]).to_i32
        idx[channel] = block[off + 2].to_i32.clamp(0, 88)
        dst[channel] = (pred[channel].to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
      end

      frame = 1
      pos = channels * 4
      # Data consists of interleaved 4-byte (8-nibble) words per channel
      while pos + channels * 4 <= block.size
        channels.times do |channel|
          4.times do |byte_idx|
            byte = block[pos + channel * 4 + byte_idx].to_i32
            n0 = byte & 0x0F
            n1 = (byte >> 4) & 0x0F
            p0, i0 = ima_step(n0, pred[channel], idx[channel])
            p1, i1 = ima_step(n1, p0, i0)
            pred[channel] = p1
            idx[channel] = i1
            f0 = frame + byte_idx * 2
            f1 = f0 + 1
            dst[f0 * channels + channel] = (p0.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32) if f0 * channels + channel < dst.size
            dst[f1 * channels + channel] = (p1.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32) if f1 * channels + channel < dst.size
          end
        end
        frame += 8
        pos += channels * 4
      end
      frame
    end

    # Decodes one Microsoft MS-ADPCM WAV block into interleaved Float32 samples.
    def self.decode_ms_adpcm_block(block : Bytes, channels : Int32, dst : Slice(Float32)) : Int32
      hdr_size = channels * 7
      return 0 if block.size < hdr_size
      le = IO::ByteFormat::LittleEndian

      bpred = Array(Int32).new(channels) { |channel| block[channel].to_i32.clamp(0, 6) }
      delta = Array(Int32).new(channels) { |channel| le.decode(Int16, block[channels + channel * 2, 2]).to_i32 }
      s1 = Array(Int32).new(channels) { |channel| le.decode(Int16, block[channels * 3 + channel * 2, 2]).to_i32 }
      s2 = Array(Int32).new(channels) { |channel| le.decode(Int16, block[channels * 5 + channel * 2, 2]).to_i32 }

      channels.times do |channel|
        dst[channel] = (s2[channel].to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
        dst[channels + channel] = (s1[channel].to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
      end

      frame = 2
      pos = hdr_size
      if channels == 1
        while pos < block.size
          byte = block[pos].to_i32
          {byte >> 4, byte & 0x0F}.each do |nib|
            signed_nib = nib >= 8 ? (nib - 16) : nib
            pred = ((s1[0] * MS_COEFF1[bpred[0]]) + (s2[0] * MS_COEFF2[bpred[0]])) // 256
            pred += signed_nib * delta[0]
            pred = pred.clamp(-32768, 32767)
            s2[0] = s1[0]
            s1[0] = pred
            delta[0] = Math.max(16, (MS_ADAPT_TABLE[nib] * delta[0]) // 256)
            dst[frame] = (pred.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32) if frame < dst.size
            frame += 1
          end
          pos += 1
        end
      else
        while pos < block.size
          byte = block[pos].to_i32
          { {0, byte >> 4}, {1, byte & 0x0F} }.each do |channel, nib|
            signed_nib = nib >= 8 ? (nib - 16) : nib
            pred = ((s1[channel] * MS_COEFF1[bpred[channel]]) + (s2[channel] * MS_COEFF2[bpred[channel]])) // 256
            pred += signed_nib * delta[channel]
            pred = pred.clamp(-32768, 32767)
            s2[channel] = s1[channel]
            s1[channel] = pred
            delta[channel] = Math.max(16, (MS_ADAPT_TABLE[nib] * delta[channel]) // 256)
            dst[frame * 2 + channel] = (pred.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32) if frame * 2 + channel < dst.size
          end
          frame += 1
          pos += 1
        end
      end
      frame
    end
  end
end
