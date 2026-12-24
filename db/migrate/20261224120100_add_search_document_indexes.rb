# One trigram index per searchable table, on the same expression
# TrigramSearchable#trigram_search_document builds from the model's
# trigram_searchable columns. The old per-column participant indexes go: the
# search never filtered on the bare columns in a way they could serve (it
# wrapped them in unaccent()), and nothing else reads them.
class AddSearchDocumentIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  DOCUMENTS = {
    participants: %w[legal_first_name legal_last_name preferred_name email],
    guardians: %w[legal_first_name legal_last_name email],
    users: %w[name display_name email],
    events: %w[name location_city location_country]
  }.freeze

  OLD_PARTICIPANT_INDEXES = {
    "index_participants_on_email_trgm" => :email,
    "index_participants_on_legal_first_name_trgm" => :legal_first_name,
    "index_participants_on_legal_last_name_trgm" => :legal_last_name,
    "index_participants_on_preferred_name_trgm" => :preferred_name
  }.freeze

  def up
    DOCUMENTS.each do |table, columns|
      document = "f_unaccent(#{columns.map { |c| "coalesce(#{c}, '')" }.join(" || ' ' || ")})"
      # The opclass goes in the expression: Rails only attaches `opclass:` to
      # named columns.
      add_index table, "(#{document}) gin_trgm_ops", using: :gin,
        name: "index_#{table}_on_search_document", algorithm: :concurrently
    end

    OLD_PARTICIPANT_INDEXES.each_key do |name|
      remove_index :participants, name: name, algorithm: :concurrently, if_exists: true
    end
  end

  def down
    OLD_PARTICIPANT_INDEXES.each do |name, column|
      add_index :participants, column, using: :gin, opclass: :gin_trgm_ops,
        name: name, algorithm: :concurrently, if_not_exists: true
    end

    DOCUMENTS.each_key do |table|
      remove_index table, name: "index_#{table}_on_search_document", algorithm: :concurrently, if_exists: true
    end
  end
end
