class TenantExportPacker
  # Folder and file names in the export: safe on every filesystem, unique within their folder, diacritics kept.
  module Paths
    MAX_NAME_LENGTH = 100
    MAX_EXTENSION_LENGTH = 16
    FALLBACK_NAME = "súbor".freeze

    module_function

    # "<date> <bundle name, else the first document's file name> (<uuid8>)" for a bundle, with a folder
    # "<first document's file name> (<uuid8>)" per contract when the bundle has several; a standalone contract
    # gets a top folder of its own.
    def contract_folder(contract)
      bundle = contract.bundle
      return top_folder(contract.created_at, first_filename(contract), contract.uuid) unless bundle

      folder = top_folder(bundle.created_at, bundle.name.presence || first_filename(bundle.contracts.min_by(&:id)), bundle.uuid)
      return folder unless bundle.contracts.size > 1

      "#{folder}/#{safe_name(first_filename(contract))} (#{contract.uuid.first(8)})"
    end

    # One path segment: no separators, control characters or leading dots, at most MAX_NAME_LENGTH characters
    # with the extension kept.
    def safe_name(name)
      name = ActiveStorage::Filename.new(name.to_s).sanitized.gsub(/[[:cntrl:]]/, "-").sub(/\A[.\s]+/, "")
      name = FALLBACK_NAME if name.empty?
      return name if name.length <= MAX_NAME_LENGTH

      extension = File.extname(name)
      extension = "" if extension.length > MAX_EXTENSION_LENGTH
      name.delete_suffix(extension)[0, MAX_NAME_LENGTH - extension.length].rstrip + extension
    end

    # +name+, or "name (2).ext", "name (3).ext"… when +names+ (those taken in the folder) has it already; names
    # differing only in case clash too, as they do on Windows and macOS. Adds the returned name to +names+.
    def unique_in(names, name)
      extension = File.extname(name)
      candidate = name
      number = 1
      while names.include?(candidate.downcase)
        number += 1
        candidate = "#{name.delete_suffix(extension)} (#{number})#{extension}"
      end
      names << candidate.downcase
      candidate
    end

    def top_folder(created_at, name, uuid)
      "#{created_at.to_date.iso8601} #{safe_name(name)} (#{uuid.first(8)})"
    end

    def first_filename(contract)
      contract.documents.first&.filename
    end

    private_class_method :top_folder, :first_filename
  end
end
