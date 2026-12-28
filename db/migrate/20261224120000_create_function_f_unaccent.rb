class CreateFunctionFUnaccent < ActiveRecord::Migration[8.1]
  def change
    create_function :f_unaccent
  end
end
