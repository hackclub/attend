FactoryBot.define do
  factory :slack_blast_recipient do
    slack_blast
    participant_event
  end
end
