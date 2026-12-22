# Shared example groups used across request specs. Required by spec_helper.
#
# These keep guard and access-matrix assertions in one place while preserving
# per-route coverage: each include site parameterizes the verb/path, so every
# route is still exercised — a route that loses its auth guard would still
# fail its include — without copy-pasted assertion bodies.

RSpec.shared_examples 'a login-required route' do |method, path, params = {}|
  it "requires login for #{method.to_s.upcase} #{path}" do
    send(method, path, params)

    expect(last_response).to be_redirect
    expect(last_response.location).to end_with('/login')
  end
end

RSpec.shared_examples 'a mobile-auth-required route' do |method, path, params = {}|
  it "returns a JSON 401 for #{method.to_s.upcase} #{path} without a token" do
    send(method, path, params)

    expect(last_response.status).to eq(401)
    expect(last_response.headers['Content-Type']).to include('application/json')
    expect(JSON.parse(last_response.body)).to eq(
      'error' => 'Authentication required',
      'code' => 'UNAUTHORIZED'
    )
  end
end

RSpec.shared_examples 'raises RecordNotFound for a non-member band' do
  # Including context defines:
  #   request_method — Symbol (:get/:post/:put/:patch/:delete)
  #   request_path   — String path, typically built from a let-defined record
  #   request_params — optional params hash (defaults to {})
  it 'raises RecordNotFound' do
    expect {
      send(request_method, request_path, request_params || {})
    }.to raise_error(ActiveRecord::RecordNotFound)
  end
end

# Public (token-free) band-facing HTML routes render a 200 "not found" page
# for both disabled bands and unknown slugs instead of a 404, so the page
# does not leak whether a slug exists.
RSpec.shared_examples 'a public band HTML route' do
  # Including context must define:
  #   public_path       — path for a band with the public feature disabled
  #   missing_band_path — path with a slug that matches no band
  #   not_found_marker  — text rendered on this surface's not-found page
  it 'returns 200 with a not-found page when the feature is disabled (not a 404, for security)' do
    get public_path

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include(not_found_marker)
  end

  it 'returns 200 with a not-found page when the band does not exist' do
    get missing_band_path

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include(not_found_marker)
  end
end

RSpec.shared_examples 'a public band JSON route' do
  # Including context must define public_path and missing_band_path.
  it 'returns a JSON 404 when the feature is disabled' do
    get public_path

    expect(last_response.status).to eq(404)
    expect(last_response.content_type).to include('application/json')
    expect(JSON.parse(last_response.body)['error']).to be_present
  end

  it 'returns a JSON 404 when the band does not exist' do
    get missing_band_path

    expect(last_response.status).to eq(404)
    expect(JSON.parse(last_response.body)['error']).to be_present
  end
end
