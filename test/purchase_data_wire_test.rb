# frozen_string_literal: true
# Exercise the installed Gem's real JSON-RPC normalization and the Seller
# Handler. Spy only at the call into the purchase service, in this test process.
require 'bundler/setup'
require 'minitest/autorun'
require 'minitest/mock'
require 'rack/mock'
require_relative '../purchase_demo/seller_application'

class PurchaseDataWireTest < Minitest::Test
  def test_exact_signed_strings_reach_purchase_service
    signed = {
      'checkout_open' => 'e30.open.sig~ZGlzY2xvc3VyZQ~',
      'checkout_terminal' => 'e30.checkout.sig',
      'checkout_jwt' => 'e30.order.sig',
      'payment_open' => 'e30.payment.sig~ZGlzY2xvc3VyZQ~',
      'payment_closed' => 'e30.closed.sig~ZGlzY2xvc3VyZQ~e30.agent.sig'
    }
    payload = { 'purchase_id' => SecureRandom.uuid, 'wires' => signed }
    card = { 'supportedInterfaces' => [{ 'url' => 'https://seller:3443/a2a', 'protocolBinding' => 'JSONRPC',
      'protocolVersion' => '1.0' }] }
    calls = []
    service = Object.new
    service.define_singleton_method(:call) do |command, received|
      calls << [command, received.fetch('purchase_id'), received.fetch('wires').transform_values(&:bytes)]
      { 'fixture' => 'accepted' }
    end
    transport = PurchaseDemo::Transport.new(role: 'buyer')
    gateway = Rack::MockRequest.new(PurchaseDemo::SellerGateway.new)
    token = File.read(File.join(PurchaseDemo::Runtime.state_dir, 'seller_a2a.token')).strip
    exchange = lambda do |_service, path, body, _token_file|
      next card if path == '/.well-known/agent-card.json'
      response = gateway.post("https://seller:3443#{path}", 'CONTENT_TYPE' => 'application/json', 'HTTP_HOST' => 'seller:3443',
        'HTTP_AUTHORIZATION' => "Bearer #{token}", 'HTTP_A2A_VERSION' => '1.0',
        input: JSON.generate(body, max_nesting: 32, allow_nan: false))
      assert_equal 200, response.status
      response_json = JSON.parse(response.body)
      assert_equal 'TASK_STATE_COMPLETED', response_json.dig('result', 'task', 'status', 'state')
      response_json
    end
    PurchaseDemo::Runtime.stub(:seller, -> { service }) do
      transport.stub(:exchange, exchange) do
        assert_equal({ 'fixture' => 'accepted' }, transport.a2a(command: 'purchase', payload: payload))
      end
    end
    assert_equal [['purchase', payload.fetch('purchase_id'), signed.transform_values(&:bytes)]], calls
  end
end
