require "open3"
require "prawn"

module PaperScan
  IMAGE_TYPES = %w[image/jpeg image/png].freeze
  PDF_TYPE = "application/pdf".freeze

  # The stored scan contains only pictures, so a PDF upload is rendered into them. A4 at 150 dpi.
  RENDERED_PAGE_SIDE = 1754
  RENDERED_PAGE_QUALITY = 85
  RENDER_MEMORY = 1.gigabyte
  RENDER_CPU_SECONDS = 60

  MAX_JPEG_PIXELS = 100_000_000
  # EXIF, XMP, IPTC and comments can reveal where and when a photo was taken.
  JPEG_METADATA_MARKERS = [ 0xE1, 0xED, 0xFE ].freeze
  JPEG_START_OF_SCAN = 0xDA
  JPEG_STANDALONE_MARKERS = [ 0x01, *0xD0..0xD8 ].freeze

  # pdf-reader inflates streams without limits, so pages are counted in a child process with memory and CPU limits.
  PAGE_COUNT_MEMORY = 512.megabytes
  PAGE_COUNT_CPU_SECONDS = 5
  PAGE_COUNT_SCRIPT = <<~'RUBY'.freeze
    require "stringio"
    require "pdf/reader"
    pdf = $stdin.binmode.read
    status = File.read("/proc/self/status") if File.readable?("/proc/self/status")
    if (size = status&.[](/^VmSize:\s+(\d+) kB/, 1))
      Process.setrlimit(:AS, size.to_i * 1024 + Integer(ARGV[0]))
    end
    print PDF::Reader.new(StringIO.new(pdf)).page_count
  RUBY

  MAX_PNG_PIXELS = 12_000_000
  PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b
  PNG_CHANNELS = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.freeze
  READ_SLICE = 64.kilobytes

  def self.combine(images)
    pdf = Prawn::Document.new(page_size: "A4", margin: 0, skip_page_creation: true)
    images.each do |bytes, content_type|
      bytes = without_jpeg_metadata(bytes) if content_type == "image/jpeg"
      pdf.start_new_page
      pdf.image StringIO.new(bytes), fit: [ pdf.bounds.width, pdf.bounds.height ], position: :center, vposition: :center
    end
    pdf.render
  end

  def self.page_count(pdf_bytes)
    output, status = Open3.capture2(
      {}, RbConfig.ruby, "--disable-gems", *pdf_reader_load_path, "-e", PAGE_COUNT_SCRIPT, PAGE_COUNT_MEMORY.to_s,
      stdin_data: pdf_bytes, binmode: true, err: File::NULL, unsetenv_others: true, rlimit_cpu: PAGE_COUNT_CPU_SECONDS
    )
    Integer(output, exception: false) if status.success?
  rescue SystemCallError, IOError
    nil
  end

  def self.render_pages(pdf_bytes, max_pages: nil)
    Dir.mktmpdir("paper-scan") do |dir|
      input = File.join(dir, "scan.pdf")
      File.binwrite(input, pdf_bytes)
      options = [ "-jpeg", "-jpegopt", "quality=#{RENDERED_PAGE_QUALITY}", "-scale-to", RENDERED_PAGE_SIDE.to_s ]
      options += [ "-l", max_pages.to_s ] if max_pages
      _output, status = Open3.capture2e(
        { "PATH" => ENV.fetch("PATH", "") }, "pdftoppm", *options, input, File.join(dir, "page"),
        unsetenv_others: true, rlimit_as: RENDER_MEMORY, rlimit_cpu: RENDER_CPU_SECONDS
      )
      next unless status.success?

      pictures = Dir.glob(File.join(dir, "page-*.jpg")).sort_by { |path| path[/-(\d+)\.jpg\z/, 1].to_i }
      pictures.map { |path| File.binread(path) }.presence
    end
  rescue SystemCallError => e
    Rails.error.report(e) # e.g. pdftoppm is not installed
    nil
  end

  def self.image_problem(io, content_type)
    problem = png_problem(io) if content_type == "image/png"
    return problem if problem

    image = (content_type == "image/png" ? Prawn::Images::PNG : Prawn::Images::JPG).new(io.read)
    :image_too_large if content_type == "image/jpeg" && image.width * image.height > MAX_JPEG_PIXELS
  rescue StandardError
    # Prawn::Errors::UnsupportedImageType, or whatever a damaged image makes Prawn raise.
    :unsupported_file
  ensure
    io.rewind
  end

  def self.without_jpeg_metadata(bytes)
    kept = bytes.byteslice(0, 2)
    position = 2
    while position + 4 <= bytes.bytesize && bytes.getbyte(position) == 0xFF
      marker = bytes.getbyte(position + 1)
      return kept << bytes.byteslice(position..) if marker == JPEG_START_OF_SCAN

      length = JPEG_STANDALONE_MARKERS.include?(marker) || marker == 0xFF ? 0 : bytes.byteslice(position + 2, 2).unpack1("n")
      segment = bytes.byteslice(position, 2 + length)
      kept << segment unless JPEG_METADATA_MARKERS.include?(marker)
      position += marker == 0xFF ? 1 : 2 + length
    end
    bytes
  end

  def self.png_problem(io)
    io.rewind
    return :unsupported_file unless io.read(8) == PNG_SIGNATURE
    return :unsupported_file unless io.read(8).to_s.unpack("Na4") == [ 13, "IHDR" ]

    header = io.read(13).to_s
    return :unsupported_file unless header.bytesize == 13

    width, height, bits, color_type = header.unpack("NNCC")
    channels = PNG_CHANNELS[color_type]
    return :unsupported_file unless width.positive? && height.positive? && bits.positive? && channels
    return :image_too_large if width * height > MAX_PNG_PIXELS

    declared = height * (1 + ((width * channels * bits) + 7) / 8)
    inflated = 0
    inflater = Zlib::Inflate.new
    read_slices(io, 4) # CRC

    loop do
      chunk_header = io.read(8).to_s
      break if chunk_header.bytesize < 8

      length, type = chunk_header.unpack("Na4")
      break if type == "IEND"
      return :unsupported_file if type == "IHDR"

      read_slices(io, length) do |slice|
        next unless type == "IDAT"

        inflater.inflate(slice) do |data|
          inflated += data.bytesize
          return :unsupported_file if inflated > declared
        end
      end
      read_slices(io, 4) # CRC
    end

    nil
  rescue Zlib::Error
    :unsupported_file
  ensure
    inflater&.close
    io.rewind
  end

  def self.read_slices(io, length)
    while length.positive?
      slice = io.read([ length, READ_SLICE ].min)
      break if slice.nil?

      length -= slice.bytesize
      yield slice if block_given?
    end
  end
  private_class_method :read_slices

  def self.pdf_reader_load_path
    @pdf_reader_load_path ||= begin
      specs = {}
      collect = lambda do |spec|
        next if spec.nil? || specs.key?(spec.name)

        specs[spec.name] = spec
        spec.runtime_dependencies.each { |dependency| collect.call(Gem.loaded_specs[dependency.name]) }
      end
      collect.call(Gem.loaded_specs.fetch("pdf-reader"))
      specs.values.flat_map(&:full_require_paths).flat_map { |path| [ "-I", path ] }
    end
  end
  private_class_method :pdf_reader_load_path
end
