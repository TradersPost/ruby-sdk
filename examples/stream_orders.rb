# frozen_string_literal: true

# Streams your orders and positions until you press Ctrl-C. Needs: gem install websocket-driver
# Run: TRADERSPOST_TOKEN=tp_pat_... ruby examples/stream_orders.rb
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))
stream = client.stream(trading: true)

trap('INT') { Thread.new { stream.stop } }

begin
  stream.each do |event|
    case event
    when TradersPost::Stream::Snapshot
      puts "snapshot of #{event.stream} with #{event.items.size} items"
    when TradersPost::Stream::OrderUpdate
      puts "order #{event.order&.id} #{event.event} #{event.order&.symbol} #{event.order&.filled_quantity}"
    when TradersPost::Stream::PositionUpdate
      puts "position #{event.symbol} #{event.quantity}"
    when TradersPost::Stream::Notice
      warn "#{event.endpoint}: #{event.message}"
    end
  end
rescue TradersPost::StreamClosedError => e
  abort "the stream was refused (#{e.close_code}): #{e.message}"
end
