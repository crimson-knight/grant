require "../../spec_helper"
require "../../support/crystal_compiler"
require "../../support/association_scope_moments"
require "http/client"

# A spec runs after the end of the main file, so what the main file gets is
# asked here, outside every example. The server is a program of its own.
AssociationScopeMoments.prepare
private MAIN_FILE_ANSWERS = {} of {AssociationScopeMoments::Call, Symbol} => String
AssociationScopeMoments.each do |call, association|
  MAIN_FILE_ANSWERS[{call, association}] = AssociationScopeMoments.ask(call, association)
end

private NO_BROKEN_RULE = {} of String => Array(String)
# Five calls on seven associations without one pair, at the two moments of a route.
private QUESTIONS_ON_A_ROUTE = (5 * 7 - 1) * 2

# The hand-written renderers of the examples at the end.
private def renderer(sql : String) : Grant::AssociationRegistry::ScopeRenderer
  Grant::AssociationRegistry::ScopeRenderer.new { |_| {sql, [] of Grant::Columns::Type} }
end

describe "The scope of an association at every moment of a program" do
  after_all { AssociationScopeMoments.remove }

  it "is found by the five calls in the main file and after its end" do
    answers = AssociationScopeMoments.walk(:script) do |moment, call, association|
      moment.main_file? ? MAIN_FILE_ANSWERS[{call, association}] : AssociationScopeMoments.ask(call, association)
    end
    answers.size.should eq(QUESTIONS_ON_A_ROUTE)
    AssociationScopeMoments.broken_rules(answers).should eq(NO_BROKEN_RULE)
  end

  it "names the rule that a program without the scopes breaks" do
    answers = AssociationScopeMoments.walk(:server) { "ArgumentError: Cannot apply the scope of Owner#shown in a join: it is not registered" }
    AssociationScopeMoments.broken_rules(answers).keys.should eq([AssociationScopeMoments::FOUND_RULE])
  end

  it "names the rule of each call that leaves the scope out" do
    # What the calls give for `posts`, the same rows without a scope.
    unscoped = {"1 1 1 2", "1 1 1 2 3", "1:3 2:1 3:0", "1 2", "3"}
    AssociationScopeMoments::Call.each do |call|
      AssociationScopeMoments.ask(call, :posts).should eq(unscoped[call.value])
      answers = { {AssociationScopeMoments::Moment::MainFile, call, :open_posts} => unscoped[call.value] }
      AssociationScopeMoments.broken_rules(answers).keys.should eq([AssociationScopeMoments::RULES[call]])
    end
  end

  {% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
    describe "in a server that the main file starts" do
      program = ""

      before_all do
        program = File.tempname("grant_association_scope_server")
        output = IO::Memory.new
        source = File.expand_path("../../support/association_scope_moments/server.cr", __DIR__)
        built = Process.run(spec_crystal_compiler, ["build", "--no-color", "-o", program, source], env: {"CURRENT_ADAPTER" => "sqlite"}, output: output, error: output)
        raise "server.cr does not build:\n#{output}" unless built.success?
      end

      after_all { [program, "#{program}.dwarf"].each { |file| File.delete?(file) } }

      %w[libsqlite3 grant].each do |engine|
        it "is found by the five calls in the main file and in a request, on the engine #{engine}" do
          database = File.tempname("grant_association_scope", ".db")
          server = Process.new(program, [engine, database], output: Process::Redirect::Pipe, error: Process::Redirect::Inherit)
          begin
            client = nil
            answers = AssociationScopeMoments.walk(:server) do |moment, call, association|
              next server.output.gets || "the program ended" if moment.main_file?
              client ||= HTTP::Client.new("127.0.0.1", server.output.gets.to_s.to_i)
              client.get("/#{call}/#{association}").body
            end
            client.try(&.close)
            answers.size.should eq(QUESTIONS_ON_A_ROUTE)
            AssociationScopeMoments.broken_rules(answers).should eq(NO_BROKEN_RULE)
            server.terminate
            server.output.gets_to_end.should eq("")
          ensure
            server.terminate unless server.terminated?
            server.wait
            ["", "-wal", "-shm", "-journal"].each { |suffix| File.delete?("#{database}#{suffix}") }
          end
        end
      end
    end
  {% end %}
end

describe Grant::AssociationRegistry do
  no_values = [] of Grant::Columns::Type

  describe ".scope_renderer?" do
    it "is true for an association with a scope" do
      Grant::AssociationRegistry.scope_renderer?("ScopeMomentOwner", "open_posts").should be_true
    end

    context "at the boundary: the only scoped association of its model" do
      it "is true" do
        Grant::AssociationRegistry.scope_renderer?("ScopeMomentLink", "open_post").should be_true
      end
    end

    context "just past the boundary: no scope, an unknown or empty name, a model without scopes" do
      it "is false" do
        Grant::AssociationRegistry.scope_renderer?("ScopeMomentOwner", "posts").should be_false
        Grant::AssociationRegistry.scope_renderer?("ScopeMomentOwner", "").should be_false
        Grant::AssociationRegistry.scope_renderer?("ScopeMomentPost", "open_posts").should be_false
        Grant::AssociationRegistry.scope_renderer?("", "open_posts").should be_false
      end
    end
  end

  describe ".scope_fragment" do
    it "gives the condition of the scope on the given table name, and its values" do
      sql, values = Grant::AssociationRegistry.scope_fragment("ScopeMomentOwner", "open_posts", "shown").should_not be_nil
      sql.should match(/\Ashown\..state.? = \?\z/)
      values.should eq(["open"])
    end

    context "at the boundary: the only scoped association of its model" do
      it "gives its condition" do
        Grant::AssociationRegistry.scope_fragment("ScopeMomentLink", "open_post", "shown").should_not be_nil
      end
    end

    context "just past the boundary: an association without a scope" do
      it "gives nil" do
        Grant::AssociationRegistry.scope_fragment("ScopeMomentLink", "post", "shown").should be_nil
      end
    end
  end

  describe ".register_scope" do
    it "adds a renderer by hand" do
      Grant::AssociationRegistry.register_scope("ScopeMomentBadge", "by_hand", renderer("1 = 1"))
      Grant::AssociationRegistry.scope_fragment("ScopeMomentBadge", "by_hand", "shown").should eq({"1 = 1", no_values})
    end

    context "at the boundary: a scope that the model declares itself" do
      it "goes before the one of the model" do
        Grant::AssociationRegistry.scope_fragment("ScopeMomentOwner", "links_by_hand", "shown").try(&.last).should eq(["open"])
        Grant::AssociationRegistry.register_scope("ScopeMomentOwner", "links_by_hand", renderer("1 = 0"))
        Grant::AssociationRegistry.scope_fragment("ScopeMomentOwner", "links_by_hand", "shown").should eq({"1 = 0", no_values})
      end
    end

    context "just past the boundary: another association and another model" do
      it "leaves them without a renderer" do
        Grant::AssociationRegistry.register_scope("ScopeMomentBadge", "by_hand", renderer("1 = 1"))
        Grant::AssociationRegistry.scope_fragment("ScopeMomentBadge", "other", "shown").should be_nil
        Grant::AssociationRegistry.scope_fragment("ScopeMomentPost", "by_hand", "shown").should be_nil
      end
    end
  end
end
