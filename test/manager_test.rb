# frozen_string_literal: true

require "test_helper"

module RubyLLM
  module InfiniteContext
    class ManagerTest < Minitest::Test
      # A stand-in for RubyLLM::Chat that records instructions, tools and
      # asks, and answers with a fixed reply.
      class FakeChat
        attr_reader :instructions, :tools, :prompts

        def initialize(reply = "here is what I found")
          @reply = reply
          @instructions = []
          @tools = []
          @prompts = []
        end

        def with_instructions(text)
          @instructions << text
          self
        end

        def with_tools(*tools)
          @tools.concat(tools)
          self
        end

        def ask(text)
          @prompts << text
          message = Object.new
          reply_block = @reply
          message.define_singleton_method(:content) { reply_block }
          message
        end
      end

      def test_turn_logs_user_and_reply_and_shows_the_view
        tree = Tree.for("manager-test", compactor: "test-model")
        chat = FakeChat.new
        manager = Manager.new(tree, pump: :none) { chat }
        manager.turn("what did we decide about fernhill?")

        assert_equal 2, tree.entry_count
        assert_equal "user", tree.entry(0).kind
        assert_equal "assistant", tree.entry(1).kind
        assert_equal 1, chat.instructions.size
        assert_includes chat.instructions.first, "<chat>"
        # IC2: the message goes once, as the prompt; the view was rendered
        # before it was logged.
        refute_includes chat.instructions.first, "fernhill"
        assert_equal ["what did we decide about fernhill?"], chat.prompts
        assert_equal 3, chat.tools.size # zoom, read, date

        manager.turn("and the date?")
        assert_includes chat.instructions.last, "0+1|what did we decide about fernhill?"
        assert_includes chat.instructions.last, "1+1|here is what I found"
        refute_includes chat.instructions.last, "and the date?"
      end

      def test_turns_on_a_legacy_schema_then_migrates_the_batch_flag
        connection = ActiveRecord::Base.connection
        connection.remove_column :ric_views, :merging
        View.reset_column_information
        tree = Tree.for("manager-legacy", compactor: "test-model")
        chat = FakeChat.new("reply " + "r" * 60)
        manager = Manager.new(tree, budget: 600, pump: :none) { chat }
        10.times { manager.turn("note " + "n" * 60) }
        row = tree.view(600)
        assert_equal 20, tree.entry_count
        refute row.has_attribute?(:merging)
        refute tree.send(:saved_merging, row)
        assert_operator manager.render_view.bytesize, :<=, 600

        Schema.add_merging(connection)
        View.reset_column_information
        row = tree.view(600)
        assert row.reload.merging, "the unfinished batch is saved after migration"
        assert tree.send(:saved_merging, row)
        manager.turn("another note")
        assert tree.view(600).reload.merging
        assert_operator manager.render_view.bytesize, :<=, 600
      ensure
        Schema.add_merging(connection) unless connection.column_exists?(:ric_views, :merging)
        View.reset_column_information
      end

      # A chat on a provider with explicit cache breakpoints (Anthropic).
      class CachingChat < FakeChat
        Provider = Struct.new(:slug)
        attr_reader :system

        def provider = Provider.new("anthropic")

        def with_instructions(text, append: false, cache_until_here: false)
          @system = [] unless append
          @system << [text, cache_until_here]
          self
        end
      end

      # IC2: CacheMark was never used in Manager#turn.
      def test_an_anthropic_chat_gets_the_view_as_cache_mark_blocks
        tree = Tree.for("manager-cache", compactor: "test-model")
        20.times { |i| tree.append(:user, "note #{i}") }
        chat = CachingChat.new
        manager = Manager.new(tree, pump: :none) { chat }
        manager.turn("hello")
        texts = chat.system.map(&:first)
        shown = tree.shown_view(manager.budget)
        assert_equal "#{Prompts::VIEW_GUIDE}\n\n", texts.first
        assert_equal InfiniteContext.render_view(shown.lines[0, 20]), texts.drop(1).join
        assert_equal 1, chat.system.count { |_, mark| mark }, "one block ends the cached prefix"
        assert_equal "<chat>\n" + (0...16).map { |i| "#{i}+1|note #{i}\n" }.join, texts[1] + texts[2]
        assert_equal [texts[2], true], chat.system[2], "the mark sits on the last stable grid cut (16 parts)"

        manager.turn("again")
        assert_equal texts[0, 3], chat.system.map(&:first)[0, 3], "the marked prefix is byte-identical next turn"
        assert chat.system[2].last
      end

      def test_other_providers_get_one_instruction_string
        refute Manager.new(Tree.for("manager-nocache"), pump: :none) { FakeChat.new }.cache_marks?(FakeChat.new)
      end

      def test_search_is_off_by_default_and_on_with_search_true
        tree = Tree.for("manager-search", compactor: "test-model")
        3.times { |i| tree.append(:user, "note #{i} about quartz") }
        off = FakeChat.new
        Manager.new(tree, pump: :none) { off }.turn("hello")
        assert_equal [Tools::ZoomTool, Tools::ReadTool, Tools::DateTool], off.tools.map(&:class)

        lines = []
        on = FakeChat.new
        manager = Manager.new(tree, pump: :none, logger: ->(l) { lines << l }, search: true,
          search_mask: ->(t) { t.gsub("note 1", "[masked]") }, search_cap: 1) { on }
        manager.turn("where is it")
        assert manager.search?
        assert_equal %w[zoom read date search], on.tools.map { |t| t.class.tool_name }
        reply = on.tools.last.execute(words: "note quartz")
        # The covering lines are the lines this turn's view shows (short
        # entries are their own lines). The masked "note" of entry 1 does
        # not count.
        assert_match(/\AMessages with all words: 2 \([^)]*, in line 2\+1\), 0 \([^)]*, in line 0\+1\)\. /, reply)
        assert_includes reply, "1 (1 of 2 words, "
        assert_includes on.tools.last.execute(words: "quartz"), "Search cap reached"
        assert_equal 1, lines.grep(/\Asearch: status=ok /).size
        assert_equal 1, lines.grep(/\Asearch: status=cap /).size
      end

      def test_attach_passes_the_search_options_through
        chat = FakeChat.new
        mask = ->(t) { t }
        manager = Manager.attach(chat, key: "manager-attach-search", pump: :none, search: true,
          search_mask: mask, search_cap: 2)
        assert manager.search?
        assert_same mask, manager.search_mask
        assert_equal 2, manager.search_cap
        refute Manager.attach(chat, key: "manager-attach-plain", pump: :none).search?
        assert_raises(ArgumentError) { Manager.attach(chat, key: "m", search: true, search_mask: "x") }
        assert_raises(ArgumentError) { Manager.attach(chat, key: "m", search: true, search_cap: -1) }
      end

      def test_zoom_tools_drive_the_real_tree
        tree = Tree.for("manager-tools", compactor: "test-model")
        4.times { |i| tree.append(:user, "message #{i}") }
        # The pump stores short messages verbatim as level-0 nodes.
        4.times { |i| tree.store_node!(0, i, "message #{i}", tries: 0) }
        tree.store_node!(1, 0, "pair one", tries: 0)
        chat = FakeChat.new
        manager = Manager.new(tree, pump: :none) { chat }
        manager.turn("remind me")

        zoom_tool = chat.tools.first
        out = zoom_tool.execute(id: 0, n: 4)
        assert_equal "0+2|pair one\n2+2|#{PLACEHOLDER}", out
        # The guard works through the tool too.
        assert_includes zoom_tool.execute(id: 0, n: 4), "already opened"
      end

      def test_attach_builds_or_finds_the_tree
        manager = Manager.attach("claude-sonnet-5-5", key: "conv-77", compactor: "claude-haiku-4-5", pump: :none)
        assert_equal "conv-77", manager.tree.key
        assert_equal "claude-haiku-4-5", manager.tree.compactor_model
        again = Manager.attach("claude-sonnet-5-5", key: "conv-77", compactor: "claude-haiku-4-5", pump: :none)
        assert_equal manager.tree.id, again.tree.id
      end

      def test_tokens_converts_to_bytes_at_the_default_estimator
        manager = Manager.attach("m", key: "conv-tokens", tokens: 20_000, pump: :none)
        assert_equal 80_000, manager.budget # 4 bytes per token
        by_bytes = Manager.attach("m", key: "conv-bytes", budget: 80_000, pump: :none)
        assert_equal manager.budget, by_bytes.budget
        # Bytes win when both are given.
        both = Manager.attach("m", key: "conv-both", budget: 1_000, tokens: 20_000, pump: :none)
        assert_equal 1_000, both.budget
        assert_equal RubyLLM::InfiniteContext::DEFAULT_VIEW_BUDGET, Manager.attach("m", key: "conv-none", pump: :none).budget
      end

      def test_pump_sync_runs_the_builder
        tree = Tree.for("manager-pump", compactor: "test-model")
        tree.append(:user, "long " * 400)
        builder = Object.new
        builder.define_singleton_method(:build) { |level, i| ["node #{i}", 1] }
        Manager.new(tree, pump: :none) { FakeChat.new }
        tree.append(:user, "x")
        # (0,0) and (0,1) need model calls; (1,0) is a free merge under NODE.
        count = Pump::Runner.new(tree, builder:, jobs: 1).run
        assert_equal 3, count
        assert tree.nodes.exists?(level: 0, i: 0)
        assert tree.nodes.exists?(level: 1, i: 0)
      end
    end
  end
end
