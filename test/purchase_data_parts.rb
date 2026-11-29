# frozen_string_literal: true
# Runs in the buyer container against the real Seller over verified HTTPS.
require 'bundler/setup'
require_relative '../purchase_demo/runtime'

module PurchaseDataParts
  module_function

  def request(method, path, value = nil)
    http = Net::HTTP.new('seller', 3443, nil)
    http.use_ssl = true
    http.verify_mode = OpenSSL::SSL::VERIFY_PEER
    http.verify_hostname = true
    http.ca_file = File.join(ENV.fetch('PURCHASE_TRUST_DIR'), 'ca.crt')
    http.open_timeout = http.read_timeout = http.write_timeout = 2
    http.max_retries = 0
    req = method.new(path)
    token = File.read(File.join(ENV.fetch('PURCHASE_STATE_DIR'), 'seller_a2a.token')).strip
    req['Authorization'] = "Bearer #{token}"
    req['A2A-Version'] = '1.0'
    if value
      req['Content-Type'] = 'application/json'
      req.body = JSON.generate(value)
    end
    http.request(req)
  end

  def send_parts(parts, metadata: nil)
    id = SecureRandom.uuid
    message = { 'messageId' => SecureRandom.uuid, 'role' => 'ROLE_USER', 'parts' => parts }
    message['metadata'] = metadata if metadata
    request(Net::HTTP::Post, '/a2a', { 'jsonrpc' => '2.0', 'id' => id,
      'method' => 'SendMessage', 'params' => { 'message' => message } })
  end

  def reject!(label, response)
    abort "FAIL: #{label} unexpected HTTP status" unless response.code == '200'
    json = JSON.parse(response.body)
    rejected = json['error'].is_a?(Hash) || json.dig('result', 'task', 'status', 'state') == 'TASK_STATE_REJECTED'
    artifacts = json.dig('result', 'task', 'artifacts')
    abort "FAIL: #{label} was not rejected" unless rejected && (artifacts.nil? || artifacts == [])
    puts "PASS: #{label} rejected"
  end

  def run!(id)
    store = PurchaseDemo::Store.new
    row = store.read(id)
    abort 'FAIL: expected a fresh synthetic approval' unless row && row.fetch('scenario') == 'valid' && !row['wires']
    response = request(Net::HTTP::Get, '/.well-known/agent-card.json')
    abort 'FAIL: Agent Card unavailable' unless response.code == '200'
    skill = JSON.parse(response.body).fetch('skills').find { |s| s['id'] == 'purchase' }
    unless skill && skill.values_at('inputModes', 'outputModes') == [%w[application/json], %w[application/json]]
      abort 'FAIL: purchase Skill does not advertise JSON input and output'
    end

    client = PurchaseDemo::Transport.new(role: 'buyer')
    offer = client.a2a(command: 'offer', payload: { 'purchase_id' => id })
    wires = PurchaseDemo::Protocol.close(approval: row.fetch('approval'), checkout_jwt: offer.fetch('checkout_jwt'),
      agent_key: PurchaseDemo::Runtime.private_key, public_keys: PurchaseDemo::Runtime.public_keys,
      nonce: offer.fetch('nonce'), now: Time.now.to_i)
    store.update(id) { |record| record.merge('wires' => wires) }
    persisted = store.read(id).fetch('wires')
    abort 'FAIL: first signed bytes did not persist' unless persisted == wires
    payload = { 'purchase_id' => id, 'wires' => persisted }
    data = { 'command' => 'purchase', 'payload' => payload }
    part = { 'data' => data, 'mediaType' => 'application/json' }

    reject!('old text + metadata', send_parts([{ 'text' => 'purchase' }], metadata: { 'purchase_demo' => payload }))
    reject!('Data Part + legacy metadata', send_parts([part], metadata: { 'purchase_demo' => payload }))
    reject!('multiple Data Parts', send_parts([part, part]))
    reject!('mixed text and Data Parts', send_parts([part, { 'text' => 'purchase' }]))
    reject!('wrong MIME type', send_parts([part.merge('mediaType' => 'text/plain')]))
    reject!('non-object Data', send_parts([{ 'data' => [data] }]))
    reject!('non-object payload', send_parts([{ 'data' => data.merge('payload' => 'not an object') }]))
    reject!('unknown command', send_parts([{ 'data' => data.merge('command' => 'not_a_command') }]))
    reject!('missing payload', send_parts([{ 'data' => { 'command' => 'purchase' } }]))
    oversized = { 'data' => data.merge('payload' => payload.merge('padding' => 'x' * 262_144)) }
    large_response = send_parts([oversized])
    if large_response.code == '413'
      puts 'PASS: Seller request size limit rejected oversized Data'
    else
      reject!('oversized Data', large_response)
    end
    begin
      client.a2a(command: 'purchase', payload: payload.merge('padding' => 'x' * PurchaseDemo::Transport::MAX_BYTES))
      abort 'FAIL: Buyer request size limit was not enforced'
    rescue PurchaseDemo::Transport::Error => error
      abort 'FAIL: unexpected Buyer request size error' unless error.message == 'request too large'
    end
    status = client.a2a(command: 'status', payload: { 'purchase_id' => id })
    abort 'FAIL: invalid inputs caused a mock payment' unless status.fetch('summary').fetch('execution_count').zero?
    puts 'PASS: invalid inputs did not execute a mock payment'

    result = client.a2a(command: 'purchase', payload: payload)
    original = result.fetch('receipt_jwt')
    context = PurchaseDemo::Protocol.receipt_context(payment_id: id,
      merchant_public_key_pem: PurchaseDemo::Runtime.public_keys.fetch(:merchant),
      not_before: row.fetch('approval').fetch('issued_at'), not_after: row.fetch('approval').fetch('issued_at') + 86_400)
    checked = PurchaseDemo::Protocol.verify_receipt(receipt_jwt: original,
      closed_sd_jwt: persisted.fetch('payment_closed'), context: context, now: Time.now.to_i)
    abort 'FAIL: original saved Payment does not match the Receipt' unless checked.verified? && checked.payment_succeeded?
    repeated = client.a2a(command: 'purchase', payload: payload)
    recovered = client.a2a(command: 'recover', payload: { 'purchase_id' => id })
    unless [result, repeated, recovered].all? { |r| r.fetch('summary').fetch('execution_count') == 1 && r.fetch('receipt_jwt').b == original.b }
      abort 'FAIL: repeat/recovery did not return the same Receipt exactly once'
    end
    abort 'FAIL: original signed bytes changed on retry/recovery' unless store.read(id).fetch('wires') == persisted
    puts 'PASS: original Buyer Payment verifies the exact recovered Receipt; one mock payment'
  rescue StandardError
    # Never print remote bodies, signed wires, credentials, or nested exceptions.
    abort 'FAIL: live purchase Data Part probe could not complete'
  end
end

PurchaseDataParts.run!(ARGV.fetch(0))
