# frozen_string_literal: true

require "test_helper"

module RubyLLM
  module InfiniteContext
    # 0.3.2: the public methods a host app used to copy from private
    # code, and a pin of the public API such an app calls. A rename, a
    # changed parameter list or a method made private fails here, so it
    # cannot ship without a CHANGELOG line.
    class PublicApiTest < Minitest::Test
      # -- the pin -------------------------------------------------------------

      # [receiver, method, public singleton method?, required parameters
      # (exact, in order), keywords that must be accepted]
      SINGLETON = [
        [TreeMath, :label, [[:req, :level], [:req, :i]], []],
        [TreeMath, :first, [[:req, :level], [:req, :i]], []],
        [TreeMath, :last, [[:req, :level], [:req, :i]], []],
        [TreeMath, :flat, [[:req, :text]], []],
        [TreeMath, :bytes, [[:req, :text]], []],
        [Fold, :from_scratch, [[:req, :total]], %i[budget low recall]],
        [Search, :words, [[:req, :query]], []],
        [Search, :before_id, [[:req, :value]], []],
        [Tree, :for, [[:req, :key]], %i[compactor]],
        [Pump, :ready_nodes, [], %i[total first built busy slots]],
        [Pump, :waiting, [], []],
        [Pump, :wrap_thread, [], []],
        [Pump, :startable, [[:req, :tree]], %i[slots]],
        [Compactor, :merge_prompt, [[:req, :a], [:req, :b]], []],
        [Compactor, :compress_prompt, [[:req, :kind], [:req, :text]], %i[call]],
        [Tools, :for_turn, [[:req, :zoom_handler], [:req, :turn]], %i[search search_mask search_cap view logger]],
        [ChatOptions, :check!, [[:req, :chat], [:req, :role]], []]
      ].freeze

      INSTANCE = [
        [Fold, :initialize, [], %i[parts budget low merging recall]],
        [Fold, :fit, [[:req, :total]], %i[force]],
        [Fold, :first_unbuilt, [[:req, :total]], []],
        [Tree, :shown_view, [], %i[logger]],
        [Tree, :peek_view, [], %i[logger]],
        [Tree, :context_before, [[:req, :idx]], %i[budget]],
        [Compactor, :compress_request, [[:req, :i]], []],
        [Compactor, :merge_request, [[:req, :level], [:req, :i]], []]
      ].freeze

      # The [kind, name] pairs of `params` (Method#parameters) of these kinds.
      def of_kind(params, *kinds) = params.select { |pair| kinds.include?(pair.first) }

      def check_parameters(name, params, required, keywords)
        assert_equal required, of_kind(params, :req), "#{name}: required positional parameters"
        keyreq = of_kind(params, :keyreq).map(&:last)
        accepted = of_kind(params, :key, :keyreq).map(&:last)
        assert_empty keywords - accepted, "#{name}: keywords"
        assert_empty keyreq - keywords, "#{name}: a new required keyword breaks callers"
      end

      def test_the_public_singleton_methods_exist_and_keep_their_parameters
        SINGLETON.each do |mod, name, required, keywords|
          label = "#{mod}.#{name}"
          assert mod.respond_to?(name), "#{label} is public"
          check_parameters(label, mod.method(name).parameters, required, keywords)
        end
      end

      def test_the_public_instance_methods_exist_and_keep_their_parameters
        INSTANCE.each do |klass, name, required, keywords|
          label = "#{klass}##{name}"
          if name == :initialize
            assert klass.respond_to?(:new)
          else
            assert klass.public_method_defined?(name), "#{label} is public"
          end
          check_parameters(label, klass.instance_method(name).parameters, required, keywords)
        end
      end

      def test_the_optional_positional_budgets_stay_optional
        assert_equal [[:opt, :budget]], of_kind(Tree.instance_method(:shown_view).parameters, :opt)
        assert_equal [[:opt, :budget]], of_kind(Tree.instance_method(:peek_view).parameters, :opt)
        assert_equal [[:opt, :busy]], of_kind(Pump.method(:startable).parameters, :opt)
      end

      def test_the_tool_classes_and_constants_are_there
        assert_equal %w[date read search zoom],
          [Tools::ZoomTool, Tools::ReadTool, Tools::DateTool, Tools::SearchTool].map(&:tool_name).sort
        [Tools::ZoomTool, Tools::ReadTool, Tools::DateTool, Tools::SearchTool].each do |tool|
          assert_operator tool, :<, ::RubyLLM::Tool
        end
        assert_kind_of String, Prompts::VIEW_GUIDE
        assert_kind_of String, Prompts::COMPACT_SYSTEM
        assert_equal 512, NODE
        assert_equal 24_000, COMPACT_VIEW_BUDGET
        assert_equal 4, BYTES_PER_TOKEN
        assert_equal "(not summarized yet: zoom it)", PLACEHOLDER
        assert_kind_of Data, Tree::Shown.new(lines: [], parts: [], left_out: 0)
      end

      # -- trees for the equality tests ---------------------------------------

      # `n` entries; every `long_every`-th is longer than NODE. Nodes built:
      # the leaves of the first `built` entries (a short leaf counts as its
      # own text) and every parent whose two children are built.
      def make_tree(key, n:, long_every: 3, built: n, pair_echo: false)
        tree = Tree.for(key, compactor: "test-compactor")
        n.times do |i|
          kind = if pair_echo && i.odd?
            :echo
          else
            ((pair_echo && i.even?) ? :tool : :user)
          end
          text = ((i % long_every).zero? ? "long message #{i} " * 60 : "message #{i}")
          tree.append(kind, text)
        end
        built.times { |i| tree.store_node!(0, i, "line #{i} " * 40) }
        level = 1
        while (1 << level) <= built
          (built >> level).times { |i| tree.store_node!(level, i, "merged #{level}.#{i} " * 30) }
          level += 1
        end
        tree
      end

      def trees
        [
          make_tree("api-empty", n: 0),
          make_tree("api-small", n: 5),
          make_tree("api-all-built", n: 70),
          make_tree("api-half-built", n: 90, built: 40),
          make_tree("api-none-built", n: 60, built: 0),
          make_tree("api-pairs", n: 33, built: 20, pair_echo: true)
        ]
      end

      BUDGETS = [MIN_VIEW_BUDGET, 700, 2_000, 6_000, COMPACT_VIEW_BUDGET].freeze

      def rows
        {
          views: View.count,
          view_rows: View.order(:id).pluck(:id, :budget, :parts, :message_count, :merging, :updated_at),
          nodes: Node.order(:id).pluck(:id, :updated_at),
          entries: Entry.count,
          trees: Tree.order(:id).pluck(:id, :updated_at)
        }
      end

      def writes
        sql = []
        sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
          sql << payload[:sql] if payload[:sql].match?(/\A\s*(INSERT|UPDATE|DELETE)/i)
        end
        yield
        sql
      ensure
        ActiveSupport::Notifications.unsubscribe(sub)
      end

      # -- Tree#peek_view -----------------------------------------------------

      def test_peek_view_equals_shown_view_and_writes_nothing
        cases = Hash.new(0)
        trees.each do |tree|
          BUDGETS.each do |budget|
            before = rows
            peek = nil
            assert_empty writes { peek = tree.peek_view(budget) }, "#{tree.key} at #{budget}: no write"
            assert_equal before, rows
            shown = tree.shown_view(budget)
            assert_equal shown, peek, "#{tree.key} at #{budget}"
            # Again on the saved row.
            assert_equal shown, tree.peek_view(budget)
            cases[:left_out] += 1 if peek.left_out.positive?
            cases[:placeholder] += 1 if peek.lines.any? { |l| l.end_with?(PLACEHOLDER) }
            cases[:merged] += 1 if peek.parts.any? { |l, _| l.positive? }
            cases[:new_row] += 1 if before[:views] < View.count
          end
        end
        # The trees above cover every path: lines left out, forced merges
        # that show the placeholder, merged lines, and no saved row yet.
        %i[left_out placeholder merged new_row].each { |k| assert_operator cases[k], :>, 0, k.to_s }
      end

      def test_peek_view_follows_new_entries_and_nodes_without_saving
        tree = make_tree("api-grow", n: 40, built: 10)
        BUDGETS.each { |b| tree.shown_view(b) }
        20.times { |i| tree.append(:user, "later #{i} " * ((i % 4).zero? ? 80 : 1)) }
        10.upto(29) { |i| tree.store_node!(0, i, "late line #{i} " * 15) }
        (5..14).each { |i| tree.store_node!(1, i, "late merge #{i} " * 8) }
        BUDGETS.each do |budget|
          before = rows
          peek = tree.peek_view(budget)
          assert_equal before, rows
          assert_equal tree.shown_view(budget), peek, "budget #{budget}"
        end
      end

      def test_peek_view_inside_a_rolled_back_transaction
        tree = make_tree("api-rollback", n: 50, built: 30)
        tree.shown_view(2_000)
        tree.append(:user, "one more " * 80)
        before = rows
        peek = nil
        Tree.transaction do
          assert_empty(writes { peek = tree.peek_view(2_000) })
          assert_empty(writes { tree.peek_view(6_000) })
          raise ActiveRecord::Rollback
        end
        assert_equal before, rows
        assert_equal tree.shown_view(2_000), peek
      end

      def test_peek_view_checks_the_budget_like_shown_view
        tree = make_tree("api-bad-budget", n: 3)
        assert_raises(ArgumentError) { tree.peek_view(MIN_VIEW_BUDGET - 1) }
        assert_raises(ArgumentError) { tree.shown_view(MIN_VIEW_BUDGET - 1) }
      end

      # -- Compactor#compress_request and #merge_request ---------------------

      # A fake chat that records what it is sent, as messages.
      def recording_factory
        chats = []
        factory = lambda do
          chat = Object.new
          sent = []
          chat.define_singleton_method(:with_instructions) do |text|
            sent << {role: "system", content: text}
            chat
          end
          chat.define_singleton_method(:ask_later) do |text|
            sent << {role: "user", content: text}
            chat
          end
          chat.define_singleton_method(:ask) do |text|
            sent << {role: "user", content: text}
            reply = Object.new
            reply.define_singleton_method(:content) { "a fitting line" }
            reply
          end
          chat.define_singleton_method(:sent) { sent }
          chats << chat
          chat
        end
        [factory, chats]
      end

      def assert_same_bytes(expected, actual)
        assert_equal expected.size, actual.size
        expected.zip(actual).each do |e, a|
          assert_equal e[:role], a[:role]
          assert_equal e[:content].b, a[:content].b
          assert_equal e[:content].encoding, a[:content].encoding
        end
      end

      def test_compress_request_is_what_compress_sends
        [make_tree("api-c1", n: 40, built: 30), make_tree("api-c2", n: 20, built: 12, pair_echo: true),
          make_tree("api-c3", n: 4, built: 0)].each do |tree|
          tree.entry_count.times do |i|
            factory, chats = recording_factory
            compactor = Compactor.new(tree, model: "m", chat_factory: factory)
            request = compactor.compress_request(i)
            text, tries = compactor.build(0, i)
            if request.nil?
              assert_empty chats, "#{tree.key} #{i}: no call when the entry fits"
              assert_equal 0, tries
              assert_equal TreeMath.flat(tree.entry(i).text), text
            else
              assert_equal 1, chats.size
              assert_equal "system", request.first[:role]
              assert_equal Prompts::COMPACT_SYSTEM, request.first[:content]
              assert_same_bytes request, chats.first.sent
            end
          end
        end
      end

      def test_merge_request_is_what_merge_sends
        tree = make_tree("api-m", n: 64, built: 64)
        (1..5).each do |level|
          (64 >> level).times do |i|
            factory, chats = recording_factory
            compactor = Compactor.new(tree, model: "m", chat_factory: factory)
            request = compactor.merge_request(level, i)
            refute_nil request, "children of #{TreeMath.label(level, i)} do not fit together"
            compactor.build(level, i)
            assert_equal 1, chats.size
            assert_same_bytes request, chats.first.sent
          end
        end
      end

      def test_merge_request_is_nil_when_the_children_fit_and_raises_when_one_is_missing
        tree = Tree.for("api-m-small", compactor: "test-compactor")
        4.times { |i| tree.append(:user, "m#{i}") }
        tree.store_node!(0, 0, "a")
        tree.store_node!(0, 1, "b")
        factory, chats = recording_factory
        compactor = Compactor.new(tree, model: "m", chat_factory: factory)
        assert_nil compactor.merge_request(1, 0)
        assert_equal ["a\nb", 0], compactor.build(1, 0)
        assert_empty chats
        assert_raises(Error) { compactor.merge_request(1, 1) }
        assert_raises(Error) { compactor.build(1, 1) }
      end

      def test_the_request_leaves_out_the_context_when_there_is_none
        tree = Tree.for("api-first", compactor: "test-compactor")
        tree.append(:user, "first " * 200)
        request = Compactor.new(tree, model: "m").compress_request(0)
        assert_equal %w[system user], request.map { |m| m[:role] }
        assert_equal Compactor.compress_prompt("user", "first " * 200), request.last[:content]
      end

      # -- Pump.startable -----------------------------------------------------

      # The body of the private Runner#startable in 0.3.1, before it called
      # Pump.startable.
      def startable_031(tree, busy, jobs)
        tree.with_view_lock do
          sizes = tree.node_sizes
          built = sizes.keys.to_set
          total = tree.entry_count
          view = tree.view(COMPACT_VIEW_BUDGET)
          first = Fold.new(parts: view.parts) { |l, i| sizes[[l, i]] }.first_unbuilt(total)
          Pump.ready_nodes(total:, first:, built:, busy:, slots: jobs)
        end
      end

      def test_pump_startable_agrees_with_the_runner
        busy_sets = [Set.new, Set.new([[0, 0], [0, 1]]), Set.new([[1, 0], [0, 5]])]
        trees.each do |tree|
          [1, 3, JOBS, 100].each do |jobs|
            runner = Pump::Runner.new(tree, builder: Object.new, jobs: jobs)
            busy_sets.each do |busy|
              expected = startable_031(tree, busy, jobs)
              assert_equal expected, Pump.startable(tree, busy, slots: jobs),
                "#{tree.key} jobs #{jobs} busy #{busy.to_a}"
              assert_equal expected, runner.send(:startable, busy)
            end
          end
          assert_equal Pump::Runner.new(tree, builder: Object.new).send(:startable, Set.new), Pump.startable(tree)
        end
      end
    end
  end
end
