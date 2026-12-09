module TermsEngine
  module NameUtils
    def self.export(fid:, from:, to:, filename:, perspective_code: default_perspective_code)
      perspective = Perspective.get_by_code(perspective_code)
      return if perspective.nil?
      if fid.blank?
        if filename.blank?
          features = Feature.all.order(:fid)
          features = features.where(['fid >= ?', from]) if !from.blank?
          features = features.where(['fid <= ?', to]) if !to.blank?
        else
          fids = []
          CSV.foreach(filename, headers: true, col_sep: "\t") { |row| fids << row['features.fid'].to_i } 
          features = fids.collect{|fid| Feature.get_by_fid(fid) }
        end
      else
        features = Feature.where(fid: fid)
      end
      case perspective_code
      when 'tib.alpha'
        tib = WritingSystem.get_by_code('tibt')
        phonetic = PhoneticSystem.get_by_code('thl.simple.transcrip')
        wylie = OrthographicSystem.get_by_code('thl.ext.wyl.translit')
      when 'new.alpha'
        deva = WritingSystem.get_by_code('deva')
        indo = OrthographicSystem.get_by_code('indo.standard.translit')
        jorg = OrthographicSystem.get_by_code('jørg.new.translit')
      end
      features.each do |f|
        if f.nil?
          puts ''
          next
        end
        case perspective_code
        when 'tib.alpha'
          if !f.bod_expression?
            puts ''
            next
          end
          tibetan_name = f.names.roots.where(writing_system: tib).first
          next if tibetan_name.nil?
          relation = tibetan_name.child_relations.where(orthographic_system: wylie).first
          wylie_name = relation&.child_node
          relation = tibetan_name.child_relations.where(phonetic_system: phonetic).first
          phonetic_name = relation&.child_node
          #wylie_name = f.names.where(writing_system: latin).first
          #tibetan_name = f.names.where(writing_system: tib).first
          puts [f.fid, tibetan_name.name, wylie_name.nil? ? '' : wylie_name.name, phonetic_name.nil? ? '' : phonetic_name.name].join("\t")
        when 'new.alpha'
          devanagari_name = f.names.roots.where(writing_system: deva).first
          next if devanagari_name.nil?
          relation = devanagari_name.child_relations.where(orthographic_system: indo).first
          indo_name = relation&.child_node
          relations = devanagari_name.child_relations.where(orthographic_system: jorg)
          jorg_names = relations.collect{ |r| r.child_node.name }
          puts [f.fid, devanagari_name.name, indo_name.name, jorg_names.join(',')].join("\t")
        end
      end
    end
    
    def self.sorted_export(from:, to:, perspective_code: default_perspective_code)
      perspective = Perspective.get_by_code(perspective_code)
      return if perspective.nil?
      letters = Feature.current_roots_by_perspective(perspective).sort_by{|f| f.position}
      
      letters.select!{|f| f.fid >= from } if !from.blank?
      letters.select!{|f| f.fid <= to } if !to.blank?
      # doc[:cascading_position_i] = letter.position * 1000 * 1000 + phrase.position * 1000 + self.position
      case perspective_code
      when 'tib.alpha'
        tib = WritingSystem.get_by_code('tibt')
        phonetic = PhoneticSystem.get_by_code('thl.simple.transcrip')
        wylie = OrthographicSystem.get_by_code('thl.ext.wyl.translit')
      when 'new.alpha'
        deva = WritingSystem.get_by_code('deva')
        indo = OrthographicSystem.get_by_code('indo.standard.translit')
      end
      letters.each do |letter|
        letter_position = letter.position * 10000
        branches = letter.children.order(:position)
        branches.each do |branch|
          terms = branch.children.order(:position)
          terms.each do |term|
            position = letter_position + term.position
            case perspective_code
            when 'tib.alpha'
              tibetan_name = term.names.roots.where(writing_system: tib).first
              next if tibetan_name.nil?
              relation = tibetan_name.child_relations.where(orthographic_system: wylie).first
              wylie_name = relation&.child_node
              relation = tibetan_name.child_relations.where(phonetic_system: phonetic).first
              phonetic_name = relation&.child_node
              puts [position, term.fid, tibetan_name.name, wylie_name.nil? ? '' : wylie_name.name, phonetic_name.nil? ? '' : phonetic_name.name].join("\t")
            when 'new.alpha'
              devanagari_name = term.names.roots.where(writing_system: deva).first
              next if devanagari_name.nil?
              relation = devanagari_name.child_relations.where(orthographic_system: indo).first
              latin_name = relation&.child_node
              puts [position, term.fid, devanagari_name.name, latin_name.name].join("\t")
            end
          end
        end
      end
    end
  end
end
