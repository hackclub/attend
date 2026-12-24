# The trigram search indexes are built on f_unaccent(), so it has to exist
# before schema.rb creates them.
Fx.configure do |config|
  config.dump_functions_at_beginning_of_schema = true
end
