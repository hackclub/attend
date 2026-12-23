require "rails_helper"

RSpec.describe McpConnectionMailer, type: :mailer do
  it "says where an approval goes, in words" do
    {
      "https://client.example.com:8443/callback" => "client.example.com",
      "http://127.0.0.1:33418/callback" => "this device",
      "http://localhost/callback" => "this device",
      "http://[::1]:33418/callback" => "this device",
      "example-app://oauth" => "this device (example-app:)",
      "https://" => "an unknown address",
      "callback" => "an unknown address",
      "not a url" => "an unknown address"
    }.each { |uri, words| expect(described_class.return_address(uri)).to eq(words), uri }
  end
end
