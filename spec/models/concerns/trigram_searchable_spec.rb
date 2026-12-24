require "rails_helper"

RSpec.describe TrigramSearchable do
  def search(query)
    Participant.trigram_search(query)
  end

  let!(:ada) { create(:participant, legal_first_name: "Ada", legal_last_name: "Lovelace", email: "countess@example.com") }
  let!(:adam) { create(:participant, legal_first_name: "Adam", legal_last_name: "Smith", email: "adam.s@example.com") }
  let!(:zoe) { create(:participant, legal_first_name: "Zoë", legal_last_name: "Kraków", preferred_name: "Zo", email: "z@example.com") }

  describe ".trigram_search" do
    it "needs every word to match, in any order and across columns" do
      expect(search("ada lovelace")).to contain_exactly(ada)
      expect(search("Lovelace Ada")).to contain_exactly(ada)
      expect(search("ada countess")).to contain_exactly(ada)
    end

    it "matches substrings, including of emails" do
      expect(search("ada")).to contain_exactly(ada, adam)
      expect(search("countess@exa")).to contain_exactly(ada)
    end

    it "ignores accents on either side" do
      expect(search("zoe krakow")).to contain_exactly(zoe)
      expect(search("Kráków")).to contain_exactly(zoe)
    end

    it "forgives a typo in a longer word" do
      expect(search("lovelaec")).to contain_exactly(ada)
    end

    it "only matches emails and other non-words as typed" do
      other = create(:participant, legal_first_name: "Grace", legal_last_name: "Hopper", email: "countesz@example.com")

      expect(search("countess@example.com")).to contain_exactly(ada)
      expect(search("countesz@example.com")).to contain_exactly(other)
    end

    it "only matches short words as substrings" do
      expect(search("zo")).to contain_exactly(zoe)
    end

    it "treats LIKE wildcards literally" do
      expect(search("%")).to be_empty
      expect(search("_")).to be_empty
    end

    it "matches nothing for a blank query" do
      expect(search("   ")).to be_empty
      expect(search(nil)).to be_empty
    end

    it "composes with other scopes and merges into joins" do
      event = create(:event)
      registration = create(:participant_event, participant: ada, event: event)
      create(:participant_event, participant: adam, event: event)

      expect(event.participant_events.joins(:participant).merge(Participant.trigram_search("lovelace")))
        .to contain_exactly(registration)
    end
  end

  describe ".trigram_search_ranked" do
    it "puts whole-word matches above partial ones" do
      expect(Participant.trigram_search_ranked("ada").to_a).to eq([ ada, adam ])
    end

    it "puts the query as typed above a fuzzy match" do
      misspelt = create(:participant, legal_first_name: "Ada", legal_last_name: "Lovelase")

      expect(Participant.trigram_search_ranked("ada lovelace").to_a).to eq([ ada, misspelt ])
    end

    it "still works under DISTINCT" do
      expect(Participant.trigram_search_ranked("ada").distinct.to_a).to eq([ ada, adam ])
    end
  end

  # The index only helps when the query repeats its expression exactly, so a
  # change to a model's trigram_searchable columns without a matching index
  # migration would quietly bring back full table scans.
  describe "search document indexes" do
    [ Participant, Guardian, User, Event ].each do |model|
      it "lets #{model.name} searches use index_#{model.table_name}_on_search_document" do
        plan = model.transaction do
          model.connection.execute("SET LOCAL enable_seqscan = off")
          model.connection.select_values("EXPLAIN #{model.trigram_search("lovelace ab").to_sql}").join("\n")
        end

        expect(plan).to include("index_#{model.table_name}_on_search_document")
      end
    end
  end
end
