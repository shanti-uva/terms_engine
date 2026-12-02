require 'kmaps_engine/import/feature_importation'

module TermsEngine
  class FeatureImportation < KmapsEngine::FeatureImportation
    attr_accessor :last_parent
    attr_accessor :perspective
    attr_accessor :main_names
    
    # Currently supported fields:
    # features.fid, features.old_pid, features.position, feature_names.delete, feature_names.is_primary.delete
    # features.transfer
    # i.feature_names.existing_name
    # i.feature_names.name, i.feature_names.position, i.feature_names.is_primary,
    # i.languages.code/name, i.writing_systems.code/name, i.alt_spelling_systems.code/name
    # i.phonetic_systems.code/name, i.orthographic_systems.code/name, BOTH DEPRECATED, INSTEAD USE: i.feature_name_relations.relationship.code
    # i.feature_name_relations.parent_node, i.feature_name_relations.is_translation, 
    # i.feature_name_relations.is_phonetic, i.feature_name_relations.is_orthographic, BOTH DEPRECATED AND USELESS
    # feature_relations.delete, feature_relations.delete.alpha, [i.]feature_relations.related_feature.fid or [i.]feature_relations.related_feature.name,
    # [i.]feature_relations.type.code, [i.]perspectives.code/name, feature_relations.replace
    # [i.]definitions.content, [i.]definitions.languages.code/name
    # [i].definitions.[j].model_sentence
    
    # Fields that accept time_units:
    # features, i.feature_names[.j]

    # time_units fields supported:
    # .time_units.[start.|end.]date, .time_units.[start.|end.]certainty_id, .time_units.season_id,
    # .time_units.calendar_id, .time_units.frequency_id

    # Fields that accept info_source:
    # [i.]feature_names[.j], [i.]definitions[.j], [i.]translations[.j]

    # info_source fields:
    # .info_source.id/code, info_source.note, info_source.title
    # When info source is a document: .info_source[.i].volume, info_source[.i].pages
    # When info source is an online resource: .info_source[.i].path, .info_source[.i].name

    # Fields that accept note:
    # [i.]feature_names[.j], [i.]feature_relations[.j], i.feature_geo_codes[.j], [i].definitions.[j], [i].kmaps.[j]
    

    # Note fields:
    # .note

    def do_feature_import(filename:, task_code:, perspective_code:, skip_main_names: false)
      puts "#{Time.now}: Starting importation."
      task = ImportationTask.find_by(task_code: task_code)
      task = ImportationTask.create(:task_code => task_code) if task.nil?
      self.last_parent = nil
      self.perspective = Perspective.get_by_code(perspective_code)
      self.log.debug { "#{Time.now}: Starting importation." }
      self.spreadsheet = task.spreadsheets.find_by(filename: filename)
      self.spreadsheet = task.spreadsheets.create(:filename => filename, :imported_at => Time.now) if self.spreadsheet.nil?
      interval = TermsEngine::ApplicationSettings.import_interval || 100
      rows = CSV.read(filename, headers: true, col_sep: "\t")
      current = 0
      total = rows.size
      ipc_reader, ipc_writer = IO.pipe('ASCII-8BIT')
      ipc_writer.set_encoding('ASCII-8BIT')
      puts "#{Time.now}: Processing features..."
      STDOUT.flush
      feature_ids_with_changes_accumulated = Array.new
      while current<total
        limit = current + interval
        limit = total if limit > total
        sid = Spawnling.new(kill: true) do
          begin
            self.log.debug { "#{Time.now}: Spawning sub-process #{Process.pid}." }
            ipc_reader.close
            feature_ids_with_changes = Array.new
            for i in current...limit
              row = rows[i]
              self.fields = row.to_hash.delete_if{ |key, value| value.blank? }
              self.get_main_names if !skip_main_names
              if self.fields['features.fid'].blank?
                self.infer_feature
                self.set_up_main_names_for_new_or_blank_feature if self.feature.nil? && !skip_main_names
                self.process_feature
              else
                next unless self.get_feature(current)
                is_blank = self.feature.is_blank?
                self.set_up_main_names_for_new_or_blank_feature if is_blank && !skip_main_names
                self.process_feature
                self.process_names(44) if !is_blank || skip_main_names
              end
              feature_ids_with_changes << self.feature.id
              self.process_etymologies(1)
              self.process_kmaps(5)
              process_definitions(87)
              process_translations(64)
              feature_ids_with_changes.concat(process_feature_relations(34))
              self.progress_bar(num: i, total: total, current: self.feature.pid)
              if self.fields.empty?
                self.log.debug { "#{Time.now}: #{self.feature.pid} processed." }
              else
                self.log.warn { "#{Time.now}: #{self.feature.pid}: the following fields have been ignored: #{self.fields.keys.join(', ')}" }
              end
            end
            ipc_hash = { bar: self.bar, num_errors: self.num_errors, valid_point: self.valid_point, changes: feature_ids_with_changes, last_parent_fid: self.last_parent&.fid }
            data = Marshal.dump(ipc_hash)
            ipc_writer.puts(data.length)
            ipc_writer.write(data)
            ipc_writer.flush
            ipc_writer.close
          rescue Exception => e
            STDOUT.flush
            self.log.fatal { "#{Time.now}: An error occured:" }
            self.log.fatal { e.message }
            self.log.fatal { e.backtrace.join("\n") }
          end
        end
        Spawnling.wait([sid])
        size = ipc_reader.gets
        data = ipc_reader.read(size.to_i)
        ipc_hash = Marshal.load(data)
        feature_ids_with_changes = ipc_hash[:changes]
        feature_ids_with_changes_accumulated.concat(feature_ids_with_changes)
        feature_ids_with_changes_accumulated.uniq!
        self.update_progress_bar(bar: ipc_hash[:bar], num_errors: ipc_hash[:num_errors], valid_point: ipc_hash[:valid_point])
        self.last_parent = Feature.get_by_fid(ipc_hash[:last_parent_fid]) if !ipc_hash[:last_parent_fid].nil?
        current = limit
      end
      ipc_writer.close
      puts "#{Time.now}: Reindexing changed features..."
      STDOUT.flush
      feature_ids_with_changes_accumulated.sort!
      feature_ids_with_changes_accumulated.each_index do |i|
        id = feature_ids_with_changes_accumulated[i]
        feature = Feature.find(id)
        feature.skip_update = false
        feature.queued_index(priority: Flare::IndexerJob::LOW)
        self.progress_bar(num: i, total: feature_ids_with_changes_accumulated.size, current: feature.pid)
        self.log.debug "#{Time.now}: Reindexed feature #{feature.fid}."
      end
      reposition_parent if !self.last_parent.nil?
      puts "#{Time.now}: Importation done."
    end
    
    def get_info_source(field_prefix)
      info_source = nil
      return nil if self.fields.keys.find{|k| !k.nil? && k.starts_with?("#{field_prefix}.info_source")}.nil?
      begin
        info_source_id = self.fields.delete("#{field_prefix}.info_source.id")
        if info_source_id.blank?
          info_source_code = self.fields.delete("#{field_prefix}.info_source.code")
          if info_source_code.blank?
            source_name = self.fields.delete("#{field_prefix}.info_source.oral.fullname")
            if source_name.blank?
              source_title = self.fields.delete("#{field_prefix}.info_source.title")
              if !source_title.blank?
                info_source = InfoSource.where(title: source_title).first
              end
            else
              info_source = OralSource.find_by_name(source_name)
              self.say "Oral source with name #{source_name} was not found." if info_source.nil?
            end
          else
            info_source = InfoSource.get_by_code(info_source_code)
            self.say "Info source with code #{info_source_code} was not found." if info_source.nil?
          end
        else
          info_source = ShantiIntegration::Source.find(info_source_id)
          self.say "Info source with Shanti Source ID #{info_source_id} was not found." if info_source.nil?
        end
      rescue Exception => e
        self.say e.to_s
      end
      return info_source
    end
    
    def get_main_names
      case self.perspective.code
      when 'tib.alpha'
        tibetan_str = nil
        wylie_str = nil
        phonetic_str = nil
        1.upto(3) do |i|
          name_tag = "#{i}.feature_names"
          name_str = self.fields.delete("#{name_tag}.name")
          writing_system_str = self.fields.delete("#{i}.writing_systems.code")
          relationship_system_str = self.fields.delete("#{i}.feature_name_relations.relationship.code")
          if writing_system_str=='tibt'
            tibetan_str = name_str.tibetan_cleanup if tibetan_str.blank?
          elsif relationship_system_str=='thl.ext.wyl.translit'
            wylie_str = name_str if wylie_str.blank?
          elsif relationship_system_str=='thl.simple.transcrip'
            phonetic_str = name_str if phonetic_str.blank?
          end
        end
        self.main_names = { tibetan: tibetan_str, wylie: wylie_str, phonetic: phonetic_str }
      when 'new.alpha'
        deva_str = nil
        latin_str = nil
        1.upto(2) do |i|
          name_tag = "#{i}.feature_names"
          name_str = self.fields.delete("#{name_tag}.name")
          writing_system_str = self.fields.delete("#{i}.writing_systems.code")
          relationship_system_str = self.fields.delete("#{i}.feature_name_relations.relationship.code")
          if writing_system_str=='deva'
            deva_str = name_str.strip if deva_str.blank?
          elsif relationship_system_str=='indo.standard.translit'
            latin_str = name_str.strip if latin_str.blank?
          end
        end
        self.main_names = { deva: deva_str, latin: latin_str }
      when 'nep.alpha'
        deva_str = nil
        latin_str = nil
        1.upto(2) do |i|
          name_tag = "#{i}.feature_names"
          name_str = self.fields.delete("#{name_tag}.name")
          writing_system_str = self.fields.delete("#{i}.writing_systems.code")
          relationship_system_str = self.fields.delete("#{i}.feature_name_relations.relationship.code")
          if writing_system_str=='deva'
            deva_str = name_str.strip if deva_str.blank?
          elsif relationship_system_str=='indo.standard.translit'
            latin_str = name_str.strip if latin_str.blank?
          end
        end
        self.main_names = { deva: deva_str, latin: latin_str }
      end
    end
    
    def set_up_main_names_for_new_or_blank_feature
      @relation_type ||= FeatureRelationType.get_by_code('heads')
      Rails.cache.delete("features/current_roots/#{self.perspective.id}")
      names_hash = self.main_names
      case self.perspective.code
      when 'tib.alpha'
        parent = TibetanTermsService.recursive_trunk_for(names_hash[:tibetan])
        if parent.ancestors_by_perspective(self.perspective).count != 2
          self.say "There is a problem for term: #{names_hash[:tibetan]} with calculated parent: #{parent.pid} in herarchy. Skipping term creation."
          return
        end
        attrs = { level_subject_id: Feature::BOD_EXPRESSION_SUBJECT_ID, tibetan: names_hash[:tibetan], wylie: names_hash[:wylie], phonetic: names_hash[:phonetic] }
        if self.feature.nil?
          self.feature = TibetanTermsService.add_term(**attrs)
        else
          attrs[:fid] = self.feature.fid
          TibetanTermsService.add_term(**attrs)
        end
        FeatureRelation.create!(child_node: self.feature, parent_node: parent, perspective: self.perspective, feature_relation_type: @relation_type)
        if self.last_parent.nil?
          self.last_parent = parent
        elsif self.last_parent != parent
          reposition_parent
          self.last_parent = parent
        end
      when 'new.alpha'
        parent = NewariTermsService.recursive_trunk_for(names_hash[:deva])
        if parent.ancestors_by_perspective(self.perspective).count != 2
          self.say "There is a problem for term: #{names_hash[:deva]} with calculated parent: #{parent.pid} in herarchy. Skipping term creation."
          return
        end
        attrs = { level_subject_id: Feature::NEW_EXPRESSION_SUBJECT_ID, deva: names_hash[:deva], latin: names_hash[:latin] }
        if self.feature.nil?
          self.feature = NewariTermsService.add_term(**attrs)
        else
          attrs[:fid] = self.feature.fid
          NewariTermsService.add_term(**attrs)
        end
        FeatureRelation.create!(child_node: self.feature, parent_node: parent, perspective: self.perspective, feature_relation_type: @relation_type)
        if self.last_parent.nil?
          self.last_parent = parent
        elsif self.last_parent != parent
          reposition_parent
          self.last_parent = parent
        end
      when 'nep.alpha'
        parent = NepaliTermsService.recursive_trunk_for(names_hash[:deva])
        if parent.ancestors_by_perspective(self.perspective).count != 2 #!= 2. First time only under letters
          self.say "There is a problem for term: #{names_hash[:deva]} with calculated parent: #{parent.pid} in herarchy. Skipping term creation."
          return
        end
        attrs = { level_subject_id: Feature::NEP_EXPRESSION_SUBJECT_ID, deva: names_hash[:deva], latin: names_hash[:latin] }
        if self.feature.nil?
          self.feature = NepaliTermsService.add_term(**attrs)
        else
          attrs[:fid] = self.feature.fid
          NepaliTermsService.add_term(**attrs)
        end
        FeatureRelation.create!(child_node: self.feature, parent_node: parent, perspective: self.perspective, feature_relation_type: @relation_type)
        if self.last_parent.nil?
          self.last_parent = parent
        elsif self.last_parent != parent
          reposition_parent
          self.last_parent = parent
        end
      end
    end
    
    def infer_feature
      names_hash = self.main_names
      case self.perspective.code
      when 'tib.alpha'
        self.feature = Feature.search_bod_expression(names_hash[:tibetan])
        if self.feature.nil?
          self.log.debug "Adding new term #{names_hash[:tibetan]}"
        end
      when 'new.alpha'
        self.feature = Feature.search_new_expression(names_hash[:deva])
        if self.feature.nil?
          self.log.debug "Adding new term #{names_hash[:deva]}"
        end
      when 'nep.alpha'
        self.feature = Feature.search_nep_expression(names_hash[:deva])
        if self.feature.nil?
          self.log.debug "Adding new term #{names_hash[:deva]}"
        end
      end
    end
    
    # Valid columns: features.position, features.transfer
    def process_feature
      super  # Calls KmapsEngine::FeatureImportation#process_feature
      new_fid = self.fields.delete('features.transfer')
      return if new_fid.blank?
      new_f = Feature.get_by_fid(new_fid)
      return if new_f.blank?
      new_f_id = new_f.id
      self.feature.definitions.update_all(feature_id: new_f_id)
      self.feature.non_phoneme_term_associations.each do |a|
        new_a = new_f.non_phoneme_term_associations.where(branch_id: a.branch_id, subject_id: a.subject_id).first
        if new_a.nil?
          a.update(feature_id: new_f_id)
        else
          a.citations.each do |c|
            new_c = new_a.citations.select{ |nc| nc.info_source == c.info_source }
            c.citable = new_a if new_c.nil?
          end
        end
      end
      self.feature.subject_term_associations.destroy_all
      self.feature.translation_equivalents.each do |t|
        new_t = new_f.translation_equivalents.where(content: t.content, language_id: t.language_id).first
        if new_t.nil?
          t.update(feature_id: new_f_id)
        else
          t.citations.each do |c|
            new_c = new_t.citations.select{ |nc| nc.info_source == c.info_source }
            c.citable = new_t if new_c.nil?
          end
        end
      end
      self.feature.translation_equivalents.reload.destroy_all
      self.feature.all_parent_relations.where.not(feature_relation_type_id: FeatureRelationType.hierarchy_ids).each do |r|
        new_r = new_f.all_parent_relations.where(parent_node_id: r.parent_node_id, feature_relation_type_id: r.feature_relation_type_id, perspective_id: r.perspective_id).first
        if new_r.nil?
          r.update(child_node_id: new_f_id)
        else
          r.citations.each do |c|
            new_c = new_r.citations.select{ |nc| nc.info_source == c.info_source }
            c.citable = new_r if new_c.nil?
          end
        end
      end
      self.feature.all_child_relations.each do |r|
        new_r = new_f.all_child_relations.where(child_node_id: r.child_node_id, feature_relation_type_id: r.feature_relation_type_id, perspective_id: r.perspective_id).first
        if new_r.nil?
          r.update(parent_node_id: new_f_id)
        else
          r.citations.each do |c|
            new_c = new_r.citations.select{ |nc| nc.info_source == c.info_source }
            c.citable = new_r if new_c.nil?
          end
        end
      end
      self.feature.all_parent_relations.reload.destroy_all
      self.feature.all_child_relations.reload.destroy_all
      self.feature.names.destroy_all
      self.feature.update(is_blank: true, is_public: false)
    end
    
    def reposition_parent
      self.log.debug { "#{Time.now}: Repositioning parent #{self.last_parent.fid}." }
      case self.perspective.code
      when 'tib.alpha'
        s = TibetanTermsService.new(self.last_parent)
      when 'new.alpha'
        s = NewariTermsService.new(self.last_parent)
      end
      s.reposition
    end
    
    # [i.]definitions:
    # id, delete, replace, content, language.code/name, etymology
    # kmaps.delete, [i].kmaps.id, [i].kmaps.id
    # Additionally, optional column "i.definition_relations.parent_node" can be
    # used to establish name i as child of name j by simply specifying the name number.
    # The parent name has to precede the child name. If a parent column is specified,
    def process_definitions(total)
      definitions = self.feature.definitions
      definition = Array.new(total)
      0.upto(total) do |i|
        prefix = i>0 ? "#{i}.definitions" : 'definitions'
        definition_id = self.fields.delete("#{prefix}.id")
        definition_content = self.fields.delete("#{prefix}.content")
        language = Language.get_by_code_or_name(self.fields.delete("#{prefix}.languages.code"), self.fields.delete("#{prefix}.languages.name"))
        info_source = self.get_info_source(prefix)
        if definition_id.blank?
          if !definition_content.blank?
            if definition_content.size>200
              def_begining = definition_content[0...200]
              def_begining = def_begining.split("\n").first
              def_with_tags = '<p>' + def_begining
              matches = definitions.where(["LEFT(content, #{def_begining.size}) = ? OR LEFT(content, #{def_with_tags.size}) = ?", def_begining, def_with_tags]) # find_by(content: definition_content)
            else
              def_with_tags = '<p>' + definition_content + '</p>'
              matches = definitions.where(["content = ? OR content = ?", definition_content, def_with_tags]) #find_by(content: definition_content)
            end
            definition[i] = matches.select do |d|
              citation = d.citations.order(:created_at).first
              !citation.nil? && info_source==citation.info_source && d.language == language
            end.first
          end
        else
          begin
            definition[i] = definitions.find(definition_id.to_i)
          rescue ActiveRecord::RecordNotFound
            self.say "Definition #{definition_id} not found for feature #{self.feature.pid}."
            definition[i] = nil
            next
          end
        end
        if definition[i].nil?
          if !definition_content.blank?
            position = definitions.maximum(:position)
            position = position.nil? ? 1 : position + 1
            attributes = {content: definition_content, is_public: true, position: position}
            attributes[:language_id] = language.id if !language.nil?
            if language.nil?
              self.say "Language needed to create definition for feature #{self.feature.pid}."
              definition[i] = nil
            else
              definition[i] = definitions.create(attributes)
              self.spreadsheet.imports.create(item: definition[i]) if definition[i].imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
            end
          end
          next if definition[i].nil?
        else
          delete_definitions_str = self.fields.delete("#{prefix}.delete")
          if !delete_definitions_str.blank? && delete_definitions_str.downcase == 'yes'
            definition[i].destroy
            next
          end
          replace_definitions_str = self.fields.delete("#{prefix}.replace")
          if !replace_definitions_str.blank? && replace_definitions_str.downcase == 'yes' && !definition_content.blank?
            definition[i].update_attribute(:content, definition_content)
            next
          end
        end
        self.process_model_sentences(definition[i], prefix, 4)
        definition_subject_associations = definition[i].definition_subject_associations
        etymologies = definition[i].etymologies
        delete_kmaps = self.fields.delete("#{prefix}.kmaps.delete")
        definition_subject_associations.clear if !delete_kmaps.blank? && delete_kmaps.downcase == 'yes'
        0.upto(5) do |j|
          def_prefix = j==0 ? prefix : "#{prefix}.#{j}"
          # handle notes
          self.add_note(def_prefix, definition[i])
          # handle kmaps
          kmap_prefix = "#{def_prefix}.kmaps"
          kmap_str = self.fields.delete("#{kmap_prefix}.id")
          if !kmap_str.blank?
            kmap = SubjectsIntegration::Feature.find(kmap_str.scan(/\d+/).first.to_i)
            if kmap.nil?
              self.say "Could find kmap #{kmap_str} for term #{self.feature.pid}."
            else
              conditions = { subject_id: kmap.id, branch_id: kmap.parents.first.id }
              definition_subject_association = definition_subject_associations.find_by(conditions)
              if definition_subject_association.nil?
                definition_subject_association = definition_subject_associations.create(conditions)
                if definition_subject_association.id.nil?
                  self.say "Couldn't create the association between subject kmap #{kmap_str} and definition #{j} for term #{self.feature.pid}."
                else
                  self.spreadsheet.imports.create(item: definition_subject_association) if definition_subject_association.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
                end
              end
            end
          end
          # handle etymologies
          etymology_content = self.fields.delete("#{def_prefix}.etymology")
          if !etymology_content.blank?
            conditions = { content: etymology_content }
            etymology = etymologies.find_by(conditions)
            if etymology.nil?
              etymology = etymologies.create(conditions)
              if etymology.id.nil?
                self.say "Couldn't create the etymology #{etymology_content} under definition #{j} for term #{self.feature.pid}."
              else
                self.spreadsheet.imports.create(item: etymology) if etymology.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
              end
            end
          end
        end
        self.process_info_source(prefix, definition[i], info_source)
        #info_sources.each{ |prefix, info_source| self.process_info_source(prefix, definition[i], info_source) }
        parent_node_str = self.fields.delete("#{i}.definition_relations.parent_node")
        if !parent_node_str.blank?
          parent_position = parent_node_str.to_i
          parent_node = definition[parent_position]
          if parent_node.nil?
            self.say "Parent definition #{parent_position} of definition #{i} for feature #{self.feature.pid} not found."
          else
            relation = definition[i].parent_relations.find_by(parent_node_id: parent_node.id)
            if relation.nil?
              relation = definition[i].parent_relations.create(parent_node_id: parent_node.id)
              self.say "Relation between definitions #{i} and #{parent_position} for feature #{self.feature.pid} could not be saved." if relation.nil?
            end
          end
        end
      end
    end
    
    # [i.]translations:
    # content, language.code/name
    def process_translations(total)
      translations = self.feature.translation_equivalents
      definition = Array.new(total)
      0.upto(total) do |i|
        prefix = i>0 ? "#{i}.translations" : 'translations'
        translation_content = self.fields.delete("#{prefix}.content")
        if !translation_content.blank?
          info_sources = {}
          0.upto(4) do |j|
            info_prefix = j==0 ? prefix : "#{prefix}.#{j}"
            info_source = self.get_info_source(info_prefix)
            info_sources[info_prefix] = info_source if !info_source.nil?
          end
          translation_content.strip!
          next if translation_content.blank?
          language = Language.get_by_code_or_name(self.fields.delete("#{prefix}.languages.code"), self.fields.delete("#{prefix}.languages.name"))
          attributes = { content: translation_content }
          attributes[:language_id] = language.id if !language.nil?
          translation = translations.where(attributes).first
          if translation.nil?
            if language.nil?
              self.say "Language needed to create a translation for feature #{self.feature.pid}."
              translation = nil
            else
              translation = translations.create(attributes)
            end
          end
          if !translation.nil?
            self.spreadsheet.imports.create(item: translation) if translation.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
            info_sources.each{ |prefix, info_source| self.process_info_source(prefix, translation, info_source) }
          end
        end
      end
    end
    
    # [i].definitions.[j].model_sentence:
    # content, translation.content, translation.language.code
    def process_model_sentences(definition, prefix, n)
      sentences = definition.model_sentences
      0.upto(n) do |j|
        sentence_prefix = j>0 ? "#{prefix}.#{j}.model_sentences" : "#{prefix}.model_sentences"
        sentence_content = self.fields.delete("#{sentence_prefix}.content")
        if !sentence_content.blank?
          sentence_html = "<p>#{sentence_content.strip}</p>"
          conditions = {content: sentence_html}
          sentence = sentences.find_by(conditions)
          if sentence.nil?
            sentence = sentences.create(conditions)
            if sentence.id.nil?
              self.say "Sentence #{sentence_content} not saved for definition #{definition.id}.- #{sentence.errors.messages}"
              next
            else
              translation_prefix = "#{sentence_prefix}.translation"
              translation_content = self.fields.delete("#{translation_prefix}.content")
              language_code = self.fields.delete("#{translation_prefix}.language.code")
              if !translation_content.blank?
                if language_code.blank?
                  self.say "Missing language for sentence translation #{translation_content}."
                else
                  language = Language.get_by_code(language_code)
                  if language.nil?
                    self.say "Language #{language_code} for sentence translation #{translation_content} not found."
                  else
                    translation = sentence.translations.create(content: translation_content, language_id: language.id)
                    if translation.id.nil?
                      self.say "Translation #{translation_content} for sentence #{sentence_content} not saved for definition #{definition.id}.- #{translation.errors.messages}"
                    else
                      self.spreadsheet.imports.create(item: translation) if translation.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
                    end
                  end
                end
              end
              self.spreadsheet.imports.create(item: sentence) if sentence.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
            end
          else
            self.say "Sentence #{sentence_content} already imported for definition #{definition.id}."
          end
        end
      end
    end
    
    # kmaps.delele (branch_id of subject_ids to be deleted), [i].kmaps.id
    # Supports citations, notes and dates
    def process_kmaps(n)
      # Now deal with i.kmaps.id
      delete_kmaps = self.fields.delete('kmaps.delete')
      subject_term_associations = self.feature.subject_term_associations
      if !delete_kmaps.blank?
        branch_id = delete_kmaps.scan(/\d+/).first.to_i
        if branch_id>0
          to_be_deleted = subject_term_associations.where(branch_id: branch_id).delete_all
        end
      end
      1.upto(n) do |i|
        kmap_prefix = "#{i}.kmaps"
        kmap_str = self.fields.delete("#{kmap_prefix}.id")
        next if kmap_str.blank?
        kmap = SubjectsIntegration::Feature.find(kmap_str.scan(/\d+/).first.to_i)
        if kmap.nil?
          self.say "Could find kmap #{kmap_str} for term #{self.feature.pid}."
          next
        end
        conditions = { subject_id: kmap.id, branch_id: kmap.parents.first.id }
        subject_term_association = subject_term_associations.find_by(conditions)
        if subject_term_association.nil?
          subject_term_association = subject_term_associations.create(conditions)
          if subject_term_association.nil?
            self.say "Could create the association between subject kmap #{kmap_str} and term #{self.feature.pid}."
            next
          end
          self.spreadsheet.imports.create(item: subject_term_association) if subject_term_association.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
        end
        0.upto(3) do |j|
          prefix = j==0 ? kmap_prefix : "#{kmap_prefix}.#{j}"
          self.add_date(prefix, subject_term_association)
          self.add_note(prefix, subject_term_association)
          self.add_info_source(prefix, subject_term_association)
        end
      end
    end
    
    def process_etymologies(n)
      etymologies = self.feature.etymologies
      0.upto(n) do |i|
        prefix = i==0 ? "etymologies" : "etymologies.#{i}"
        etymology_content = self.fields.delete("#{prefix}.content")
        next if etymology_content.blank?
        conditions = { content: etymology_content }
        etymology = etymologies.find_by(conditions)
        next if !etymology.nil?
        etymology = etymologies.create(conditions)
        if etymology.id.nil?
          self.say "Couldn't create the etymology #{etymology_content} for term #{self.feature.pid}."
          next
        end
        self.spreadsheet.imports.create(item: etymology) if etymology.imports.find_by(spreadsheet_id: self.spreadsheet.id).nil?
        0.upto(3) do |j|
          info_prefix = j==0 ? prefix : "#{prefix}.#{j}"
          self.add_info_source(info_prefix, etymology)
        end
      end
    end
  end
end
