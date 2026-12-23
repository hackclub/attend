require "rails_helper"

# The test environment runs over plain HTTP, so read what production.rb (and
# staging.rb, which loads it) sets and put the same middleware around a small app.
RSpec.describe "Production HTTPS settings" do
  %w[production staging].each do |environment|
    describe environment do
      let(:settings) do
        {}.tap do |assigned|
          config = double("config", root: Rails.root).as_null_object
          %i[assume_ssl force_ssl ssl_options].each do |name|
            allow(config).to receive(:"#{name}=") { |value| assigned[name] = value }
          end
          allow(Rails.application).to receive(:config).and_return(config)
          allow(Rails.application).to receive(:configure) do |&block|
            Struct.new(:config).new(config).instance_eval(&block)
          end
          load Rails.root.join("config/environments/#{environment}.rb")
        end
      end

      let(:app) do
        inner = ->(_env) { [ 200, { "set-cookie" => "_attend_session=example; path=/; httponly" }, [ "ok" ] ] }
        inner = ActionDispatch::SSL.new(inner, **settings.fetch(:ssl_options, {})) if settings[:force_ssl]
        inner = ActionDispatch::AssumeSSL.new(inner) if settings[:assume_ssl]
        inner
      end

      it "marks the session cookie Secure and sends Strict-Transport-Security for this host only" do
        response = Rack::MockRequest.new(app).get("https://attend.example.com/dashboard")

        expect(Array(response.headers["set-cookie"])).to all(match(/;\s*secure/i))
        expect(response.headers["strict-transport-security"]).to match(/max-age=\d{8,}/)
        expect(response.headers["strict-transport-security"]).not_to include("includeSubDomains")
      end

      it "answers a request the proxy or a health probe makes over plain HTTP without redirecting" do
        response = Rack::MockRequest.new(app).get("http://attend.example.com/up")

        expect(response.status).to eq(200)
      end
    end
  end
end
