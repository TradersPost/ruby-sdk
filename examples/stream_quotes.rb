# frozen_string_literal: true

# Streams quotes until you press Ctrl-C. Needs: gem install websocket-driver
# Run: TRADERSPOST_TOKEN=tp_pat_... ruby examples/stream_quotes.rb
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))
stream = client.stream(market: %w[AAPL BTC-USD])

trap('INT') { Thread.new { stream.stop } }

begin
  stream.each do |event|
    case event
    when TradersPost::Stream::Quote
      puts "#{event.symbol} bid #{event.bid} ask #{event.ask}"
    when TradersPost::Stream::Notice
      puts "#{event.endpoint}: #{event.message}" if event.kind == :reconnecting
    end
  end
rescue TradersPost::StreamClosedError => e
  abort "the stream was refused (#{e.close_code}): #{e.message}"
end
