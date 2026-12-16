# frozen_string_literal: true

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

        COMMAND_SET = COMMANDS.to_h { |k| [k, true] }.freeze
        KEYWORD_SET = KEYWORDS.to_h { |k| [k, true] }.freeze
        BEFORE_PAREN_SET = BEFORE_PAREN.to_h { |k| [k, true] }.freeze
        UNARY_PREV_SET = %w[( , = <> != < > <= >= SELECT BETWEEN AND].to_h { |k| [k, true] }.freeze
        NO_SPACE_BEFORE = %w[. :: , )].to_h { |k| [k, true] }.freeze
        NO_SPACE_AFTER = %w[. :: (].to_h { |k| [k, true] }.freeze
        KEYWORD_MAP =
          KEYWORDS
            .each_with_object({}) do |kw, map|
              next if kw == "NULL"
              map[kw] = kw
              map[kw.downcase] = kw
            end
            .freeze
        MIN_KEYWORD_BYTESIZE = (KEYWORDS + %w[TRUE FALSE]).map(&:bytesize).min
        MAX_KEYWORD_BYTESIZE = (KEYWORDS + %w[TRUE FALSE]).map(&:bytesize).max
        SIMPLE_QUOTED_IDENT = /\A["`][a-zA-Z_]\w*["`]\z/

        SPACE_BYTE =
          Array.new(256, false).tap { |t| [9, 10, 11, 12, 13, 32].each { |b| t[b] = true } }.freeze
        ALPHA_BYTE =
          Array
            .new(256, false)
            .tap do |t|
              (65..90).each { |b| t[b] = true }
              (97..122).each { |b| t[b] = true }
              t[95] = true
            end
            .freeze
        WORD_BYTE = ALPHA_BYTE.dup.tap { |t| (48..57).each { |b| t[b] = true } }.freeze
        IDENT_BYTE = WORD_BYTE.dup.tap { |t| t[36] = true }.freeze
        NUM_TAIL_FORBIDDEN = IDENT_BYTE.dup.tap { |t| t[46] = true }.freeze
        PAREN_ATTACH_BYTE =
          WORD_BYTE
            .dup
            .tap do |t|
              t[34] = true
              t[96] = true
            end
            .freeze
        STR_PREFIX_BYTE =
          Array.new(256, false).tap { |t| "eEnNxXbB".each_byte { |b| t[b] = true } }.freeze
        DQ_SAFE_BYTE =
          Array
            .new(256, false)
            .tap do |t|
              (32..126).each { |b| t[b] = true }
              t[34] = false
              t[92] = false
            end
            .freeze
        BT_SAFE_BYTE =
          Array
            .new(256, false)
            .tap do |t|
              (32..126).each { |b| t[b] = true }
              t[96] = false
              t[92] = false
            end
            .freeze

        attr_reader :key, :arities

        def self.parse(sql, only: nil)
          enc = sql.encoding
          if enc == Encoding::UTF_8 || enc == Encoding::US_ASCII
            return unless sql.valid_encoding?
          elsif enc == Encoding::BINARY
            sql = sql.dup.force_encoding(Encoding::UTF_8)
            return unless sql.valid_encoding?
          else
            return unless sql.valid_encoding?
            begin
              sql = sql.encode(Encoding::UTF_8)
            rescue EncodingError
              return
            end
          end

          len = sql.bytesize
          pos = 0
          tokens = []
          depth = 0
          command = nil
          no_backslash = nil

          while pos < len
            b = sql.getbyte(pos)
            if SPACE_BYTE[b]
              pos += 1
              pos += 1 while pos < len && SPACE_BYTE[sql.getbyte(pos)]
              next
            end

            if b == 45 && sql.getbyte(pos + 1) == 45 # --
              pos += 2
              while pos < len
                c = sql.getbyte(pos)
                break if c == 10 || c == 13
                pos += 1
              end
              next
            end

            if b == 47 && sql.getbyte(pos + 1) == 42 # /*
              pos += 2
              # Nested and executable comments differ between dialects.
              return if sql.getbyte(pos) == 33 # !
              close = sql.byteindex("*/", pos)
              return unless close
              return if close > pos && sql.byteslice(pos, close - pos + 1).include?("/*")
              pos = close + 2
              next
            end

            return if tokens[-1] == ";"

            if ALPHA_BYTE[b]
              if STR_PREFIX_BYTE[b] && sql.getbyte(pos + 1) == 39 # e'...' etc.
                no_backslash = !sql.include?("\\") if no_backslash.nil?
                pos = scan_single_quoted(sql, pos + 2, no_backslash)
                return unless pos
                token = "?"
              else
                i = pos + 1
                i += 1 while i < len && IDENT_BYTE[sql.getbyte(i)]
                wlen = i - pos
                word = sql.byteslice(pos, wlen)
                pos = i
                if wlen >= MIN_KEYWORD_BYTESIZE && wlen <= MAX_KEYWORD_BYTESIZE
                  if (mapped = KEYWORD_MAP[word])
                    token = mapped
                  else
                    upper = word.upcase
                    token =
                      if upper == "NULL"
                        if tokens[-1] == "IS" || (tokens[-1] == "NOT" && tokens[-2] == "IS")
                          "NULL"
                        else
                          "?"
                        end
                      elsif upper == "TRUE" || upper == "FALSE"
                        "?"
                      else
                        KEYWORD_MAP[upper] || word
                      end
                  end
                else
                  token = word
                end
              end
            elsif b == 34 # "
              i = pos + 1
              i += 1 while i < len && DQ_SAFE_BYTE[sql.getbyte(i)]
              if i < len && sql.getbyte(i) == 34 && sql.getbyte(i + 1) != 34
                token = sql.byteslice(pos, i - pos + 1)
                pos = i + 1
              else
                token, pos = scan_quoted_ident(sql, pos, i, len, 34, DQ_SAFE_BYTE)
                return unless token
              end
            elsif b >= 48 && b <= 57 # 0-9
              i = pos + 1
              i += 1 while i < len && (c = sql.getbyte(i)) >= 48 && c <= 57
              if i < len && NUM_TAIL_FORBIDDEN[sql.getbyte(i)]
                pos = scan_number_rest(sql, i, len)
                return unless pos
              else
                pos = i
              end
              # Fold unary signs without dropping binary addition/subtraction.
              last = tokens[-1]
              tokens.pop if (last == "+" || last == "-") && UNARY_PREV_SET[tokens[-2]]
              token = "?"
            elsif b == 39 # '
              # Consume doubled delimiters atomically. Backslash escapes depend on
              # connection settings; never guess where such a string ends.
              no_backslash = !sql.include?("\\") if no_backslash.nil?
              pos = scan_single_quoted(sql, pos + 1, no_backslash)
              return unless pos
              token = "?"
            else
              case b
              when 40 # (
                depth += 1
                pos += 1
                tokens << "("
                next
              when 41 # )
                depth -= 1
                return if depth < 0
                pos += 1
                tokens << ")"
                next
              when 44 # ,
                token = ","
                pos += 1
              when 46 # .
                n = sql.getbyte(pos + 1)
                if n && n >= 48 && n <= 57 && (next_pos = scan_dot_number(sql, pos + 2, len))
                  pos = next_pos
                  last = tokens[-1]
                  tokens.pop if (last == "+" || last == "-") && UNARY_PREV_SET[tokens[-2]]
                  token = "?"
                else
                  token = "."
                  pos += 1
                end
              when 61 # =
                token = "="
                pos += 1
              when 63 # ?
                token = "?"
                pos += 1
              when 59 # ;
                return if depth.nonzero?
                pos += 1
                tokens << ";"
                next
              when 42 # *
                token = "*"
                pos += 1
              when 36 # $
                n = sql.getbyte(pos + 1)
                if n == 36 # $$
                  close = sql.byteindex("$$", pos + 2)
                  return unless close
                  pos = close + 2
                  token = "?"
                elsif n && n >= 48 && n <= 57 # $123
                  i = pos + 2
                  i += 1 while i < len && (c = sql.getbyte(i)) >= 48 && c <= 57
                  after = sql.getbyte(i)
                  return if after && IDENT_BYTE[after]
                  pos = i
                  token = "?"
                elsif n && ALPHA_BYTE[n] # $tag$
                  i = pos + 2
                  i += 1 while i < len && WORD_BYTE[sql.getbyte(i)]
                  return unless sql.getbyte(i) == 36
                  delimiter = sql.byteslice(pos, i - pos + 1)
                  close = sql.byteindex(delimiter, i + 1)
                  return unless close
                  pos = close + delimiter.bytesize
                  token = "?"
                else
                  return
                end
              when 58 # :
                n = sql.getbyte(pos + 1)
                if n == 58 # ::
                  token = "::"
                  pos += 2
                elsif n && WORD_BYTE[n] # :param
                  i = pos + 2
                  i += 1 while i < len && WORD_BYTE[sql.getbyte(i)]
                  pos = i
                  token = "?"
                else
                  return
                end
              when 45 # - (-- already handled)
                if sql.getbyte(pos + 1) == 62 # >
                  if sql.getbyte(pos + 2) == 62 # >>
                    token = "->>"
                    pos += 3
                  else
                    token = "->"
                    pos += 2
                  end
                else
                  token = "-"
                  pos += 1
                end
              when 60 # <
                n = sql.getbyte(pos + 1)
                if n == 62 # <>
                  token = "<>"
                  pos += 2
                elsif n == 61 # <=
                  token = "<="
                  pos += 2
                else
                  token = "<"
                  pos += 1
                end
              when 62 # >
                if sql.getbyte(pos + 1) == 61 # >=
                  token = ">="
                  pos += 2
                else
                  token = ">"
                  pos += 1
                end
              when 33 # !
                return unless sql.getbyte(pos + 1) == 61
                token = "!="
                pos += 2
              when 124 # |
                return unless sql.getbyte(pos + 1) == 124
                token = "||"
                pos += 2
              when 43 # +
                token = "+"
                pos += 1
              when 47 # / (/* already handled)
                token = "/"
                pos += 1
              when 37 # %
                token = "%"
                pos += 1
              when 96 # `
                i = pos + 1
                i += 1 while i < len && BT_SAFE_BYTE[sql.getbyte(i)]
                if i < len && sql.getbyte(i) == 96 && sql.getbyte(i + 1) != 96
                  token = sql.byteslice(pos, i - pos + 1)
                  pos = i + 1
                else
                  token, pos = scan_quoted_ident(sql, pos, i, len, 96, BT_SAFE_BYTE)
                  return unless token
                end
              else
                return
              end
            end

            unless command
              command = token if COMMAND_SET[token]
              return unless command
              return if only && command != only
            end
            tokens << token
          end
          tokens.pop if tokens[-1] == ";"
          new(tokens) if command && depth.zero?
        end

        def self.scan_quoted_ident(sql, start, i, len, quote, safe_byte)
          while i < len
            i += 1 while i < len && safe_byte[sql.getbyte(i)]
            return if i >= len
            c = sql.getbyte(i)
            if c == quote
              if sql.getbyte(i + 1) == quote
                i += 2
              else
                return sql.byteslice(start, i - start + 1), i + 1
              end
            elsif c < 32 || c == 92 || c == 127
              return
            elsif c == 0xC2 && sql.encoding == Encoding::UTF_8 && (nc = sql.getbyte(i + 1)) &&
                  nc >= 0x80 && nc <= 0x9F
              return
            else
              i += 1
            end
          end
          nil
        end
        private_class_method :scan_quoted_ident

        def self.scan_single_quoted(sql, i, no_backslash)
          loop do
            close = sql.byteindex("'", i)
            return unless close
            return if !no_backslash && close > i && sql.byteslice(i, close - i).include?("\\")
            return close + 1 unless sql.getbyte(close + 1) == 39
            i = close + 2
          end
        end
        private_class_method :scan_single_quoted

        def self.scan_number_rest(sql, i, len)
          if sql.getbyte(i) == 46 # .
            i += 1
            i += 1 while i < len && (c = sql.getbyte(i)) >= 48 && c <= 57
          end
          scan_exponent_and_tail(sql, i, len)
        end
        private_class_method :scan_number_rest

        def self.scan_dot_number(sql, i, len)
          i += 1 while i < len && (c = sql.getbyte(i)) >= 48 && c <= 57
          scan_exponent_and_tail(sql, i, len)
        end
        private_class_method :scan_dot_number

        def self.scan_exponent_and_tail(sql, i, len)
          if i < len
            c = sql.getbyte(i)
            if c == 101 || c == 69 # e or E
              j = i + 1
              if j < len
                sc = sql.getbyte(j)
                j += 1 if sc == 43 || sc == 45 # + or -
              end
              if j < len && (dc = sql.getbyte(j)) >= 48 && dc <= 57
                j += 1
                j += 1 while j < len && (dc = sql.getbyte(j)) >= 48 && dc <= 57
                i = j
              end
            end
          end
          return if i < len && NUM_TAIL_FORBIDDEN[sql.getbyte(i)]
          i
        end
        private_class_method :scan_exponent_and_tail

        def initialize(tokens)
          @arities = []
          @tokens = []
          i = 0
          size = tokens.size
          while i < size
            token = tokens[i]
            @tokens << token
            i += 1
            next unless token == "IN" && tokens[i] == "(" && tokens[i + 1] == "?"

            stop = i + 2
            stop += 2 while tokens[stop] == "," && tokens[stop + 1] == "?"
            next unless tokens[stop] == ")"

            # Integer tokens refer to ranges by position, even if a projection
            # containing an earlier list is omitted from the label.
            @tokens.push("(", @arities.size, ")")
            @arities << (stop - i) / 2
            i = stop + 1
          end
          @key = render(@arities.empty? ? @tokens : @tokens.map { |t| Integer === t ? "?" : t })
        end

        def label(ranges, compact:)
          tokens =
            @tokens.map do |token|
              if Integer === token
                min, max = ranges.fetch(token)
                min == max ? "?×#{min}" : "?×#{min}–#{max}"
              elsif ((b = token.getbyte(0)) == 34 || b == 96) && SIMPLE_QUOTED_IDENT.match?(token)
                token[1...-1]
              else
                token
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
          result = String.new(capacity: tokens.size * 5, encoding: Encoding::UTF_8)
          previous = nil
          tokens.each do |token|
            result << " " if previous && space_between?(previous, token)
            result << token
            previous = token
          end
          result
        end

        def space_between?(previous, token)
          return false if NO_SPACE_BEFORE[token] || NO_SPACE_AFTER[previous]
          unless token == "(" && (last = previous.getbyte(-1)) && PAREN_ATTACH_BYTE[last]
            return true
          end
          BEFORE_PAREN_SET.key?(previous)
        end
      end
    end
  end
end
