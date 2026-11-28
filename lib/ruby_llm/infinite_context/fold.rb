# frozen_string_literal: true

module RubyLLM
  module InfiniteContext
    # The view as the agent receives it: the lines inside <chat> tags.
    def self.render_view(lines) = "<chat>\n#{lines.join("\n")}\n</chat>"

    # The view (the sawtooth): a list of parts [level, i] that tiles the log
    # [0, T), oldest first. It only appends at the end and merges the most
    # due adjacent pair whose parent is built; it never splits. Older
    # stretches therefore sit in coarser and coarser lines, which gives the
    # view its sawtooth shape.
    #
    # Two limits (as in the Rust crate's fold.rs): the budget is the HIGH
    # limit and `low` (default budget / 2) the low one. Each new message
    # appends its line and nothing else changes, until the view passes the
    # high limit. Then one batch merges the most due pairs down to the low
    # limit. If not enough parents are built yet, the batch stays open
    # (`merging`) and goes on at the next message. Between batches the old
    # view is a prefix of the new one, so a provider's prompt cache keeps it.
    #
    # `size_of.call(level, i)` returns the bytes of the text the part's line
    # shows, or nil when the node is not built. An unbuilt part counts its
    # placeholder.
    #
    # The budget covers the whole rendered view: every line is counted as it
    # is rendered ("id+n|text" plus its line break), and FRAME counts the
    # <chat> tags around the lines (see InfiniteContext.render_view).
    #
    # `recall` (optional) slows the aging of stretches that were zoomed into,
    # by dividing the pair's due score. Ships unused: no Recall policy yet.
    class Fold
      include TreeMath

      # Bytes of "<chat>\n" and "\n</chat>" around the lines, plus one: each
      # line below is counted with a line break, and n lines have only
      # n - 1 between them (the one left over covers an empty view).
      FRAME = "<chat>\n\n</chat>".bytesize

      attr_reader :parts

      # A batch is open: merge down to the low limit as parents get built.
      def merging? = @merging

      # The low limit for a budget (the high limit): half of it.
      def self.low_limit(budget) = budget / 2

      # `low` above `budget` is taken as `budget`. `merging` is the saved
      # batch flag.
      def initialize(parts: [], budget: DEFAULT_VIEW_BUDGET, low: nil, merging: false, recall: nil, &size_of)
        @parts = parts.map { |l, i| [l, i] }
        @budget = budget
        @low = [low || self.class.low_limit(budget), budget].min
        @merging = merging ? true : false
        @recall = recall unless recall && recall.empty?
        @size_of = size_of
      end

      # At load: fold again from message 0 (append + fit for every message).
      def self.from_scratch(total, budget: DEFAULT_VIEW_BUDGET, low: nil, recall: nil, &size_of)
        fold = new(budget:, low:, recall:, &size_of)
        total.times do |i|
          fold.append(i)
          fold.fit(i + 1)
        end
        fold
      end

      # The bytes one part's line costs when rendered: "id+n|text\n".
      def self.line_bytes(l, i, text_bytes) = TreeMath.label(l, i).bytesize + 2 + text_bytes

      def append(i)
        @parts << [0, i]
        self
      end

      # The rendered size of the view, <chat> tags included (an upper bound:
      # one byte more than the rendered text when there are lines).
      def size = FRAME + @parts.sum { |l, i| bytes(l, i) }

      # The batch rule. Over the high limit, a batch opens; while it is open
      # and the view is over the low limit, the most due pair whose parent
      # is built merges. With no such pair the batch stays open for the next
      # call. At or under the low limit it closes.
      #
      # With `force: true` (rendering only): no batch; while the view is
      # over the HIGH limit, the most due pair merges, a pair whose parent
      # is built first, else any aligned pair: its line shows the
      # placeholder (the agent can zoom it) until the pump builds the
      # parent. Do not save a forced fold's parts (the pump reads saved
      # views and builds a parent only after the lines before it are built).
      def fit(total, force: false)
        size = self.size
        if force
          while size > @budget
            best = most_due(total, built_only: true) || most_due(total, built_only: false)
            break unless best

            size = merge(best, size)
          end
          return self
        end

        @merging = true if size > @budget
        while @merging && size > @low
          best = most_due(total, built_only: true)
          break unless best # wait until a parent is built

          size = merge(best, size)
        end
        @merging = false if size <= @low
        self
      end

      # First message whose view line is unbuilt.
      def first_unbuilt(total)
        part = @parts.find { |l, i| !built?(l, i) }
        part ? TreeMath.first(*part) : total
      end

      private

      def merge(k, size)
        a, b = @parts[k], @parts[k + 1]
        parent = [a[0] + 1, a[1] / 2]
        size += bytes(*parent) - bytes(*a) - bytes(*b)
        @parts[k, 2] = [parent]
        size
      end

      # Index of the first part of the most due aligned pair, or nil.
      # Due = (total - last message of the pair) / 2^level: how long ago the
      # pair ended, in its own line size (TreeMath.last is one past the
      # pair's last message). The first strict maximum wins (equal pairs:
      # oldest first).
      def most_due(total, built_only:)
        best = nil
        best_due = nil
        @parts.each_cons(2).with_index do |(a, b), k|
          next unless a[0] == b[0] && a[1].even? && b[1] == a[1] + 1
          next if built_only && !built?(a[0] + 1, a[1] / 2)

          due = Rational(total + 1 - TreeMath.last(*b), 1 << a[0]) # age rule
          due /= @recall.slowdown(TreeMath.first(*a), TreeMath.last(*b), total) if @recall
          if best.nil? || due > best_due
            best = k
            best_due = due
          end
        end
        best
      end

      def built?(l, i) = !@size_of.call(l, i).nil?

      def bytes(l, i) = self.class.line_bytes(l, i, @size_of.call(l, i) || PLACEHOLDER.bytesize)
    end
  end
end
