# Reduces a report built by the rollbar gem to technical data about the error and the id of the request
# (config/initializers/rollbar.rb). Only the fields listed here are kept, so fields a newer gem adds are dropped
# too. The messages of errors can hold data of people and are replaced; the request id finds the full error in
# our logs.
module RollbarReport
  FILTERED_MESSAGE = "[filtered] full message in the logs".freeze

  DATA_FIELDS = %i[environment level timestamp uuid language framework context].freeze
  SECTION_FIELDS = {
    notifier: %i[name version],
    server: %i[host root pid branch code_version],
    request: %i[method request_id]
  }.freeze
  FRAME_FIELDS = %i[filename lineno colno method].freeze
  EXTRA_FIELDS = %i[job action].freeze
  ATTRIBUTE_KEYS = %w[is_uncaught].freeze

  # The gem only logs a transform that raises and then sends the report unchanged, so this never raises: a report
  # it cannot read is reduced to a bare message.
  def self.minimize!(payload)
    payload["data"] = reduce_data(payload["data"])
    payload
  rescue StandardError
    payload["data"] = message_only
    payload
  end

  class << self
    private

    def reduce_data(data)
      return message_only unless data.is_a?(Hash)

      reduced = pick(data, DATA_FIELDS)
      SECTION_FIELDS.each do |key, fields|
        section = value(data, key)
        reduced[key] = pick(section, fields) if section.is_a?(Hash)
      end
      attributes = reduce_attributes(value(data, :attributes))
      reduced[:attributes] = attributes if attributes.present?
      body = reduce_body(value(data, :body))
      reduced[:body] = body if body
      reduced
    end

    def reduce_body(body)
      return unless body.is_a?(Hash)

      chain = value(body, :trace_chain)
      if chain.is_a?(Array)
        { trace_chain: chain.filter_map { reduce_trace(it) } }
      elsif (trace = reduce_trace(value(body, :trace)))
        { trace: trace }
      elsif key?(body, :message)
        message_only[:body]
      end
    end

    def reduce_trace(trace)
      return unless trace.is_a?(Hash)

      frames = value(trace, :frames)
      reduced = { frames: frames.is_a?(Array) ? frames.filter_map { pick(it, FRAME_FIELDS) if it.is_a?(Hash) } : [] }
      exception = value(trace, :exception)
      reduced[:exception] = pick(exception, %i[class]).merge(message: FILTERED_MESSAGE) if exception.is_a?(Hash)
      extra = value(trace, :extra)
      extra = pick(extra, EXTRA_FIELDS) if extra.is_a?(Hash)
      reduced[:extra] = extra if extra.is_a?(Hash) && extra.present?
      reduced
    end

    def reduce_attributes(attributes)
      return unless attributes.is_a?(Array)

      attributes.filter_map do |attribute|
        next unless attribute.is_a?(Hash) && ATTRIBUTE_KEYS.include?(value(attribute, :key))

        pick(attribute, %i[key value])
      end
    end

    # Keeps the listed fields that hold a plain value, with symbol keys.
    def pick(hash, fields)
      fields.each_with_object({}) do |field, picked|
        field_value = value(hash, field)
        picked[field] = field_value if field_value.is_a?(String) || field_value.is_a?(Numeric) || field_value == true || field_value == false
      end
    end

    def value(hash, key) = hash.key?(key) ? hash[key] : hash[key.to_s]

    def key?(hash, key) = hash.key?(key) || hash.key?(key.to_s)

    def message_only = { body: { message: { body: FILTERED_MESSAGE } } }
  end
end
