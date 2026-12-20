# frozen_string_literal: true

# Streams quotes and orders until you press Ctrl-C. Needs: gem install websocket-driver
# Run: TRADERSPOST_TOKEN=tp_pat_... ruby examples/stream.rb
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))
stream = client.stream(market: %w[AAPL MSFT], trading: true)

trap('INT') { Thread.new { stream.stop } }

begin
  stream.each do |event|
    case event
    when TradersPost::Stream::Quote
      puts "#{event.symbol} bid #{event.bid} ask #{event.ask}"
    when TradersPost::Stream::OrderUpdate
      puts "order #{event.order&.id} #{event.event}"
    when TradersPost::Stream::Notice
      warn "#{event.endpoint}: #{event.message}"
    end
  end
rescue TradersPost::StreamClosedError => e
  abort "stream closed for good (#{e.close_code}): #{e.message}"
end
