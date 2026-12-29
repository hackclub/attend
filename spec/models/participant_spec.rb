require "rails_helper"

RSpec.describe Participant, type: :model do
  describe "public profile" do
    it "generates a slug from the name chosen for the page" do
      participant = create(:participant, preferred_name: "Grace")

      participant.update!(public_profile_enabled: true, public_profile_name: "Amazing Grace")

      expect(participant.public_profile_slug).to eq("amazing-grace")
      expect(participant.public_profile_display_name).to eq("Amazing Grace")
    end

    it "can't be turned on with only a legal name on file" do
      participant = create(:participant, legal_first_name: "Grace", legal_last_name: "Hopper")

      expect(participant.update(public_profile_enabled: true, public_profile_name: " ")).to be(false)
      expect(participant.errors[:public_profile_name]).to be_present

      expect(participant.update(public_profile_enabled: true, public_profile_name: "Gracie")).to be(true)
      expect(participant.update(public_profile_name: "")).to be(false)
    end

    it "keeps working for a profile turned on before there was a name to choose, without the legal name" do
      participant = create(:participant, legal_first_name: "Grace", legal_last_name: "Hopper", public_profile_slug: "ghopper")
      participant.update_columns(public_profile_enabled: true)

      expect(participant.update(public_profile_bio: "Hi!")).to be(true)
      expect(participant.public_profile_display_name).to eq("Hack Clubber")
    end

    it "prefers the preferred name for slug generation" do
      participant = create(:participant, preferred_name: "Gracie H")

      participant.update!(public_profile_enabled: true)

      expect(participant.public_profile_slug).to eq("gracie-h")
    end

    it "suffixes the slug on collision" do
      create(:participant, public_profile_enabled: true, preferred_name: "Grace Hopper")
      participant = create(:participant, preferred_name: "Grace Hopper")

      participant.update!(public_profile_enabled: true)

      expect(participant.public_profile_slug).to eq("grace-hopper-2")
    end

    it "normalizes a chosen slug" do
      participant = create(:participant, public_profile_slug: "  My-Slug ")

      expect(participant.public_profile_slug).to eq("my-slug")
    end

    it "rejects invalid slug formats" do
      participant = build(:participant, public_profile_slug: "bad slug!")

      expect(participant).not_to be_valid
      expect(participant.errors[:public_profile_slug]).to be_present
    end

    it "rejects bios over 500 characters" do
      participant = build(:participant, public_profile_bio: "a" * 501)

      expect(participant).not_to be_valid
    end

    it "keeps the profile disabled by default" do
      expect(create(:participant)).not_to be_public_profile_enabled
    end
  end

  describe "social handle normalization" do
    it "strips pasted URLs down to handles" do
      participant = create(:participant,
        public_profile_github: "https://github.com/leowilkin/",
        public_profile_twitter: "https://x.com/@leowilkin",
        public_profile_linkedin: "https://www.linkedin.com/in/leowilkin",
        public_profile_bluesky: "https://bsky.app/profile/leowilkin.com")

      expect(participant.public_profile_github).to eq("leowilkin")
      expect(participant.public_profile_twitter).to eq("leowilkin")
      expect(participant.public_profile_linkedin).to eq("leowilkin")
      expect(participant.public_profile_bluesky).to eq("leowilkin.com")
    end

    it "strips @ prefixes from bare handles" do
      participant = create(:participant, public_profile_twitter: "@leowilkin")

      expect(participant.public_profile_twitter).to eq("leowilkin")
    end

    it "converts mastodon handles to profile URLs" do
      participant = create(:participant, public_profile_mastodon: "@leo@hachyderm.io")

      expect(participant.public_profile_mastodon).to eq("https://hachyderm.io/@leo")
    end

    it "rejects non-https mastodon values" do
      participant = build(:participant, public_profile_mastodon: "javascript:alert(1)")

      expect(participant).not_to be_valid
    end

    it "prefixes bare website domains with https" do
      participant = create(:participant, public_profile_website: "leowilkin.com")

      expect(participant.public_profile_website).to eq("https://leowilkin.com")
    end

    it "rejects javascript: website values" do
      participant = build(:participant, public_profile_website: "javascript:alert(1)")

      expect(participant).not_to be_valid
    end
  end

  # Onboarding stores "Unknown" in both name fields when the sign-in claims
  # carry no name, which used to surface as "Unknown Unknown".
  describe "names for a participant who hasn't registered yet" do
    def build_named(first, last, **attrs)
      build(:participant, legal_first_name: first, legal_last_name: last, **attrs)
    end

    it "shows a pending label instead of the placeholder" do
      participant = build_named("Unknown", "Unknown")

      expect(participant).to be_name_pending
      expect(participant.full_name).to eq("Not registered yet")
      expect(participant.display_name).to eq("Not registered yet")
      expect(participant.greeting_name).to be_nil
      expect(participant.initials).to eq("?")
    end

    it "keeps the half of the name it knows" do
      participant = build_named("Robin", "Unknown")

      expect(participant).not_to be_name_pending
      expect(participant.full_name).to eq("Robin")
      expect(participant.greeting_name).to eq("Robin")
      expect(participant.initials).to eq("R")
    end

    it "uses a preferred name when one has been given" do
      participant = build_named("Unknown", "Unknown", preferred_name: "Robin")

      expect(participant.display_name).to eq("Robin")
      expect(participant.greeting_name).to eq("Robin")
    end

    it "leaves a full name alone" do
      participant = build_named("Robin", "Example")

      expect(participant).not_to be_name_pending
      expect(participant.full_name).to eq("Robin Example")
      expect(participant.initials).to eq("RE")
    end
  end

  describe "#hca_verified?" do
    it "is true only when the linked user is HCA-verified" do
      expect(create(:participant)).not_to be_hca_verified

      user = create(:user, oidc_claims: { "verification_status" => "verified" })
      expect(create(:participant, user: user)).to be_hca_verified

      unverified_user = create(:user, oidc_claims: { "verification_status" => "pending" })
      expect(create(:participant, user: unverified_user)).not_to be_hca_verified
    end
  end

  # A browser labels an upload from its extension, so bytes libvips can't decode
  # arrive looking like a valid image/png — and blow up in the variant processor
  # later, 500ing every page that shows the photo (ATTEND-9H).
  describe "headshot decodability" do
    let(:png) { file_fixture("headshot.png").binread }

    it "accepts a real image" do
      participant = create(:participant)
      participant.headshot.attach(io: StringIO.new(png), filename: "headshot.png", content_type: "image/png")

      expect(participant).to be_valid
      expect(participant.headshot).to be_attached
    end

    it "rejects a file that isn't really an image" do
      participant = create(:participant)
      participant.headshot.attach(io: StringIO.new("not a png at all"), filename: "headshot.png", content_type: "image/png")

      expect(participant).not_to be_valid
      expect(participant.errors[:headshot].join).to include("could not be read as an image")
    end

    it "rejects an empty upload" do
      participant = create(:participant)
      participant.headshot.attach(io: StringIO.new(""), filename: "headshot.png", content_type: "image/png")

      expect(participant).not_to be_valid
    end

    it "still validates when an existing headshot is left alone" do
      participant = create(:participant)
      participant.headshot.attach(io: StringIO.new(png), filename: "headshot.png", content_type: "image/png")

      expect(participant.update(preferred_name: "Ada")).to be(true)
    end
  end

  describe "#headshot_displayable?" do
    let(:png) { file_fixture("headshot.png").binread }

    it "is false without a headshot" do
      expect(create(:participant).headshot_displayable?).to be(false)
    end

    it "is true for an attached image" do
      participant = create(:participant)
      participant.headshot.attach(io: StringIO.new(png), filename: "headshot.png", content_type: "image/png")

      expect(participant.headshot_displayable?).to be(true)
    end

    # Analysis records no width for a blob Vips couldn't open. Those exist in
    # production from before the upload validation, and asking for a variant of
    # one is the 500.
    it "is false for a blob analysis could not read" do
      participant = create(:participant)
      participant.headshot.attach(io: StringIO.new(png), filename: "headshot.png", content_type: "image/png")
      participant.headshot.blob.update!(metadata: { "analyzed" => true })

      expect(participant.headshot_displayable?).to be(false)
    end
  end

  describe "#public_profile_display_photo" do
    it "prefers the uploaded profile photo over the headshot" do
      png = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
      participant = create(:participant)
      expect(participant.public_profile_display_photo).to be_nil

      participant.headshot.attach(io: StringIO.new(png), filename: "headshot.png", content_type: "image/png")
      expect(participant.public_profile_display_photo).to eq(participant.headshot)

      participant.public_profile_photo.attach(io: StringIO.new(png), filename: "profile.png", content_type: "image/png")
      expect(participant.public_profile_display_photo).to eq(participant.public_profile_photo)
    end
  end

  describe "#public_profile_participant_events" do
    let(:participant) { create(:participant) }

    def past_event
      create(:event, starts_at: 3.months.ago, ends_at: 3.months.ago + 2.days,
                     registration_close_at: 4.months.ago)
    end

    it "includes checked-in complete registrations for events that have ended" do
      participant_event = create(:participant_event, :checked_in, participant: participant,
                                                                  event: past_event, status: :complete)

      expect(participant.public_profile_participant_events).to contain_exactly(participant_event)
    end

    it "excludes registrations without a check-in" do
      create(:participant_event, participant: participant, event: past_event, status: :complete)

      expect(participant.public_profile_participant_events).to be_empty
    end

    it "excludes upcoming events, incomplete registrations, and hidden events" do
      create(:participant_event, :checked_in, participant: participant, status: :complete) # future event
      create(:participant_event, :checked_in, participant: participant, event: past_event, status: :withdrawn)
      create(:participant_event, :checked_in, participant: participant, event: past_event, status: :complete,
                                              hidden_from_public_profile: true)

      expect(participant.public_profile_participant_events).to be_empty
    end
  end

  describe "email vs a guardian's email" do
    it "rejects an email change onto a linked guardian's address" do
      gpe = create(:guardian_participant_event)
      participant = gpe.participant_event.participant

      participant.email = gpe.guardian.email.upcase

      expect(participant).not_to be_valid
      expect(participant.errors[:email])
        .to include("cannot be the same as a parent or guardian's email address")
    end

    it "allows unrelated edits on a participant whose email already collides" do
      gpe = create(:guardian_participant_event)
      participant = gpe.participant_event.participant
      participant.update_column(:email, gpe.guardian.email)

      expect(participant.reload.update(preferred_name: "Sam")).to be(true)
    end
  end

  describe "Slack channel invite when the Slack ID changes" do
    include ActiveJob::TestHelper

    it "enqueues an invite for a complete registration in an event with a channel" do
      participant = create(:participant)
      pe = create(:participant_event, participant: participant, event: create(:event, slack_channel_id: "C123"), status: :complete)

      expect { participant.update!(slack_user_id: "U1") }
        .to have_enqueued_job(InviteToEventSlackChannelJob).with(pe.id)
    end
  end

  describe "#slack_connect_participant_event" do
    it "picks the upcoming registration over an older one" do
      participant = create(:participant)
      create(:participant_event, participant: participant, event: create(:event, starts_at: 3.months.ago, ends_at: 3.months.ago + 2.days))
      upcoming = create(:participant_event, participant: participant, event: create(:event, starts_at: 1.month.from_now, ends_at: 1.month.from_now + 2.days))

      expect(participant.slack_connect_participant_event).to eq(upcoming)
    end

    it "prefers a complete registration over a sooner one they were only invited to" do
      participant = create(:participant)
      create(:participant_event, participant: participant, status: :invited,
                                 event: create(:event, starts_at: 1.week.from_now, ends_at: 1.week.from_now + 2.days))
      attending = create(:participant_event, participant: participant, status: :complete,
                                             event: create(:event, starts_at: 2.months.from_now, ends_at: 2.months.from_now + 2.days))

      expect(participant.slack_connect_participant_event).to eq(attending)
    end

    it "ignores a past event that never got an end date" do
      participant = create(:participant)
      create(:participant_event, participant: participant, event: create(:event, starts_at: 1.year.ago, ends_at: nil))
      upcoming = create(:participant_event, participant: participant, event: create(:event, starts_at: 1.month.from_now, ends_at: 1.month.from_now + 2.days))

      expect(participant.slack_connect_participant_event).to eq(upcoming)
    end
  end
end
