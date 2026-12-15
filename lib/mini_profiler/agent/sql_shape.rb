# frozen_string_literal: true

require "strscan"

module Rack
  class MiniProfiler
    module Agent
      # A lexer, not a SQL parser. Only retain normalized tokens, never the input.
      class SqlShape
        COMMANDS = %w[
          SELECT
          WITH
          INSERT
          UPDATE
          DELETE
          MERGE
          VALUES
          BEGIN
          COMMIT
          ROLLBACK
          SAVEPOINT
          RELEASE
          SET
          SHOW
          PRAGMA
          EXPLAIN
        ].freeze
        KEYWORDS =
          (
            COMMANDS +
              %w[
                FROM
                WHERE
                AND
                OR
                NOT
                IN
                IS
                NULL
                AS
                ON
                JOIN
                LEFT
                RIGHT
                INNER
                OUTER
                FULL
                CROSS
                USING
                INTO
                DISTINCT
                ALL
                UNION
                GROUP
                BY
                HAVING
                ORDER
                ASC
                DESC
                LIMIT
                OFFSET
                RETURNING
                LIKE
                ILIKE
                BETWEEN
                EXISTS
                CASE
                WHEN
                THEN
                ELSE
                END
                FOR
                TO
                RECURSIVE
              ]
          ).freeze
        BEFORE_PAREN = %w[
          SELECT
          FROM
          WHERE
          AND
          OR
          NOT
          IN
          AS
          ON
          VALUES
          EXISTS
          BY
          WHEN
          THEN
          ELSE
          DISTINCT
          UNION
          ALL
          WITH
          RETURNING
        ].freeze

        attr_reader :key, :arities

        def self.parse(sql, only: nil)
          scanner = StringScanner.new(sql)
          tokens = []
          depth = 0
          command = nil
          until scanner.eos?
            next if scanner.skip(/\s+|--[^\r\n]*/)
            if scanner.skip(%r{/\*})
              # Nested and executable comments differ between dialects.
              if scanner.check(/!/) || !scanner.skip_until(%r{/\*|\*/}) || scanner.matched != "*/"
                return
              end
              next
            end
            return if tokens.last == ";"

            token = read_token(scanner, tokens)
            return unless token
            if token == "("
              depth += 1
            elsif token == ")"
              depth -= 1
              return if depth < 0
            elsif token == ";"
              return if depth.nonzero?
            elsif !command
              command = token if COMMANDS.include?(token)
              return unless command
              return if only && command != only
            end
            tokens << token
          end
          tokens.pop if tokens.last == ";"
          new(tokens) if command && depth.zero?
        end

        def self.read_token(scanner, tokens)
          # Consume doubled delimiters atomically. Backslash escapes depend on
          # connection settings; never guess where such a string ends.
          if scanner.skip(/[eEnNxXbB]?'(?:[^'\\]++|'')*+'/)
            "?"
          elsif (delimiter = scanner.scan(/\$(?:[a-zA-Z_]\w*)?\$/))
            close = scanner.string.byteindex(delimiter, scanner.pos)
            return unless close
            scanner.pos = close + delimiter.bytesize
            "?"
          elsif scanner.skip(/\$\d++(?![\w$])|:\w+|\?/)
            "?"
          elsif scanner.skip(/(?:\d++(?:\.\d*+)?|\.\d++)(?:[eE][+-]?\d++)?+(?![\w$.])/)
            # Fold unary signs without dropping binary addition/subtraction.
            if %w[+ -].include?(tokens.last) &&
                 %w[( , = <> != < > <= >= SELECT BETWEEN AND].include?(tokens[-2])
              tokens.pop
            end
            "?"
          elsif (word = scanner.scan(/[a-zA-Z_][\w$]*/))
            upper = word.upcase
            if %w[TRUE FALSE NULL].include?(upper)
              if upper == "NULL" && (tokens.last == "IS" || tokens.last(2) == %w[IS NOT])
                return "NULL"
              end
              "?"
            else
              KEYWORDS.include?(upper) ? upper : word
            end
          else
            scanner.scan(/"(?:[^"\\[:cntrl:]]|"")*+"|`(?:[^`\\[:cntrl:]]|``)*+`/) ||
              scanner.scan(%r{::|<>|!=|<=|>=|\|\||->>?|[(),.;=<>+*/%\-]})
          end
        end
        private_class_method :read_token

        def initialize(tokens)
          @arities = []
          @tokens = []
          i = 0
          while i < tokens.size
            @tokens << tokens[i]
            i += 1
            next unless @tokens.last == "IN" && tokens[i] == "(" && tokens[i + 1] == "?"

            stop = i + 2
            stop += 2 while tokens[stop] == "," && tokens[stop + 1] == "?"
            next unless tokens[stop] == ")"

            # Integer tokens refer to ranges by position, even if a projection
            # containing an earlier list is omitted from the label.
            @tokens.push("(", @arities.size, ")")
            @arities << (stop - i) / 2
            i = stop + 1
          end
          @key = render(@tokens.map { |token| Integer === token ? "?" : token })
        end

        def label(ranges, compact:)
          tokens =
            @tokens.map do |token|
              if Integer === token
                min, max = ranges.fetch(token)
                min == max ? "?×#{min}" : "?×#{min}–#{max}"
              else
                token.match?(/\A["`][a-zA-Z_]\w*["`]\z/) ? token[1...-1] : token
              end
            end
          render(compact ? compact_projections(tokens) : tokens)
        end

        private

        def compact_projections(tokens)
          depth = 0
          starts = {}
          output = []
          @tokens.each_with_index do |token, i|
            case token
            when "("
              depth += 1
            when ")"
              starts.delete(depth)
              depth -= 1
            when "SELECT"
              starts[depth] = output.size + 1
            when "FROM"
              start = starts.delete(depth)
              if start && wide?(output, start)
                output.slice!(start..)
                output << "…"
              end
            end
            output << tokens[i]
          end
          output
        end

        def wide?(tokens, start)
          return true if tokens.size - start > 64
          projection = tokens[start..]
          projection.count(",") >= 3 || projection.sum(&:bytesize) > 64
        end

        def render(tokens)
          result = +""
          previous = nil
          tokens.each do |token|
            result << " " if previous && space_between?(previous, token)
            result << token
            previous = token
          end
          result
        end

        def space_between?(previous, token)
          return false if %w[. :: , )].include?(token) || %w[. :: (].include?(previous)
          return true unless token == "(" && previous.match?(/[\w"`]\z/)
          BEFORE_PAREN.include?(previous)
        end
      end
    end
  end
end
