require "rails_helper"

RSpec.describe "Health check and Rack::Attack", type: :request do
  # Rack::Attack is off in the test environment; turn it on, with a cache that
  # keeps counts.
  before do
    @original_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    Rack::Attack.enabled = true
  end

  after do
    Rack::Attack.enabled = false
    Rack::Attack.cache.store = @original_store
  end

  it "loads the throttle rules" do
    expect(Rack::Attack.throttles).to include("req/ip")
  end

  it "does not touch the cache store for /up" do
    expect(Rack::Attack.cache.store).not_to receive(:increment)
    expect(Rack::Attack.cache.store).not_to receive(:read)

    get "/up"

    expect(response).to have_http_status(:ok)
  end

  it "never throttles /up" do
    301.times { get "/up" }

    expect(response).to have_http_status(:ok)
  end
end
