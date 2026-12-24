# Name-and-email search that forgives accents, word order and typos, backed
# by one GIN trigram index per table.
#
#   trigram_searchable :legal_first_name, :legal_last_name, :email
#
# folds those columns into a single "search document",
# f_unaccent(first || ' ' || last || ' ' || email), and each table has an
# expression index on exactly that (index_<table>_on_search_document). The
# index only gets used when the query repeats the expression as indexed, so
# changing the columns here needs a migration that rebuilds the index;
# spec/models/concerns/trigram_searchable_spec.rb fails if the two drift apart.
#
# Every word of the query has to turn up somewhere in the document, so
# "ada lovelace", "lovelace ada" and "lovelace@ex" all find the same person.
# A word matches as a substring, and if it's a plain word of at least
# FUZZY_MIN_LENGTH letters also fuzzily (pg_trgm's <% word similarity), so
# "lovelaec" finds her too. Anything with digits or symbols in it, like an
# email or a handle, only matches as typed: "user3@" mustn't find "user1@".
# `trigram_search_ranked` puts the closest matches first: the query appearing
# as typed, then by how closely it matches a run of whole words.
module TrigramSearchable
  extend ActiveSupport::Concern

  MAX_QUERY_LENGTH = 100
  MAX_WORDS = 6
  FUZZY_MIN_LENGTH = 3
  FUZZY_WORD = /\A[\p{L}'’-]+\z/

  included do
    class_attribute :trigram_search_columns, instance_writer: false, default: [].freeze
  end

  class_methods do
    def trigram_searchable(*columns)
      self.trigram_search_columns = columns.map(&:to_s).freeze
    end

    # Records where every word of the query matches. A blank query matches
    # nothing, so callers decide what an empty search box shows.
    def trigram_search(query)
      words = trigram_search_words(query)
      return none if words.empty?

      words.reduce(all) { |scope, word| scope.where(trigram_word_condition(word)) }
    end

    # The same matches, best first, with the score selected as `search_rank`
    # (selected rather than only ordered by, so the relation still works
    # under DISTINCT). Add a tie-breaker order after it if one matters.
    def trigram_search_ranked(query)
      trigram_search(query)
        .select(arel_table[Arel.star], Arel.sql("#{trigram_search_rank_sql(query)} AS search_rank"))
        .order(Arel.sql("search_rank DESC"))
    end

    # A score from 0 to 2 for ordering: 1 if the query appears in the record
    # as typed, plus pg_trgm's strict word similarity, which is highest when
    # the query matches whole words ("ada" ranks Ada above Adam).
    def trigram_search_rank_sql(query)
      phrase = trigram_normalize(query)
      sanitize_sql_array([
        "((#{trigram_search_document} ILIKE f_unaccent(:like))::int + " \
        "strict_word_similarity(f_unaccent(:phrase), #{trigram_search_document}))",
        { like: "%#{sanitize_sql_like(phrase)}%", phrase: phrase }
      ])
    end

    def trigram_search_document
      raise ArgumentError, "#{name} has no trigram_searchable columns" if trigram_search_columns.empty?

      parts = trigram_search_columns.map do |column|
        "coalesce(#{quoted_table_name}.#{connection.quote_column_name(column)}, '')"
      end
      "f_unaccent(#{parts.join(" || ' ' || ")})"
    end

    private

    def trigram_normalize(query)
      query.to_s.squish.first(MAX_QUERY_LENGTH)
    end

    def trigram_search_words(query)
      trigram_normalize(query).split(" ").uniq(&:downcase).first(MAX_WORDS)
    end

    # Both halves are answered from the same trigram index: ILIKE for the
    # substring, <% for "close to some word in the document".
    def trigram_word_condition(word)
      substring = "#{trigram_search_document} ILIKE f_unaccent(:like)"
      condition = if word.length >= FUZZY_MIN_LENGTH && word.match?(FUZZY_WORD)
        "(#{substring} OR f_unaccent(:word) <% #{trigram_search_document})"
      else
        substring
      end

      sanitize_sql_array([ condition, { like: "%#{sanitize_sql_like(word)}%", word: word } ])
    end
  end
end
