FactoryBot.define do
  factory :incident_comment do
    incident
    user
    body { "Made-up comment" }
  end
end
