# frozen_string_literal: true

# Points the client at a development or staging stack that has its own certificate authority. Nothing here calls the API.
require 'traderspost'

# 1. Options: the address is only ever what you pass.
dev = TradersPost::Client.new(
  ENV.fetch('DEV_TOKEN'),
  base_url: 'https://api.dev.example',
  gateway_url: 'wss://stream.dev.example',
  ca_file: 'dev-ca.pem' # a PEM bundle of the authorities to trust; there is no way to skip the certificate checks
)

# 2. For development, tests and the CI of your own app: TRADERSPOST_TOKEN, TRADERSPOST_BASE_URL and TRADERSPOST_GATEWAY_URL,
#    read only when you call from_env (an argument still wins; an empty variable counts as unset).
from_the_environment = TradersPost::Client.from_env(ca_file: 'dev-ca.pem')

puts dev.inspect, from_the_environment.inspect
