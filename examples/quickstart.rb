require 'traderspost_generated'

TradersPostGenerated.configure do |config|
  config.access_token = ENV.fetch('TRADERSPOST_TOKEN')
end

strategies = TradersPostGenerated::StrategiesApi.new.strategies_list(owned: true)

strategies.data.each do |strategy|
  puts "#{strategy.id} #{strategy.name}"
end
