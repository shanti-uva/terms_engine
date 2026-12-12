module TermsEngine
  module PersonOverrides
    # When this module is prepended into Feature…
    def self.prepended(base)
      # …also override class methods by prepending into the eigenclass.
      base.singleton_class.prepend ClassMethods
      # If you only want to ADD class methods (not override), use:
      # base.extend ClassMethods
    end
    
    def authorship_count
      super + self.definitions.count
    end
        
    module ClassMethods
    end
  end
end