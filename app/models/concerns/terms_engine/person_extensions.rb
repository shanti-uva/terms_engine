module TermsEngine
  module PersonExtensions
    extend ActiveSupport::Concern
    
    included do
      has_many :definitions, foreign_key: 'author_id'
    end
        
    class_methods do
    end
  end
end
