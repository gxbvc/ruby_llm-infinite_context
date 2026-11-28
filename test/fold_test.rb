# frozen_string_literal: true

require "test_helper"

module RubyLLM
  module InfiniteContext
    class FoldTest < Minitest::Test
      # Every node is 10 bytes; `unbuilt` lists nodes that are not built.
      def sizer(unbuilt: [])
        ->(l, i) { unbuilt.include?([l, i]) ? nil : 10 }
      end

      # One limit (low = high) by default: the merge ORDER tests.
      def fold(total, budget:, unbuilt: [], low: budget)
        s = sizer(unbuilt:)
        Fold.from_scratch(total, budget:, low:) { |l, i| s.call(l, i) }
      end

      # Taelin's rollback push (rollback_state_list.js, `life` always 0); the
      # list is newest first, [keep bit, state]. The Rust crate's fold.rs
      # tests the same.
      def push(new, list, pos)
        if pos == list.size
          list << [false, new]
        elsif !list[pos][0]
          list[pos][0] = true
        else
          old = list[pos][1]
          list[pos] = [false, new]
          push(old, list, pos + 1)
        end
      end

      # IC2: most_due measured from the pair's FIRST message, so it folded
      # the oldest lines first and changed the view from byte 0.
      def test_most_due_measures_from_the_end_of_the_pair_as_in_the_rust_crate
        list = []
        f = Fold.new(budget: 10**9, low: 10**9) { 10 }
        0.upto(2_000) do |t|
          push(t, list, 0)
          f.append(t)
          while f.parts.size > list.size
            k = f.send(:most_due, t + 1, built_only: true)
            f.send(:merge, k, f.size)
          end
          assert_equal list.map(&:last), f.parts.reverse.map { |l, i| TreeMath.first(l, i) }, "t=#{t}"
        end
        # The recipe's example: at T=10 with 0+4, 4+4, 8+1, 9+1 the rule
        # merges 8-9 (measuring from the first message merged 0-7).
        g = Fold.new(parts: [[2, 0], [2, 1], [0, 8], [0, 9]], budget: 1_000) { 10 }
        assert_equal 2, g.send(:most_due, 10, built_only: true)
      end

      # IC2: one merge per message once full changed the view every turn.
      def test_a_batch_merges_from_high_down_to_low_and_between_batches_the_view_only_appends
        f = Fold.new(budget: 600) { 10 }
        previous = []
        batches = appends = 0
        2_000.times do |i|
          f.append(i).fit(i + 1)
          assert_operator f.size, :<=, 600, "never over the high limit"
          refute f.merging?, "every parent is built: a batch closes at once"
          if f.parts.first(previous.size) == previous
            appends += 1
            assert_equal previous.size + 1, f.parts.size
          else
            batches += 1
            assert_operator f.size, :<=, Fold.low_limit(600), "a batch ends at the low limit"
          end
          previous = f.parts.map(&:dup)
        end
        assert(batches > 10 && appends > 10 * batches, "batches #{batches}, appends #{appends}")
      end

      def test_an_open_batch_waits_for_parents_and_goes_on_at_the_next_message
        parents = false
        f = Fold.new(budget: 300) { |l, _| (l.zero? || parents) ? 10 : nil }
        i = 0
        while f.size <= 300
          f.append(i).fit(i + 1)
          i += 1
        end
        assert f.merging?, "over the high limit, nothing to merge: the batch stays open"
        n = f.parts.size
        parents = true
        f.append(i).fit(i + 1)
        refute f.merging?
        assert_operator f.size, :<=, Fold.low_limit(300)
        assert_operator f.parts.size, :<, n
      end

      def test_a_saved_merging_flag_goes_on_below_the_high_limit
        zeros = (0...10).map { |i| [0, i] }
        f = Fold.new(parts: zeros, budget: 1_000, low: 100, merging: true) { 10 }.fit(10)
        refute f.merging?
        assert_operator f.size, :<=, 100
        g = Fold.new(parts: zeros, budget: 1_000, low: 100) { 10 }.fit(10)
        assert_equal zeros, g.parts, "no batch open and under the high limit: nothing merges"
      end

      def assert_tiles(parts, total)
        pos = 0
        parts.each do |l, i|
          assert_equal pos, TreeMath.first(l, i), "parts #{parts.inspect} leave a gap or overlap at #{pos}"
          pos = TreeMath.last(l, i)
        end
        assert_equal total, pos
      end

      def test_under_budget_every_message_is_its_own_line
        assert_equal (0...6).map { |i| [0, i] }, fold(6, budget: 1_000).parts
      end

      def test_over_budget_merges_the_most_due_pair_by_age
        # Each line "i+1|" + 10 bytes + line break is 15 bytes, plus FRAME (15)
        # for the <chat> tags.
        # T=4: [0,0] [0,1] [0,2] [0,3] is 75 > 65. Pair (0,1) is due 4/4 = 1,
        # pair (2,3) is due 2/4: the older pair merges.
        assert_equal [[1, 0], [0, 2], [0, 3]], fold(4, budget: 65).parts
        # T=5: only (2,3) can merge; (3,4) is not an aligned pair.
        assert_equal [[1, 0], [1, 1], [0, 4]], fold(5, budget: 65).parts
        # T=6: [1,0][1,1] is due 6/8 and (4,5) is due 2/4: the old pair merges.
        assert_equal [[2, 0], [0, 4], [0, 5]], fold(6, budget: 65).parts
        # T=7: (4,5) is the only aligned pair.
        assert_equal [[2, 0], [1, 2], [0, 6]], fold(7, budget: 65).parts
      end

      def test_a_pair_whose_parent_is_not_built_is_passed_over
        assert_equal [[0, 0], [0, 1], [1, 1]], fold(4, budget: 65, unbuilt: [[1, 0]]).parts
      end

      def test_with_no_parent_built_the_view_stays_over_budget
        parts = fold(4, budget: 65, unbuilt: [[1, 0], [1, 1]]).parts
        assert_equal (0...4).map { |i| [0, i] }, parts
      end

      def test_an_unbuilt_part_counts_its_placeholder
        f = Fold.new(parts: [[0, 0], [0, 1]]) { |l, i| i.zero? ? 10 : nil }
        assert_equal Fold::FRAME + ("0+1|".bytesize + 10 + 1) + ("1+1|".bytesize + PLACEHOLDER.bytesize + 1), f.size
      end

      # Cause 2 of the over-budget report: the fold counted node text only.
      def test_size_counts_the_label_the_bar_the_line_break_and_the_chat_tags
        texts = {[2, 0] => "a" * 40, [1, 2] => "b" * 7, [0, 6] => "c"}
        f = Fold.new(parts: texts.keys) { |l, i| texts[[l, i]]&.bytesize }
        rendered = InfiniteContext.render_view(texts.map { |(l, i), t| "#{TreeMath.label(l, i)}|#{t}" })
        assert_equal rendered.bytesize + 1, f.size # one spare byte: n lines, n - 1 breaks
        assert_operator InfiniteContext.render_view([]).bytesize, :<=, Fold.new { 0 }.size
      end

      # Cause 3: with parents pending, a plain fit stops over budget; a
      # forced fit merges unbuilt parents (shown as placeholders) until it fits.
      def test_a_forced_fit_merges_pairs_whose_parent_is_not_built
        s = ->(l, i) { l.zero? ? 100 : nil }
        plain = Fold.from_scratch(8, budget: 600, low: 600) { |l, i| s.call(l, i) }
        assert_equal (0...8).map { |i| [0, i] }, plain.parts
        assert_operator plain.size, :>, 600
        forced = Fold.new(parts: plain.parts, budget: 600) { |l, i| s.call(l, i) }.fit(8, force: true)
        assert_operator forced.size, :<=, 600
        assert_tiles forced.parts, 8
        # The oldest (most due) pair merged first.
        assert_equal [1, 0], forced.parts.first
      end

      def test_a_forced_fit_still_prefers_a_pair_whose_parent_is_built
        sizes = {[1, 1] => 50}
        4.times { |i| sizes[[0, i]] = 100 }
        s = ->(l, i) { sizes[[l, i]] }
        f = Fold.new(parts: (0...4).map { |i| [0, i] }, budget: 400) { |l, i| s.call(l, i) }.fit(4, force: true)
        assert_equal [[0, 0], [0, 1], [1, 1]], f.parts
      end

      def test_a_forced_fit_stops_when_no_aligned_pair_is_left
        f = Fold.new(parts: [[2, 0], [0, 4]], budget: 20) { 100 }.fit(5, force: true)
        assert_equal [[2, 0], [0, 4]], f.parts
      end

      def test_the_view_only_appends_and_coarsens
        s = sizer
        f = Fold.new(budget: 220) { |l, i| s.call(l, i) }
        previous = []
        200.times do |i|
          f.append(i).fit(i + 1)
          assert_tiles f.parts, i + 1
          assert_operator f.size, :<=, 220
          previous.each do |l, j|
            assert(f.parts.any? { |pl, pi| pl >= l && TreeMath.first(pl, pi) <= TreeMath.first(l, j) && TreeMath.last(l, j) <= TreeMath.last(pl, pi) },
              "part #{[l, j].inspect} was split at T=#{i + 1}")
          end
          previous = f.parts.map(&:dup)
        end
        # Detail fades with age: the oldest line covers the most messages.
        assert_operator f.parts.first[0], :>, f.parts.last[0]
      end

      def test_folding_incrementally_gives_the_same_view_as_folding_from_scratch
        s = sizer
        live = Fold.new(budget: 200) { |l, i| s.call(l, i) }
        100.times { |i| live.append(i).fit(i + 1) }
        assert_equal fold(100, budget: 200, low: nil).parts, live.parts
      end

      def test_first_unbuilt_finds_the_first_message_whose_view_line_is_not_built
        f = Fold.new(parts: [[1, 0], [0, 2], [0, 3]]) { |l, i| ([l, i] == [0, 3]) ? nil : 10 }
        assert_equal 3, f.first_unbuilt(4)
        g = Fold.new(parts: [[1, 0]]) { 10 }
        assert_equal 2, g.first_unbuilt(2)
      end
    end
  end
end
