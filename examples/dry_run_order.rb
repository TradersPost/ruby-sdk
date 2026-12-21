# frozen_string_literal: true

# Lists your strategies, then previews an order: nothing is sent to the broker.
# Run: TRADERSPOST_TOKEN=tp_pat_... TRADERSPOST_CONNECTION_ACCOUNT_ID=<id> ruby examples/dry_run_order.rb
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN')) # pass base_url: for another server

client.strategies.list_all(owned: true).each do |strategy|
  puts "#{strategy.id} #{strategy.name}"
end

account = ENV.fetch('TRADERSPOST_CONNECTION_ACCOUNT_ID', nil)

if account
  order = TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', order_type: 'market', quantity: '1')

  begin
    plan = client.orders.preview_create(account, order)
    puts "would send #{plan.estimated&.quantity} AAPL at about #{plan.estimated&.price}"
    plan.warnings&.each { |warning| puts "warning: #{warning}" }
    plan.blocked_by&.each { |reason| puts "blocked: #{reason}" }
  rescue TradersPost::ApiError => e
    puts "#{e.status} #{e.code}: #{e.message} (request #{e.request_id})"
    raise
  rescue TradersPost::Error => e # no answer, a timeout, a bad argument
    puts e.message
    raise
  end
end
