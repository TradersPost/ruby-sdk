require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))

strategies = client.strategies.list(owned: true)

strategies.data.each do |strategy|
  puts "#{strategy.id} #{strategy.name}"
end
