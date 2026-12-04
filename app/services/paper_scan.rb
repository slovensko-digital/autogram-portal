require "open3"
require "prawn"

# Builds a PDF from photos of signed paper pages and counts PDF pages.
module PaperScan
  IMAGE_TYPES = %w[image/jpeg image/png].freeze
  PDF_TYPE = "application/pdf".freeze

  # An uploaded PDF reaches the organization only as pictures of its pages, so nothing else of it
  # (scripts, forms, attachments, links, fonts) does. pdftoppm (poppler-utils) renders it in a child
  # process without the server's environment, with memory and CPU limits, and with the longest side
  # of every page at RENDERED_PAGE_SIDE pixels, whatever size the PDF declares: A4 at 150 dpi.
  RENDERED_PAGE_SIDE = 1754
  RENDERED_PAGE_QUALITY = 85
  RENDER_MEMORY = 1.gigabyte
  RENDER_CPU_SECONDS = 60

  # A JPEG is embedded as it is, so its pixels are never decoded here, but the reviewer's PDF viewer
  # decodes them, and a few kilobytes can declare gigapixels.
  MAX_JPEG_PIXELS = 100_000_000
  # Segments of a JPEG that describe the photo rather than draw it: EXIF and XMP (APP1, with where and
  # when it was taken), IPTC (APP13) and comments.
  JPEG_METADATA_MARKERS = [ 0xE1, 0xED, 0xFE ].freeze
  JPEG_START_OF_SCAN = 0xDA
  JPEG_STANDALONE_MARKERS = [ 0x01, *0xD0..0xD8 ].freeze

  # The PDF reader inflates compressed streams whole and has no limits of its own, so counting the
  # pages of a small crafted PDF can take gigabytes and minutes. It runs in a child process without
  # the server's environment, with this much memory above what it needs to start (Linux) and this
  # much CPU time.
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

  # Prawn embeds a JPEG as it is but inflates the whole image data of a PNG into memory, so a small
  # PNG can take gigabytes on submit. Photos from the browser arrive downsized as JPEG; a PNG page
  # needs no more than this.
  MAX_PNG_PIXELS = 12_000_000
  PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b
  PNG_CHANNELS = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.freeze
  READ_SLICE = 64.kilobytes

  # images: Array of [bytes, content_type]; one A4 page per image, fit and centered.
  def self.combine(images)
    pdf = Prawn::Document.new(page_size: "A4", margin: 0, skip_page_creation: true)
    images.each do |bytes, content_type|
      bytes = without_jpeg_metadata(bytes) if content_type == "image/jpeg"
      pdf.start_new_page
      pdf.image StringIO.new(bytes), fit: [ pdf.bounds.width, pdf.bounds.height ], position: :center, vposition: :center
    end
    pdf.render
  end

  # nil when the PDF cannot be read, also when the reader runs out of memory or time.
  def self.page_count(pdf_bytes)
    output, status = Open3.capture2(
      {}, RbConfig.ruby, "--disable-gems", *pdf_reader_load_path, "-e", PAGE_COUNT_SCRIPT, PAGE_COUNT_MEMORY.to_s,
      stdin_data: pdf_bytes, binmode: true, err: File::NULL, unsetenv_others: true, rlimit_cpu: PAGE_COUNT_CPU_SECONDS
    )
    Integer(output, exception: false) if status.success?
  rescue SystemCallError, IOError
    nil
  end

  # JPEG pictures of the pages of the PDF, in order; nil when it cannot be rendered.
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

  # Why a photo cannot be a page, as a PaperSignature::InvalidUpload reason, or nil. It is read by the
  # parser that embeds it on submit, so a damaged photo is refused while the signer is uploading it.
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

  # The JPEG without its metadata segments; the picture data stays byte for byte. A JPEG whose
  # segments cannot be followed is returned as it is, for Prawn to refuse.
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

  # Why Prawn must not read the PNG in +io+, as a PaperSignature::InvalidUpload reason, or nil.
  # Prawn takes the size from any IHDR chunk and inflates all IDAT data at once, so the header must
  # be the first and only one, within MAX_PNG_PIXELS, and the data must not inflate to more than the
  # header declares. The data is inflated here in slices and thrown away, so a compressed bomb is
  # stopped early. A file damaged in other ways is left to Prawn, which refuses it on submit.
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

  # Reads +length+ bytes in slices, so a chunk that claims gigabytes costs no memory. Uploaded files
  # cannot seek.
  def self.read_slices(io, length)
    while length.positive?
      slice = io.read([ length, READ_SLICE ].min)
      break if slice.nil?

      length -= slice.bytesize
      yield slice if block_given?
    end
  end
  private_class_method :read_slices

  # -I options for pdf-reader and the gems it needs, so the child process loads them without RubyGems.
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
