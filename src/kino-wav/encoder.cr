module Kino::WAV
  # Pure-Crystal streaming RIFF/WAVE encoder operating on any Crystal `IO`.
  # Supports PCM16, PCM24, and IEEE Float32. When *io* is seekable, `#finish`
  # backpatches the exact RIFF and `data` chunk sizes; for non-seekable streams,
  # pass `total_frames:` or leave it nil to emit streaming `0xFFFFFFFF` sizes.
  class Encoder
    getter sample_rate : Int32
    getter channels : Int32
    getter format : SampleFormat
    getter frames_written : Int64 = 0_i64
    getter? finished : Bool = false

    @io : IO
    @start_pos : Int64? = nil
    @data_bytes : Int64 = 0_i64

    def initialize(@io : IO, *, @sample_rate : Int32 = 48_000, @channels : Int32 = 2,
                   @format : SampleFormat = SampleFormat::PCM16, total_frames : Int64? = nil)
      raise ArgumentError.new("WAV sample rate must be positive") unless @sample_rate > 0
      raise ArgumentError.new("WAV channels must be in 1..8, got #{@channels}") unless (1..8).includes?(@channels)
      write_header(total_frames)
    end

    # Writes interleaved `Float32` PCM samples in `[-1.0, 1.0]`.
    def write_interleaved(samples : Slice(Float32)) : Nil
      raise Error.new("WAV encoder is already finished") if @finished
      raise ArgumentError.new("Interleaved sample count must be a multiple of channels (#{@channels})") unless samples.size % @channels == 0
      return if samples.empty?

      le = IO::ByteFormat::LittleEndian
      case @format
      in .pcm16?
        buf = Bytes.new(samples.size * 2)
        samples.each_with_index do |sample, i|
          clamped = sample.finite? ? sample.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
          scaled = (clamped * 32767.0_f32).round.to_i32.clamp(-32768, 32767).to_i16
          le.encode(scaled, buf[i * 2, 2])
        end
        @io.write(buf)
        @data_bytes += buf.size
      in .pcm24?
        buf = Bytes.new(samples.size * 3)
        samples.each_with_index do |sample, i|
          clamped = sample.finite? ? sample.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
          v = (clamped * 8_388_607.0_f32).round.to_i32.clamp(-8_388_608, 8_388_607)
          off = i * 3
          buf[off] = (v & 0xFF).to_u8
          buf[off + 1] = ((v >> 8) & 0xFF).to_u8
          buf[off + 2] = ((v >> 16) & 0xFF).to_u8
        end
        @io.write(buf)
        @data_bytes += buf.size
      in .float32?
        buf = Bytes.new(samples.size * 4)
        samples.each_with_index do |sample, i|
          clamped = sample.finite? ? sample.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
          le.encode(clamped, buf[i * 4, 4])
        end
        @io.write(buf)
        @data_bytes += buf.size
      in .a_law?
        buf = Bytes.new(samples.size) { |i| ::Kino::PCM::G711.encode_alaw(samples[i].finite? ? samples[i] : 0.0_f32) }
        @io.write(buf)
        @data_bytes += buf.size
      in .u_law?
        buf = Bytes.new(samples.size) { |i| ::Kino::PCM::G711.encode_ulaw(samples[i].finite? ? samples[i] : 0.0_f32) }
        @io.write(buf)
        @data_bytes += buf.size
      end

      @frames_written += samples.size // @channels
    end

    # Backpatches RIFF & `data` chunk sizes if *io* is seekable, then flushes.
    def finish : Nil
      return if @finished
      if @data_bytes > UInt32::MAX - 36
        raise Error.new("WAV data size exceeds 4 GiB RIFF limit")
      end
      @io.write_byte(0_u8) if @data_bytes.odd?
      if start = @start_pos
        le = IO::ByteFormat::LittleEndian
        end_pos = @io.pos
        @io.pos = start + 4
        @io.write_bytes((36_i64 + @data_bytes).to_u32, le)
        @io.pos = start + 40
        @io.write_bytes(@data_bytes.to_u32, le)
        @io.pos = end_pos
      end
      @io.flush
      @finished = true
    end

    private def write_header(total_frames : Int64?) : Nil
      @start_pos = begin
        @io.pos.to_i64
      rescue IO::Error
        nil
      end
      le = IO::ByteFormat::LittleEndian
      block_align = (@channels * @format.bytes_per_sample).to_u16
      byte_rate = (@sample_rate * block_align.to_i).to_u32

      data_size = if tf = total_frames
                    (tf * block_align.to_i).to_u32
                  elsif @start_pos
                    0_u32
                  else
                    0xFFFFFFFF_u32
                  end
      riff_size = data_size == 0xFFFFFFFF_u32 ? 0xFFFFFFFF_u32 : (36_u32 + data_size)

      @io << "RIFF"
      @io.write_bytes(riff_size, le)
      @io << "WAVEfmt "
      @io.write_bytes(16_u32, le)
      @io.write_bytes(@format.wav_format_tag, le)
      @io.write_bytes(@channels.to_u16, le)
      @io.write_bytes(@sample_rate.to_u32, le)
      @io.write_bytes(byte_rate, le)
      @io.write_bytes(block_align, le)
      @io.write_bytes(@format.bits_per_sample, le)
      @io << "data"
      @io.write_bytes(data_size, le)
    end
  end

  # Encodes interleaved `Float32` PCM samples into *io*.
  def self.encode(io : IO, samples : Slice(Float32), *, sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  format : SampleFormat = SampleFormat::PCM16) : Nil
    enc = Encoder.new(io, sample_rate: sample_rate, channels: channels, format: format,
      total_frames: (samples.size // channels).to_i64)
    enc.write_interleaved(samples)
    enc.finish
  end

  # Encodes interleaved `Float32` PCM samples to a `Bytes` buffer.
  def self.encode(samples : Slice(Float32), *, sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  format : SampleFormat = SampleFormat::PCM16) : Bytes
    io = IO::Memory.new(44 + samples.size * format.bytes_per_sample)
    encode(io, samples, sample_rate: sample_rate, channels: channels, format: format)
    io.to_slice
  end
end
