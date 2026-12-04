require "test_helper"

class PaperScanTest < ActiveSupport::TestCase
  test "photos are combined into one PDF page each, in order" do
    pdf = PaperScan.combine([ [ file_fixture("paper-page.jpg").binread, "image/jpeg" ], [ file_fixture("paper-page.png").binread, "image/png" ] ])
    assert pdf.start_with?("%PDF")
    assert_equal 2, PaperScan.page_count(pdf)
  end

  test "the page count of something that is not a readable PDF is unknown" do
    assert_nil PaperScan.page_count("%PDF-1.4 zmluva.pdf")
  end

  test "the pages of a PDF whose data inflates beyond the memory limit are not counted, and quickly" do
    pdf = inflating_pdf(768.megabytes)

    count = :not_counted
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Timeout.timeout(60) { count = PaperScan.page_count(pdf) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_nil count
    assert_operator elapsed, :<, 15
  end

  test "photos lose their metadata, such as where they were taken, in the scan" do
    jpeg = file_fixture("paper-page.jpg").binread
    exif = "Exif\x00\x00MM\x00*GPSLatitude 48.1486".b
    with_exif = jpeg.byteslice(0, 2) + "\xFF\xE1".b + [ exif.bytesize + 2 ].pack("n") + exif + jpeg.byteslice(2..)

    pdf = PaperScan.combine([ [ with_exif, "image/jpeg" ] ])

    assert_not_includes pdf, "GPSLatitude"
    assert_includes pdf, jpeg.byteslice(-1000..), "the picture itself is embedded unchanged"
    assert_equal 1, PaperScan.page_count(pdf)
  end

  test "the pages of a PDF are rendered as JPEG pictures of an A4 page at 150 dpi, whatever size the PDF declares" do
    pdf = Prawn::Document.new(page_size: "A4") { |document| document.text "Strana 1"; document.start_new_page(size: [ 14_400, 14_400 ]); document.text "Strana 2" }.render

    pages = PaperScan.render_pages(pdf)

    sizes = pages.map { |page| Prawn::Images::JPG.new(page).then { |jpeg| [ jpeg.width, jpeg.height ] } }
    assert_equal 2, sizes.size
    assert_equal 1754, sizes.first.last
    assert_in_delta 1240, sizes.first.first, 1, "A4 keeps its proportions"
    assert_equal [ 1754, 1754 ], sizes.last
  end

  test "a PDF is not rendered without pdftoppm, and the problem is reported" do
    path = ENV["PATH"]
    ENV["PATH"] = "/nonexistent"
    assert_error_reported(Errno::ENOENT) { assert_nil PaperScan.render_pages(Prawn::Document.new.render) }
  ensure
    ENV["PATH"] = path
  end

  private

  # A PDF whose object stream, holding the catalog and the page tree, inflates to +size+ bytes.
  def inflating_pdf(size)
    offsets = "1 0 2 50 "
    deflater = Zlib::Deflate.new(Zlib::BEST_COMPRESSION, Zlib::MAX_WBITS, 9, Zlib::RLE)
    data = deflater.deflate(offsets + "<< /Type /Catalog /Pages 2 0 R >> << /Type /Pages /Kids [] /Count 1 >>")
    chunk = " " * 8.megabytes
    (size / chunk.bytesize).times { data << deflater.deflate(chunk) }
    data << deflater.finish

    pdf = +"%PDF-1.5\n"
    stream_offset = pdf.bytesize
    pdf << "3 0 obj\n<< /Type /ObjStm /N 2 /First #{offsets.bytesize} /Length #{data.bytesize} /Filter /FlateDecode >>\nstream\n" << data << "\nendstream\nendobj\n"
    xref_offset = pdf.bytesize
    rows = [ [ 0, 0, 255 ], [ 2, 3, 0 ], [ 2, 3, 1 ], [ 1, stream_offset, 0 ], [ 1, xref_offset, 0 ] ]
    xref = rows.map { |type, field, index| [ type, field, index ].pack("CNn") }.join
    pdf << "4 0 obj\n<< /Type /XRef /Size 5 /W [1 4 2] /Root 1 0 R /Length #{xref.bytesize} >>\nstream\n" << xref << "\nendstream\nendobj\nstartxref\n#{xref_offset}\n%%EOF\n"
  end
end
