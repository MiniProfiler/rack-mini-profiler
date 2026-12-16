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
        NO_SPACE_BEFORE_BYTE =
          Array.new(256, false).tap { |t| [46, 44, 41, 58].each { |b| t[b] = true } }.freeze
        NO_SPACE_AFTER_BYTE =
          Array.new(256, false).tap { |t| [46, 40, 58].each { |b| t[b] = true } }.freeze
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
        CTRL_OR_BS = /[\\[:cntrl:]]/
        EMPTY_ARRAY = [].freeze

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

        def self.key(sql, only: nil)
          parse(sql, only: only, key_only: true)
        end

        def self.parse(sql, only: nil, key_only: false)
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
          no_ctrl_bs = nil
          has_in = false

          if sql.start_with?("SELECT ")
            return if only && only != "SELECT"
            command = "SELECT"
            tokens << "SELECT"
            pos = 7
          end

          while pos < len
            b = sql.getbyte(pos)
            if b <= 32
              if b == 32 || SPACE_BYTE[b]
                pos += 1
                next
              else
                return
              end
            end

            if b == 34 # "
              if no_ctrl_bs.nil?
                no_ctrl_bs = !sql.match?(CTRL_OR_BS)
                no_backslash = true if no_ctrl_bs
              end
              close = sql.byteindex('"', pos + 1)
              return unless close
              nb = sql.getbyte(close + 1)
              if nb != 34
                if key_only
                  while true
                    if nb == 46 && sql.getbyte(close + 2) == 34 # ."b"
                      next_start = close + 3
                    elsif nb == 44 && sql.getbyte(close + 2) == 32 && sql.getbyte(close + 3) == 34 # , "b"
                      next_start = close + 4
                    else
                      break
                    end
                    close2 = sql.byteindex('"', next_start)
                    return unless close2
                    nb2 = sql.getbyte(close2 + 1)
                    break if nb2 == 34
                    close = close2
                    nb = nb2
                  end
                end
                token = sql.byteslice(pos, close - pos + 1)
                return if !no_ctrl_bs && token.match?(CTRL_OR_BS)
                pos = nb == 32 ? close + 2 : close + 1
              elsif no_ctrl_bs
                token, pos = scan_quoted_ident_fast(sql, pos, close + 2, '"', 34)
                return unless token
              else
                token, pos = scan_quoted_ident(sql, pos, pos + 1, len, 34, DQ_SAFE_BYTE)
                return unless token
              end
            elsif ALPHA_BYTE[b]
              if STR_PREFIX_BYTE[b] && sql.getbyte(pos + 1) == 39 # e'...' etc.
                no_backslash = !sql.include?("\\") if no_backslash.nil?
                pos = scan_single_quoted(sql, pos + 2, no_backslash)
                return unless pos
                token = "?"
              else
                i = pos + 1
                c = nil
                i += 1 while i < len && IDENT_BYTE[c = sql.getbyte(i)]
                wlen = i - pos
                word = sql.byteslice(pos, wlen)
                pos = i < len && c == 32 ? i + 1 : i
                if wlen >= MIN_KEYWORD_BYTESIZE && wlen <= MAX_KEYWORD_BYTESIZE
                  if (mapped = KEYWORD_MAP[word])
                    token = mapped
                    has_in = true if mapped == "IN"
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
                      elsif (mapped = KEYWORD_MAP[upper])
                        has_in = true if mapped == "IN"
                        mapped
                      else
                        word
                      end
                  end
                else
                  token = word
                end
              end
            elsif b == 46 # .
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
            elsif b == 44 # ,
              token = ","
              pos = sql.getbyte(pos + 1) == 32 ? pos + 2 : pos + 1
            elsif b == 61 # =
              token = "="
              pos = sql.getbyte(pos + 1) == 32 ? pos + 2 : pos + 1
            elsif b == 39 # '
              # Consume doubled delimiters atomically. Backslash escapes depend on
              # connection settings; never guess where such a string ends.
              no_backslash = !sql.include?("\\") if no_backslash.nil?
              pos = scan_single_quoted(sql, pos + 1, no_backslash)
              return unless pos
              token = "?"
            elsif b >= 48 && b <= 57 # 0-9
              i = pos + 1
              c = nil
              i += 1 while i < len && (c = sql.getbyte(i)) >= 48 && c <= 57
              if i < len && NUM_TAIL_FORBIDDEN[c]
                pos = scan_number_rest(sql, i, len)
                return unless pos
              else
                pos = i < len && c == 32 ? i + 1 : i
              end
              # Fold unary signs without dropping binary addition/subtraction.
              last = tokens[-1]
              tokens.pop if (last == "+" || last == "-") && UNARY_PREV_SET[tokens[-2]]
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
              when 45 # - or -- or -> or ->>
                n = sql.getbyte(pos + 1)
                if n == 45 # --
                  pos += 2
                  while pos < len
                    c = sql.getbyte(pos)
                    break if c == 10 || c == 13
                    pos += 1
                  end
                  next
                elsif n == 62 # >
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
              when 47 # / or /*
                if sql.getbyte(pos + 1) == 42 # /*
                  pos += 2
                  # Nested and executable comments differ between dialects.
                  return if sql.getbyte(pos) == 33 # !
                  close = sql.byteindex("*/", pos)
                  return unless close
                  return if close > pos && sql.byteslice(pos, close - pos + 1).include?("/*")
                  pos = close + 2
                  next
                end
                token = "/"
                pos += 1
              when 63 # ?
                token = "?"
                pos += 1
              when 59 # ;
                return if depth.nonzero?
                return unless skip_trailing_trivia(sql, pos + 1, len)
                break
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
              when 37 # %
                token = "%"
                pos += 1
              when 96 # `
                if no_ctrl_bs.nil?
                  no_ctrl_bs = !sql.match?(CTRL_OR_BS)
                  no_backslash = true if no_ctrl_bs
                end
                close = sql.byteindex("`", pos + 1)
                return unless close
                nb = sql.getbyte(close + 1)
                if nb != 96
                  if key_only
                    while true
                      if nb == 46 && sql.getbyte(close + 2) == 96 # .`b`
                        next_start = close + 3
                      elsif nb == 44 && sql.getbyte(close + 2) == 32 && sql.getbyte(close + 3) == 96 # , `b`
                        next_start = close + 4
                      else
                        break
                      end
                      close2 = sql.byteindex("`", next_start)
                      return unless close2
                      nb2 = sql.getbyte(close2 + 1)
                      break if nb2 == 96
                      close = close2
                      nb = nb2
                    end
                  end
                  token = sql.byteslice(pos, close - pos + 1)
                  return if !no_ctrl_bs && token.match?(CTRL_OR_BS)
                  pos = nb == 32 ? close + 2 : close + 1
                elsif no_ctrl_bs
                  token, pos = scan_quoted_ident_fast(sql, pos, close + 2, "`", 96)
                  return unless token
                else
                  token, pos = scan_quoted_ident(sql, pos, pos + 1, len, 96, BT_SAFE_BYTE)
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
          return unless command && depth.zero?

          if key_only
            render_key(tokens, has_in)
          else
            new(tokens, has_in: has_in)
          end
        end

        def self.render_key(tokens, has_in)
          prev = tokens[0]
          result = +prev
          pb = prev.getbyte(0)
          i = 1
          size = tokens.size
          if has_in
            while i < size
              token = tokens[i]
              tb = token.getbyte(0)
              if !NO_SPACE_BEFORE_BYTE[tb] && !NO_SPACE_AFTER_BYTE[pb]
                if tb != 40 || !PAREN_ATTACH_BYTE[prev.getbyte(-1)] || BEFORE_PAREN_SET[prev]
                  result << " "
                end
              end
              result << token
              prev = token
              pb = tb
              i += 1
              next unless token == "IN" && tokens[i] == "(" && tokens[i + 1] == "?"

              stop = i + 2
              stop += 2 while tokens[stop] == "," && tokens[stop + 1] == "?"
              next unless tokens[stop] == ")"

              result << " (?)"
              prev = ")"
              pb = 41
              i = stop + 1
            end
          else
            while i < size
              token = tokens[i]
              tb = token.getbyte(0)
              if !NO_SPACE_BEFORE_BYTE[tb] && !NO_SPACE_AFTER_BYTE[pb]
                if tb != 40 || !PAREN_ATTACH_BYTE[prev.getbyte(-1)] || BEFORE_PAREN_SET[prev]
                  result << " "
                end
              end
              result << token
              prev = token
              pb = tb
              i += 1
            end
          end
          result
        end
        private_class_method :render_key

        def self.skip_trailing_trivia(sql, pos, len)
          while pos < len
            b = sql.getbyte(pos)
            if SPACE_BYTE[b]
              pos += 1
            elsif b == 45 && sql.getbyte(pos + 1) == 45 # --
              pos += 2
              while pos < len
                c = sql.getbyte(pos)
                break if c == 10 || c == 13
                pos += 1
              end
            elsif b == 47 && sql.getbyte(pos + 1) == 42 # /*
              pos += 2
              return false if sql.getbyte(pos) == 33 # !
              close = sql.byteindex("*/", pos)
              return false unless close
              return false if close > pos && sql.byteslice(pos, close - pos + 1).include?("/*")
              pos = close + 2
            else
              return false
            end
          end
          true
        end
        private_class_method :skip_trailing_trivia

        def self.scan_quoted_ident_fast(sql, start, i, quote_str, quote_byte)
          while (close = sql.byteindex(quote_str, i))
            unless sql.getbyte(close + 1) == quote_byte
              return sql.byteslice(start, close - start + 1), close + 1
            end
            i = close + 2
          end
          nil
        end
        private_class_method :scan_quoted_ident_fast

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
          while true
            close = sql.byteindex("'", i)
            return unless close
            return if !no_backslash && close > i && sql.byteslice(i, close - i).include?("\\")
            nb = sql.getbyte(close + 1)
            return nb == 32 ? close + 2 : close + 1 if nb != 39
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

        def initialize(tokens, has_in: true)
          if has_in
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
          else
            @arities = EMPTY_ARRAY
            @tokens = tokens
          end
          @key = render(@tokens)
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
          return +"" if tokens.empty?
          first = tokens[0]
          prev = Integer === first ? "?" : first
          result = +prev
          pb = prev.getbyte(0)
          i = 1
          size = tokens.size
          while i < size
            token = tokens[i]
            token = "?" if Integer === token
            tb = token.getbyte(0)
            if !NO_SPACE_BEFORE_BYTE[tb] && !NO_SPACE_AFTER_BYTE[pb]
              if tb != 40 || !PAREN_ATTACH_BYTE[prev.getbyte(-1)] || BEFORE_PAREN_SET[prev]
                result << " "
              end
            end
            result << token
            prev = token
            pb = tb
            i += 1
          end
          result
        end
      end
    end
  end
end
