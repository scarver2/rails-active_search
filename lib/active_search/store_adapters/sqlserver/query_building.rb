module ActiveSearch
  module StoreAdapters
    class Sqlserver
      module QueryBuilding # :nodoc: all
        private
          def collection_overlap_sql(scope, column, values)
            return "1 = 0" if values.empty?

            placeholders = ([ "?" ] * values.size).join(", ")
            scope.model.sanitize_sql_array([
              "EXISTS (SELECT 1 FROM OPENJSON(#{column}) WHERE [value] IN (#{placeholders}))",
              *values.map(&:to_s)
            ])
          end

          def collection_range_sql(scope, column, range, numeric)
            low, high, exclusive = range_bounds(range)
            value = numeric ? "TRY_CONVERT(bigint, [value])" : "[value]"
            tests = []
            tests << scope.model.sanitize_sql_array([ "#{value} >= ?", low ]) unless low.nil?
            tests << scope.model.sanitize_sql_array([ "#{value} #{exclusive ? '<' : '<='} ?", high ]) unless high.nil?
            return "1 = 1" if tests.empty?

            "EXISTS (SELECT 1 FROM OPENJSON(#{column}) WHERE #{tests.join(' AND ')})"
          end

          def apply_search(model, query_context, index, routing:)
            connection, fulltext_index, stopwords = translating_errors do
              database = model.connection
              details = fulltext_index_details(database, model.table_name)
              [ database, details, fulltext_stopwords(database, details) ]
            end
            table = connection.quote_table_name(model.table_name)
            columns = query_context.fields.map { |field| connection.quote_column_name(field) }
            column_list = columns.one? ? columns.first : "(#{columns.join(', ')})"
            sanitized_query = sanitize_contains_query(query_context.query.to_s, stopwords: stopwords)
            return model.none.select(Arel.sql(id_select_sql(model, index)), "0 AS score") if sanitized_query.blank?

            search = connection.quote(sanitized_query)
            fulltext = "CONTAINSTABLE(#{table}, #{column_list}, #{search}) AS [active_search_fts]"
            key = connection.quote_column_name(fulltext_index.fetch("key_column"))

            model
              .select(Arel.sql(id_select_sql(model, index)), "[active_search_fts].[RANK] AS score")
              .joins("INNER JOIN #{fulltext} ON #{table}.#{key} = [active_search_fts].[KEY]")
          end

          def fulltext_index_details(connection, table)
            details = connection.select_one(<<~SQL.squish)
              SELECT columns.name AS key_column, fulltext_indexes.stoplist_id,
                indexing_language.language_id
              FROM sys.fulltext_indexes AS fulltext_indexes
              INNER JOIN sys.index_columns AS key_columns
                ON key_columns.object_id = fulltext_indexes.object_id
               AND key_columns.index_id = fulltext_indexes.unique_index_id
               AND key_columns.key_ordinal = 1
              INNER JOIN sys.columns AS columns
                ON columns.object_id = key_columns.object_id
               AND columns.column_id = key_columns.column_id
              OUTER APPLY (
                SELECT CASE WHEN MIN(language_id) = MAX(language_id) THEN MIN(language_id) END AS language_id
                FROM sys.fulltext_index_columns
                WHERE object_id = fulltext_indexes.object_id
              ) AS indexing_language
              WHERE fulltext_indexes.object_id = OBJECT_ID(#{connection.quote(table)})
            SQL

            details || raise(AdapterError, "No SQL Server full-text key found for #{table}")
          end

          # SQL Server has no boolean scalar type, so COALESCE(predicate, false) is invalid SQL.
          # CASE preserves Active Search's rule that a rejected predicate which evaluates to NULL
          # is treated as false and therefore keeps the document.
          def apply_not_filter(scope, field, value)
            ast = scope.klass.all.where(field => value).where_clause.ast
            apply_nullable_negation(scope, ast)
          end

          def apply_not_group(scope, group, definition)
            branches = group.branches.map do |branch|
              branch.reduce(scope.klass.all) { |s, condition| apply_positive(s, condition, definition) }
            end

            apply_nullable_negation(scope, branches.reduce { |a, b| a.or(b) }.where_clause.ast)
          end

          # Active Search does not expose SQL Server's full CONTAINS grammar. Quoting each plain
          # term keeps operators and punctuation as data, while preserving a balanced user phrase.
          def sanitize_contains_query(query, stopwords: {})
            terms = []
            remaining = query.dup

            while remaining.present?
              if (phrase = remaining.match(/\A"([^"]*)"/))
                term = phrase[1]
                terms << quote_contains_term(term) if searchable_contains_term?(term, stopwords)
                remaining = phrase.post_match
              elsif (word = remaining.match(/\A(\S+)/))
                term = word[1].delete('"').sub(/\A[+\-~<>]+/, "")
                terms << quote_contains_term(term) if searchable_contains_term?(term, stopwords)
                remaining = word.post_match
              else
                remaining = remaining.lstrip
              end
            end

            terms.join(" AND ")
          end

          # Check operands for words without changing the spelling or order of a retained phrase.
          # SQL Server's parser DMV requires catalog-creation permission, so avoid it at runtime.
          def searchable_contains_term?(term, stopwords)
            term.scan(/[[:alnum:]\p{M}]+(?:['’][[:alnum:]\p{M}]+)*/).any? do |word|
              !stopwords.key?(word.downcase)
            end
          end

          def fulltext_stopwords(connection, fulltext_index)
            stoplist_id = fulltext_index.fetch("stoplist_id")
            language_id = fulltext_index.fetch("language_id")

            # A disabled stoplist indexes every word. For a multilingual index, keep the
            # query intact rather than stripping terms based on a different column's language.
            return {} if stoplist_id.nil? || language_id.nil?

            words = if stoplist_id.to_i.zero?
              connection.select_values(<<~SQL.squish)
                SELECT stopword FROM sys.fulltext_system_stopwords WHERE language_id = #{language_id.to_i}
              SQL
            else
              connection.select_values(<<~SQL.squish)
                SELECT stopword FROM sys.fulltext_stopwords
                WHERE stoplist_id = #{stoplist_id.to_i} AND language_id = #{language_id.to_i}
              SQL
            end
            words.map(&:downcase).index_with(true)
          end

          def quote_contains_term(term)
            %("#{term.gsub('"', '""')}")
          end

          def apply_nullable_negation(scope, predicate)
            expression = Arel::Nodes::Case.new
              .when(predicate).then(Arel::Nodes.build_quoted(1))
              .else(Arel::Nodes.build_quoted(0))

            scope.where(expression.eq(0))
          end
      end
    end
  end
end
