FactoryBot.define do
  factory :slack_blast do
    event
    association :sent_by_user, factory: :user
    message { "<p>Made-up message</p>" }
  end
end
