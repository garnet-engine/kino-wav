module Kino::WAV
  # Pure-Crystal streaming RIFF/WAVE decoder operating on any Crystal `IO`.
  # Supports PCM8, PCM16, PCM24, PCM32, IEEE Float32, and WAVE_FORMAT_EXTENSIBLE.
  # Sequential reads work on both seekable and non-seekable streams (pipes/sockets);
  # `#seek` works whenever the backing `IO` supports seeking.
  class Decoder
    FORMAT_PCM        = 0x0001_u16
    FORMAT_MS_ADPCM   = 0x0002_u16
    FORMAT_IEEE_FLOAT = 0x0003_u16
    FORMAT_ALAW       = 0x0006_u16
    FORMAT_ULAW       = 0x0007_u16
    FORMAT_IMA_ADPCM  = 0x0011_u16
    FORMAT_EXTENSIBLE = 0xFFFE_u16

    getter sample_rate : Int32
    getter channels : Int32
    getter bits_per_sample : Int32
    # Total PCM frames declared by the `data` chunk, or `nil` for unbounded streams.
    getter total_frames : Int64?
    getter current_frame : Int64 = 0_i64

    @io : IO
    @audio_format : UInt16 = 0_u16
    @block_align : Int32 = 0
    @samples_per_block : Int32 = 1
    @data_offset : Int64? = nil
    @raw_buf : Bytes = Bytes.empty
    @block_pcm : Slice(Float32) = Slice(Float32).empty
    @block_frames : Int32 = 0
    @block_cursor : Int32 = 0

    def initialize(@io : IO)
      @sample_rate = 0
      @channels = 0
      @bits_per_sample = 0
      @total_frames = nil
      parse_headers!
    end

    # Seeks to zero-based PCM frame *frame* (requires a seekable `IO`).
    def seek(frame : Int64) : Nil
      raise ArgumentError.new("WAV seek frame must be non-negative") if frame < 0
      offset = @data_offset || raise Error.new("Cannot seek non-seekable WAV stream")
      clamped = if tf = @total_frames
                  frame > tf ? tf : frame
                else
                  frame
                end
      if adpcm?
        blk = clamped // @samples_per_block
        rem = (clamped % @samples_per_block).to_i
        @io.pos = offset + blk * @block_align
        @block_frames = 0
        @block_cursor = 0
        @current_frame = blk * @samples_per_block
        if rem > 0 && decode_next_adpcm_block!
          @block_cursor = Math.min(rem, @block_frames)
          @current_frame += @block_cursor
        end
      else
        @io.pos = offset + clamped * @block_align
        @current_frame = clamped
      end
    end

    # Decodes up to `buffer.size // channels` interleaved `Float32` PCM frames
    # into *buffer* (values in `[-1.0, 1.0]`). Returns frames read (`0` at EOF).
    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      return read_adpcm(buffer) if adpcm?
      requested = (buffer.size // @channels).to_i64
      to_read = if tf = @total_frames
                  remaining = tf - @current_frame
                  requested < remaining ? requested : remaining
                else
                  requested
                end
      return 0 if to_read <= 0

      byte_len = (to_read * @block_align).to_i
      @raw_buf = Bytes.new(byte_len) if @raw_buf.size < byte_len
      slice = @raw_buf[0, byte_len]
      actual = read_up_to(slice)
      frames_read = actual // @block_align
      return 0 if frames_read <= 0

      decode_samples(slice[0, frames_read * @block_align], buffer, frames_read)
      @current_frame += frames_read
      frames_read
    end

    private def adpcm? : Bool
      @audio_format == FORMAT_IMA_ADPCM || @audio_format == FORMAT_MS_ADPCM
    end

    private def read_adpcm(buffer : Slice(Float32)) : Int32
      requested = buffer.size // @channels
      written = 0
      while written < requested
        if @block_cursor >= @block_frames
          break unless decode_next_adpcm_block!
        end
        avail = @block_frames - @block_cursor
        take = Math.min(avail, requested - written)
        n = take * @channels
        buffer[written * @channels, n].copy_from(@block_pcm[@block_cursor * @channels, n])
        @block_cursor += take
        @current_frame += take
        written += take
      end
      written
    end

    private def decode_next_adpcm_block! : Bool
      @raw_buf = Bytes.new(@block_align) if @raw_buf.size < @block_align
      slice = @raw_buf[0, @block_align]
      actual = read_up_to(slice)
      return false if actual < @channels * 4
      need = Math.max(@samples_per_block, @block_align * 2) * @channels
      @block_pcm = Slice(Float32).new(need) if @block_pcm.size < need
      @block_frames = if @audio_format == FORMAT_IMA_ADPCM
                        Codecs.decode_ima_block(slice[0, actual], @channels, @block_pcm)
                      else
                        Codecs.decode_ms_adpcm_block(slice[0, actual], @channels, @block_pcm)
                      end
      @block_cursor = 0
      @block_frames > 0
    end

    private def parse_headers! : Nil
      header = Bytes.new(12)
      raise Error.new("Truncated WAV RIFF header") unless read_exact(header)
      unless String.new(header[0, 4]) == "RIFF" && String.new(header[8, 4]) == "WAVE"
        raise Error.new("Not a RIFF/WAVE stream")
      end

      found_fmt = false
      found_data = false
      data_size = 0_i64
      chunk_hdr = Bytes.new(8)

      while read_exact(chunk_hdr)
        chunk_id = String.new(chunk_hdr[0, 4])
        chunk_size = IO::ByteFormat::LittleEndian.decode(UInt32, chunk_hdr[4, 4]).to_i64

        case chunk_id
        when "fmt "
          parse_fmt_chunk!(chunk_size)
          found_fmt = true
        when "data"
          data_size = chunk_size
          @data_offset = current_io_pos
          found_data = true
          break
        else
          # Skip ancillary chunks sequentially so non-seekable IOs work seamlessly
          skip_bytes(chunk_size + (chunk_size.odd? ? 1_i64 : 0_i64))
        end
      end

      raise Error.new("Missing WAV fmt chunk") unless found_fmt
      raise Error.new("Missing WAV data chunk") unless found_data
      @total_frames = compute_total_frames(data_size)
    end

    private def current_io_pos : Int64?
      @io.pos.to_i64
    rescue IO::Error
      nil
    end

    private def parse_fmt_chunk!(chunk_size : Int64) : Nil
      le = IO::ByteFormat::LittleEndian
      raise Error.new("Invalid WAV fmt chunk size: #{chunk_size}") if chunk_size < 16 || chunk_size > 1_048_576
      fmt_bytes = Bytes.new(chunk_size.to_i)
      raise Error.new("Truncated WAV fmt chunk") unless read_exact(fmt_bytes)

      tag = le.decode(UInt16, fmt_bytes[0, 2])
      @channels = le.decode(UInt16, fmt_bytes[2, 2]).to_i
      @sample_rate = le.decode(UInt32, fmt_bytes[4, 4]).to_i
      @block_align = le.decode(UInt16, fmt_bytes[12, 2]).to_i
      @bits_per_sample = le.decode(UInt16, fmt_bytes[14, 2]).to_i

      if tag == FORMAT_EXTENSIBLE
        raise Error.new("Truncated WAVE_FORMAT_EXTENSIBLE chunk") if chunk_size < 40
        tag = le.decode(UInt16, fmt_bytes[24, 2])
      end
      @audio_format = tag
      @samples_per_block = le.decode(UInt16, fmt_bytes[18, 2]).to_i if adpcm? && chunk_size >= 20
      validate_format!
      assign_default_samples_per_block!
      skip_bytes(1_i64) if chunk_size.odd?
    end

    private def assign_default_samples_per_block! : Nil
      return unless @samples_per_block <= 1
      if @audio_format == FORMAT_IMA_ADPCM
        @samples_per_block = 1 + ((@block_align - 4 * @channels) * 2) // @channels
      elsif @audio_format == FORMAT_MS_ADPCM
        @samples_per_block = 2 + ((@block_align - 7 * @channels) * 2) // @channels
      end
    end

    private def compute_total_frames(data_size : Int64) : Int64?
      return if data_size == 0xFFFFFFFF_i64
      effective_bytes = if offset = @data_offset
                          # Clamp declared size to actual seekable stream length so truncated files never overrun
                          @io.seek(0, IO::Seek::End)
                          available = Math.max(0_i64, @io.pos.to_i64 - offset)
                          @io.pos = offset
                          Math.min(data_size, available)
                        else
                          data_size
                        end
      adpcm? ? (effective_bytes // @block_align) * @samples_per_block : effective_bytes // @block_align
    end

    private def validate_format! : Nil
      raise Error.new("Unsupported WAV channel count: #{@channels}") unless (1..16).includes?(@channels)
      raise Error.new("Invalid WAV sample rate: #{@sample_rate}") unless @sample_rate > 0
      case @audio_format
      when FORMAT_PCM               then validate_pcm!
      when FORMAT_IEEE_FLOAT        then validate_float!
      when FORMAT_ALAW, FORMAT_ULAW then validate_g711!
      when FORMAT_IMA_ADPCM         then validate_adpcm!(4, "IMA-ADPCM")
      when FORMAT_MS_ADPCM          then validate_adpcm!(7, "MS-ADPCM")
      else
        raise Error.new("Unsupported WAV audio format tag: 0x#{@audio_format.to_s(16)}")
      end
    end

    private def validate_pcm! : Nil
      unless {8, 16, 24, 32}.includes?(@bits_per_sample)
        raise Error.new("Unsupported WAV PCM bit depth: #{@bits_per_sample}")
      end
      expected_align = @channels * (@bits_per_sample // 8)
      raise Error.new("Invalid WAV block_align #{@block_align} (expected >= #{expected_align})") if @block_align < expected_align
    end

    private def validate_float! : Nil
      raise Error.new("Unsupported WAV IEEE float bit depth: #{@bits_per_sample}") unless @bits_per_sample == 32
      expected_align = @channels * 4
      raise Error.new("Invalid WAV block_align #{@block_align} (expected >= #{expected_align})") if @block_align < expected_align
    end

    private def validate_g711! : Nil
      raise Error.new("Unsupported G.711 bit depth: #{@bits_per_sample}") unless @bits_per_sample == 8
      raise Error.new("Invalid WAV block_align #{@block_align}") if @block_align < @channels
    end

    private def validate_adpcm!(min_bytes_per_channel : Int32, name : String) : Nil
      raise Error.new("#{name} supports 1-2 channels, got #{@channels}") unless {1, 2}.includes?(@channels)
      raise Error.new("Invalid #{name} block_align #{@block_align}") if @block_align < @channels * min_bytes_per_channel
    end

    private def decode_samples(src : Bytes, dst : Slice(Float32), frames : Int32) : Nil
      le = IO::ByteFormat::LittleEndian
      bytes_per_sample = @bits_per_sample // 8
      out_idx = 0

      frames.times do |frame_idx|
        frame_off = frame_idx * @block_align
        @channels.times do |channel|
          off = frame_off + channel * bytes_per_sample
          sample = case @audio_format
                   when FORMAT_IEEE_FLOAT
                     val = le.decode(Float32, src[off, 4])
                     val.finite? ? val.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
                   when FORMAT_ALAW
                     ::Kino::PCM::G711.decode_alaw(src[off])
                   when FORMAT_ULAW
                     ::Kino::PCM::G711.decode_ulaw(src[off])
                   else
                     case @bits_per_sample
                     when 8
                       (src[off].to_i32 - 128) / 128.0_f32
                     when 16
                       le.decode(Int16, src[off, 2]).to_f32 / 32768.0_f32
                     when 24
                       raw = src[off].to_i32 | (src[off + 1].to_i32 << 8) | (src[off + 2].to_i32 << 16)
                       raw -= 16_777_216 if (raw & 0x800000) != 0
                       raw.to_f32 / 8_388_608.0_f32
                     when 32
                       (le.decode(Int32, src[off, 4]).to_f64 / 2_147_483_648.0).to_f32
                     else
                       0.0_f32
                     end
                   end
          dst[out_idx] = sample.clamp(-1.0_f32, 1.0_f32)
          out_idx += 1
        end
      end
    end

    private def skip_bytes(count : Int64) : Nil
      return if count <= 0
      begin
        @io.seek(count, IO::Seek::Current)
        return
      rescue IO::Error
      end
      remaining = count
      scratch = Bytes.new(4096)
      while remaining > 0
        want = remaining < scratch.size ? remaining.to_i : scratch.size
        n = @io.read(scratch[0, want])
        raise Error.new("Unexpected EOF while skipping WAV chunk") if n == 0
        remaining -= n
      end
    end

    private def read_exact(buf : Bytes) : Bool
      read_up_to(buf) == buf.size
    end

    private def read_up_to(buf : Bytes) : Int32
      total = 0
      while total < buf.size
        n = @io.read(buf[total, buf.size - total])
        break if n == 0
        total += n
      end
      total
    end
  end

  # Decodes an entire WAV `IO` stream into interleaved `Float32` PCM.
  def self.decode(io : IO, *, max_frames : Int32? = nil) : Decoded
    dec = Decoder.new(io)
    if (limit = max_frames) && (tf = dec.total_frames)
      raise Error.new("WAV exceeds max_frames limit (#{tf} > #{limit})") if tf > limit
    end
    samples = [] of Float32
    chunk = Slice(Float32).new(4096 * dec.channels)
    total_frames = 0_i64
    while (frames = dec.read(chunk)) > 0
      total_frames += frames
      if (limit = max_frames) && total_frames > limit
        raise Error.new("WAV exceeds max_frames limit (#{total_frames} > #{limit})")
      end
      samples.concat(chunk[0, frames * dec.channels])
    end
    slice = Slice(Float32).new(samples.size)
    slice.copy_from(samples.to_unsafe, samples.size) unless samples.empty?
    Decoded.new(slice, dec.sample_rate, dec.channels, dec.bits_per_sample)
  end

  # Convenience overload decoding from an in-memory `Bytes` slice.
  def self.decode(bytes : Bytes, *, max_frames : Int32? = nil) : Decoded
    decode(IO::Memory.new(bytes, writeable: false), max_frames: max_frames)
  end
end
