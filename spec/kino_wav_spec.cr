require "spec"
require "json"
require "../src/kino-wav"

private class NonSeekableIO < IO
  def initialize(@inner : IO)
  end

  def read(slice : Bytes) : Int32
    @inner.read(slice)
  end

  def write(slice : Bytes) : Nil
    @inner.write(slice)
  end
end

private def wav_correlation(a : Slice(Float32), b : Slice(Float32)) : Float64
  n = Math.min(a.size, b.size)
  return 0.0 if n == 0
  dot = 0.0
  na = 0.0
  nb = 0.0
  n.times do |i|
    av = a[i].to_f64
    bv = b[i].to_f64
    dot += av * bv
    na += av * av
    nb += bv * bv
  end
  denom = Math.sqrt(na * nb)
  denom > 0.0 ? dot / denom : 0.0
end

describe Kino::WAV do
  it "round-trips PCM16, PCM24, Float32, A-law, and u-law mono & stereo over IO streams" do
    samples = Slice(Float32).new(960) do |i|
      ch = i % 2
      frame = i // 2
      freq = ch == 0 ? 440.0 : 660.0
      (Math.sin(2.0 * Math::PI * freq * frame / 48_000.0) * 0.75).to_f32
    end

    [
      {Kino::WAV::SampleFormat::PCM16, 1e-4_f32},
      {Kino::WAV::SampleFormat::PCM24, 1e-6_f32},
      {Kino::WAV::SampleFormat::Float32, 1e-7_f32},
      {Kino::WAV::SampleFormat::ALaw, 0.05_f32},
      {Kino::WAV::SampleFormat::ULaw, 0.05_f32},
    ].each do |fmt, tol|
      io = IO::Memory.new
      Kino::WAV.encode(io, samples, sample_rate: 48_000, channels: 2, format: fmt)
      io.rewind
      dec = Kino::WAV.decode(io)
      dec.sample_rate.should eq(48_000)
      dec.channels.should eq(2)
      dec.frames.should eq(480)
      samples.size.times do |i|
        (dec.samples[i] - samples[i]).abs.should be <= tol
      end
      wav_correlation(samples, dec.samples).should be > 0.995
    end
  end

  it "supports bounded streaming reads, non-seekable streams, and seeking on seekable IOs" do
    samples = Slice(Float32).new(20) { |i| ((i - 10) / 10.0).to_f32 }
    wav = Kino::WAV.encode(samples, sample_rate: 24_000, channels: 2, format: Kino::WAV::SampleFormat::Float32)

    # Seekable IO
    dec = Kino::WAV::Decoder.new(IO::Memory.new(wav, writeable: false))
    dec.total_frames.should eq(10)
    buf = Slice(Float32).new(6) # 3 stereo frames
    dec.read(buf).should eq(3)
    buf[0].should be_close(-1.0_f32, 1e-6_f32)
    dec.seek(5)
    dec.read(buf).should eq(3)
    buf[0].should be_close(0.0_f32, 1e-6_f32)
    dec.seek(0)
    dec.read(buf).should eq(3)
    buf[0].should be_close(-1.0_f32, 1e-6_f32)

    # Non-seekable IO stream
    stream_buf = IO::Memory.new
    non_seek_out = NonSeekableIO.new(stream_buf)
    enc = Kino::WAV::Encoder.new(non_seek_out, sample_rate: 24_000, channels: 2, format: Kino::WAV::SampleFormat::Float32)
    enc.write_interleaved(samples)
    enc.finish
    stream_buf.rewind
    stream_decoded = Kino::WAV.decode(NonSeekableIO.new(stream_buf))
    stream_decoded.frames.should eq(10)
    stream_decoded.samples[0].should be_close(-1.0_f32, 1e-6_f32)
  end

  it "decodes ffmpeg-generated IMA-ADPCM, MS-ADPCM, u-law, and A-law WAVs" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    sr = 22_050
    frames = 4410
    stereo = Slice(Float32).new(frames * 2) do |i|
      ch = i % 2
      f = i // 2
      freq = ch == 0 ? 440.0 : 554.37
      (Math.sin(2.0 * Math::PI * freq * f / sr) * 0.65).to_f32
    end

    src_tmp = File.tempfile("kino-wav-src", ".wav")
    begin
      File.open(src_tmp.path, "wb") { |io| Kino::WAV.encode(io, stereo, sample_rate: sr, channels: 2) }
      ["adpcm_ima_wav", "adpcm_ms", "pcm_mulaw", "pcm_alaw"].each do |codec|
        out_tmp = File.tempfile("kino-wav-#{codec}", ".wav")
        begin
          status = Process.run(ffmpeg, ["-y", "-v", "error", "-i", src_tmp.path, "-c:a", codec, out_tmp.path], output: Process::Redirect::Close, error: Process::Redirect::Close)
          status.success?.should be_true

          dec = File.open(out_tmp.path, "rb") { |io| Kino::WAV.decode(io) }
          dec.sample_rate.should eq(sr)
          dec.channels.should eq(2)
          dec.frames.should be >= (frames - 64)
          wav_correlation(stereo, dec.samples).should be > 0.98

          # Also test seeking inside ADPCM / G.711 streams
          File.open(out_tmp.path, "rb") do |io|
            d = Kino::WAV::Decoder.new(io)
            d.seek(1000_i64)
            chunk = Slice(Float32).new(512 * 2)
            read_frames = d.read(chunk)
            read_frames.should eq(512)
            wav_correlation(stereo[1000 * 2, 512 * 2], chunk).should be > 0.97
          end
        ensure
          out_tmp.delete
        end
      end
    ensure
      src_tmp.delete
    end
  end

  it "validates with ffprobe and rejects invalid/truncated streams" do
    samples = Slice(Float32).new(4800) { |i| (Math.sin(2.0 * Math::PI * 440.0 * (i // 2) / 48_000.0) * 0.5).to_f32 }
    tmp = File.tempfile("kino-wav-spec", ".wav")
    begin
      File.open(tmp.path, "wb") { |io| Kino::WAV.encode(io, samples, sample_rate: 48_000, channels: 2) }
      if ffprobe = Process.find_executable("ffprobe")
        stdout = IO::Memory.new
        status = Process.run(ffprobe, ["-v", "error", "-show_streams", "-of", "json", tmp.path], output: stdout, error: Process::Redirect::Close)
        status.success?.should be_true
        s = JSON.parse(stdout.to_s)["streams"][0]
        s["codec_name"].as_s.should eq("pcm_s16le")
        s["sample_rate"].as_s.should eq("48000")
        s["channels"].as_i.should eq(2)
      end
    ensure
      tmp.delete
    end

    expect_raises(Kino::WAV::Error) { Kino::WAV.decode(Bytes[1, 2, 3]) }
    expect_raises(Kino::WAV::Error) { Kino::WAV.decode(Kino::WAV.encode(samples), max_frames: 10) }
  end
end
