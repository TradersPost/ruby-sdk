# frozen_string_literal: true

require 'bigdecimal'

module TradersPost
  # Decimal amounts go in as a String, a BigDecimal or an Integer and are sent as the exact plain decimal string (`BigDecimal('0.3')` is
  # `"0.3"`, never `3.0e-1`); a Float is refused, because it has already lost digits. The answers keep decimals as Strings. Not part of
  # the public API.
  module Decimals
    module_function

    # A copy of a request body with every String member that was given a BigDecimal or an Integer as the decimal string.
    def normalize(body)
      case body
      when ApiModelBase then normalize_model(body)
      when Array then body.map { |item| normalize(item) }
      else body
      end
    end

    def normalize_model(model)
      return model unless model.class.respond_to?(:acceptable_openapi_types)

      copy = model.dup
      model.class.acceptable_openapi_types.each do |name, type|
        value = model.public_send(name)
        converted = if type.to_s == 'String' then text(name, value)
                    else normalize(value)
                    end
        copy.public_send(:"#{name}=", converted) unless converted.equal?(value)
      end
      copy
    end

    def text(name, value)
      case value
      when BigDecimal then plain(name, value)
      when Integer then value.to_s
      when Float then raise InvalidArgumentError, "#{name}: a Float loses digits; pass a String or a BigDecimal (BigDecimal('#{value}'))"
      else value
      end
    end

    def plain(name, value)
      raise InvalidArgumentError, "#{name}: #{value} is not a decimal number" unless value.finite?
      return '0' if value.zero?

      value.to_s('F').sub(/\.0\z/, '')
    end
  end
end
