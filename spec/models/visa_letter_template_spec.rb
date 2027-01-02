require "rails_helper"

RSpec.describe VisaLetterTemplate do
  let(:event) { create(:event, name: "Fictional Hackathon", location_city: "Boston", location_country: "United States") }
  let(:application) do
    build(:visa_letter_application, event: event, full_name: "Ada <b>Example</b> & Co", reference_number: "HC-TEST1234",
      letter_event_name: "Fictional Hackathon", letter_city: "Boston", letter_country: "United States",
      letter_starts_on: Date.new(2027, 3, 5), letter_ends_on: Date.new(2027, 3, 7), letter_issued_on: Date.new(2026, 10, 28))
  end

  it "fills in placeholders from the application's frozen details, escaping what the applicant typed" do
    template = build(:visa_letter_template, body: "Dear officer, {{participant_full_name}} attends {{ event_name }} " \
      "({{event_date_range}}), reference {{reference_number}}, issued {{current_date}}. Signed {{signatory_name}}. {{not_a_placeholder}}" + ("." * 60))

    rendered = template.render(application)

    expect(rendered).to include("Ada &lt;b&gt;Example&lt;/b&gt; &amp; Co attends Fictional Hackathon (March 5–7, 2027)")
    expect(rendered).to include("reference HC-TEST1234, issued October 28, 2026. Signed Fictional Signatory.")
    expect(rendered).to include("{{not_a_placeholder}}")
  end

  it "escapes custom answers and never substitutes their contents a second time" do
    template = build(:visa_letter_template, custom_fields: "embassy_city = Embassy city", body: "{{ embassy_city }}\n#{described_class::STARTER_BODY}")
    application.custom_answers = { "embassy_city" => { "label" => "Embassy city", "value" => "<b>A & B</b> {{event_name}}" } }
    expect(template.render(application)).to start_with("&lt;b&gt;A &amp; B&lt;/b&gt; {{event_name}}")
  end

  it "rejects malformed, duplicate, reserved, unused and undefined fields" do
    template = build(:visa_letter_template, body: "{{embassy_city}}\n#{described_class::STARTER_BODY}")
    [ "invalid", "embassy_city =", "embassy_city = City\nembassy_city = Town",
      "embassy_city = City\nevent_name = Name", "embassy_city = City\nunused = Other", "" ].each do |fields|
      template.custom_fields = fields
      expect(template).not_to be_valid
    end
  end

  it "keeps the meaning of shared fields consistent across active templates" do
    body = "{{city}}\n#{described_class::STARTER_BODY}"
    create(:visa_letter_template, event: event, body: body, custom_fields: "city = Embassy city")
    other = build(:visa_letter_template, event: event, body: body, custom_fields: "city = City of residence")
    expect(other).not_to be_valid
    expect(other.errors[:custom_fields].to_sentence).to include("Embassy city")
    other.active = false
    expect(other).to be_valid
  end

  it "checks shared labels in both directions between the default and event templates" do
    body = "{{city}}\n#{described_class::STARTER_BODY}"
    default = create(:visa_letter_template, :default, body: body, custom_fields: "city = Embassy city")
    local = create(:visa_letter_template, event: event, body: body, custom_fields: "city = Embassy city")

    expect(local.update(custom_fields: "city = City of residence")).to be(false)
    expect(default.update(custom_fields: "city = City of residence")).to be(false)
  end

  it "offers the active default alongside all of the event's active templates" do
    default = create(:visa_letter_template, :default)
    first = create(:visa_letter_template, event: event, name: "Full sponsorship")
    second = create(:visa_letter_template, event: event, name: "Partial sponsorship")
    expect(described_class.available_for(event)).to contain_exactly(default, first, second)

    default.update!(active: false)
    expect(described_class.available_for(event)).to contain_exactly(first, second)
  end

  it "allows only one global default" do
    create(:visa_letter_template, :default)

    expect(build(:visa_letter_template, :default)).not_to be_valid
    expect(build(:visa_letter_template, is_default: true, event: event)).to be_valid
  end

  it "falls back to the global default when the event has no active template of its own" do
    default = create(:visa_letter_template, :default)
    create(:visa_letter_template, event: event, active: false)

    expect(described_class.for_event(event)).to eq(default)
    expect(described_class.for_event(create(:event))).to eq(default)
  end

  it "only takes a PNG or JPEG signature" do
    template = build(:visa_letter_template)
    template.signature_image.attach(io: StringIO.new("not an image"), filename: "signature.txt", content_type: "text/plain")

    expect(template).not_to be_valid
    expect(template.errors[:signature_image]).to include("must be a PNG or JPEG")
  end
end
