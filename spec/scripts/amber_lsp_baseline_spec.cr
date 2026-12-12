require "spec"
require "file_utils"
require "random/secure"
require "../../scripts/amber_lsp_baseline"

private PIN   = "ede25163faa5574a0b7d28c83a97eef288d9f272"
private OTHER = "0000000000000000000000000000000000000000"

private def blocking(path : String, rule : String) : GrantLintBaseline::Finding
  GrantLintBaseline::Finding.new(path, rule, "blocking")
end

private def advisory(path : String, rule : String) : GrantLintBaseline::Finding
  GrantLintBaseline::Finding.new(path, rule, "advisory")
end

private def counts_of(list_of_findings : Array(GrantLintBaseline::Finding)) : GrantLintBaseline::CountsByPath
  GrantLintBaseline::CountBlockingFindings.new(GrantLintBaseline::Report.new(list_of_findings)).perform
end

private def baseline_of(counts : GrantLintBaseline::CountsByPath, commit : String = PIN) : GrantLintBaseline::Baseline
  GrantLintBaseline::Baseline.new(commit, counts)
end

private def problems_for(
  list_of_findings : Array(GrantLintBaseline::Finding),
  baseline : GrantLintBaseline::Baseline,
  base_baseline : GrantLintBaseline::Baseline = baseline,
  commit : String = PIN,
) : Array(String)
  GrantLintBaseline::CompareWithBaseline.new(counts_of(list_of_findings), baseline, base_baseline, commit).perform
end

private def three_casts : Array(GrantLintBaseline::Finding)
  Array.new(3) { blocking("src/grant/a.cr", "library/unchecked-cast") }
end

private def three_casts_baseline : GrantLintBaseline::Baseline
  baseline_of({"src/grant/a.cr" => {"library/unchecked-cast" => 3_u32}})
end

describe GrantLintBaseline::CompareWithBaseline do
  describe "#perform" do
    it "passes when every file and rule matches the baseline" do
      list_of_findings = three_casts + [blocking("spec/grant/b_spec.cr", "library/collared-spec")]
      baseline = baseline_of({
        "src/grant/a.cr"       => {"library/unchecked-cast" => 3_u32},
        "spec/grant/b_spec.cr" => {"library/collared-spec" => 1_u32},
      })

      problems_for(list_of_findings, baseline).should be_empty
    end

    context "at the boundary: a file's findings equal its baseline count" do
      it "passes" do
        problems_for(three_casts, three_casts_baseline).should be_empty
      end

      it "passes with no findings and an empty baseline" do
        problems_for([] of GrantLintBaseline::Finding, baseline_of(GrantLintBaseline::CountsByPath.new)).should be_empty
      end

      it "passes when the baseline total equals the base branch's" do
        problems_for(three_casts, three_casts_baseline, three_casts_baseline).should be_empty
      end
    end

    context "just past the boundary: one finding more than the baseline" do
      it "fails and names the file, the rule and both counts" do
        list_of_findings = three_casts + [blocking("src/grant/a.cr", "library/unchecked-cast")]
        list_of_problems = problems_for(list_of_findings, three_casts_baseline)

        list_of_problems.should_not be_empty
        list_of_problems.should eq([
          "src/grant/a.cr: library/unchecked-cast has 4 blocking finding(s), the baseline allows 3; fix the new one(s)",
        ])
      end

      it "fails on one finding in a file the baseline does not list" do
        list_of_findings = three_casts + [blocking("src/grant/new.cr", "library/typed-raise")]

        problems_for(list_of_findings, three_casts_baseline).should eq([
          "src/grant/new.cr: library/typed-raise has 1 blocking finding(s), the baseline allows 0; fix the new one(s)",
        ])
      end

      it "fails on one finding of a rule the file's baseline does not list" do
        list_of_findings = three_casts + [blocking("src/grant/a.cr", "library/swallowed-rescue")]

        problems_for(list_of_findings, three_casts_baseline).should eq([
          "src/grant/a.cr: library/swallowed-rescue has 1 blocking finding(s), the baseline allows 0; fix the new one(s)",
        ])
      end

      it "fails when the baseline total rises one above the base branch's" do
        raised = baseline_of({"src/grant/a.cr" => {"library/unchecked-cast" => 4_u32}})
        list_of_findings = three_casts + [blocking("src/grant/a.cr", "library/unchecked-cast")]

        problems_for(list_of_findings, raised, three_casts_baseline).should eq([
          "library/unchecked-cast: the baseline allows 4 finding(s) in total, the base branch allows 3; the baseline only shrinks",
        ])
      end
    end

    context "when a fix leaves the baseline above today's count" do
      it "fails until the baseline is lowered" do
        problems_for(three_casts[0, 2], three_casts_baseline).should eq([
          "src/grant/a.cr: library/unchecked-cast has 2 blocking finding(s), the baseline still lists 3; lower the baseline (scripts/check_amber_lsp_baseline.cr write)",
        ])
      end

      it "passes once the baseline is lowered, even though it is below the base branch's" do
        lowered = baseline_of({"src/grant/a.cr" => {"library/unchecked-cast" => 2_u32}})

        problems_for(three_casts[0, 2], lowered, three_casts_baseline).should be_empty
      end
    end

    context "when a finding moves from one file to another" do
      it "passes with the baseline moved too, because the rule's total does not rise" do
        moved = baseline_of({
          "src/grant/a.cr" => {"library/unchecked-cast" => 2_u32},
          "src/grant/b.cr" => {"library/unchecked-cast" => 1_u32},
        })
        list_of_findings = three_casts[0, 2] + [blocking("src/grant/b.cr", "library/unchecked-cast")]

        problems_for(list_of_findings, moved, three_casts_baseline).should be_empty
      end
    end

    context "when the amber-lsp commit changes" do
      it "fails while the baseline names a different commit from the one CI built" do
        problems_for(three_casts, three_casts_baseline, commit: OTHER).should eq([
          "The baseline was made by amber-lsp #{PIN}, but CI built #{OTHER}; regenerate it with scripts/check_amber_lsp_baseline.cr write",
        ])
      end

      it "skips the totals check when the base branch's baseline came from an older amber-lsp" do
        older_base = baseline_of({"src/grant/a.cr" => {"library/unchecked-cast" => 1_u32}}, OTHER)

        problems_for(three_casts, three_casts_baseline, older_base).should be_empty
      end
    end
  end
end

describe GrantLintBaseline::CountBlockingFindings do
  describe "#perform" do
    it "counts blocking findings by file and rule" do
      list_of_findings = three_casts + [blocking("spec/grant/b_spec.cr", "library/collared-spec")]

      counts_of(list_of_findings).should eq({
        "src/grant/a.cr"       => {"library/unchecked-cast" => 3_u32},
        "spec/grant/b_spec.cr" => {"library/collared-spec" => 1_u32},
      })
    end

    context "at the boundary: only advisory findings" do
      it "counts nothing" do
        counts_of([advisory("src/grant/a.cr", "library/vague-internal-name")]).should be_empty
      end
    end

    context "just past the boundary: one blocking finding" do
      it "counts it" do
        counts = counts_of([blocking("src/grant/a.cr", "library/typed-raise")])

        counts.should_not be_empty
        counts.should eq({"src/grant/a.cr" => {"library/typed-raise" => 1_u32}})
      end
    end

    context "as each finding is added" do
      it "creates a file's entry on its first finding, a rule's entry on its first finding, and then only increments" do
        list_of_findings = [
          blocking("src/grant/a.cr", "library/typed-raise"),
          blocking("src/grant/a.cr", "library/typed-raise"),
          advisory("src/grant/a.cr", "library/typed-raise"),
          blocking("src/grant/a.cr", "library/unchecked-cast"),
          blocking("src/grant/b.cr", "library/typed-raise"),
        ]

        # Before: no finding, no entry.
        counts_of(list_of_findings[0, 0]).should be_empty
        # The first finding creates the file's entry and the rule's count at 1.
        counts_of(list_of_findings[0, 1]).should eq({"src/grant/a.cr" => {"library/typed-raise" => 1_u32}})
        # A second finding of the same file and rule only increments that count.
        counts_of(list_of_findings[0, 2]).should eq({"src/grant/a.cr" => {"library/typed-raise" => 2_u32}})
        # An advisory finding changes nothing.
        counts_of(list_of_findings[0, 3]).should eq({"src/grant/a.cr" => {"library/typed-raise" => 2_u32}})
        # A new rule in the same file adds a rule entry and leaves the first count alone.
        counts_of(list_of_findings[0, 4]).should eq({"src/grant/a.cr" => {"library/typed-raise" => 2_u32, "library/unchecked-cast" => 1_u32}})
        # After: a new file adds its own entry and leaves the first file's counts alone.
        counts_of(list_of_findings).should eq({
          "src/grant/a.cr" => {"library/typed-raise" => 2_u32, "library/unchecked-cast" => 1_u32},
          "src/grant/b.cr" => {"library/typed-raise" => 1_u32},
        })
      end
    end
  end
end

describe GrantLintBaseline::Baseline do
  describe ".parse" do
    it "reads a baseline file" do
      baseline = GrantLintBaseline::Baseline.parse(%({"amber_lsp_commit": "#{PIN}", "counts": {"src/grant/a.cr": {"library/unchecked-cast": 3}}}))

      baseline.amber_lsp_commit.should eq(PIN)
      baseline.counts.should eq({"src/grant/a.cr" => {"library/unchecked-cast" => 3_u32}})
    end

    context "at the boundary: a count of 0, the smallest" do
      it "reads it" do
        baseline = GrantLintBaseline::Baseline.parse(%({"amber_lsp_commit": "#{PIN}", "counts": {"a.cr": {"r": 0}}}))

        baseline.counts["a.cr"]["r"].should eq(0_u32)
      end
    end

    context "just past the boundary: a document that is not a baseline" do
      it "raises InvalidInput for an empty string" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp baseline is not valid") do
          GrantLintBaseline::Baseline.parse("")
        end
      end

      it "raises InvalidInput for text that is not JSON" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp baseline is not valid") do
          GrantLintBaseline::Baseline.parse("src/grant/a.cr: 3")
        end
      end

      it "raises InvalidInput without amber_lsp_commit" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp baseline is not valid") do
          GrantLintBaseline::Baseline.parse(%({"counts": {}}))
        end
      end

      it "raises InvalidInput without counts" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp baseline is not valid") do
          GrantLintBaseline::Baseline.parse(%({"amber_lsp_commit": "#{PIN}"}))
        end
      end
    end

    context "at the boundary: a count of UInt32::MAX" do
      it "reads it" do
        baseline = GrantLintBaseline::Baseline.parse(%({"amber_lsp_commit": "#{PIN}", "counts": {"a.cr": {"r": 4294967295}}}))

        baseline.counts["a.cr"]["r"].should eq(UInt32::MAX)
      end
    end

    context "just past the boundary: a count of UInt32::MAX + 1" do
      it "raises InvalidInput" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp baseline is not valid") do
          GrantLintBaseline::Baseline.parse(%({"amber_lsp_commit": "#{PIN}", "counts": {"a.cr": {"r": 4294967296}}}))
        end
      end

      it "raises InvalidInput for a negative count" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp baseline is not valid") do
          GrantLintBaseline::Baseline.parse(%({"amber_lsp_commit": "#{PIN}", "counts": {"a.cr": {"r": -1}}}))
        end
      end
    end
  end

  describe "#to_sorted_json" do
    it "writes paths and rules in sorted order and reads back the same counts" do
      baseline = baseline_of({
        "src/b.cr" => {"library/z" => 1_u32, "library/a" => 2_u32},
        "src/a.cr" => {"library/m" => 3_u32},
      })

      json = baseline.to_sorted_json

      json.index!("src/a.cr").should be < json.index!("src/b.cr")
      json.index!("library/a").should be < json.index!("library/z")
      GrantLintBaseline::Baseline.parse(json).counts.should eq(baseline.counts)
    end

    context "at the boundary: a baseline with no files" do
      it "writes empty counts that read back empty" do
        json = baseline_of(GrantLintBaseline::CountsByPath.new).to_sorted_json

        GrantLintBaseline::Baseline.parse(json).counts.should be_empty
      end
    end

    context "just past the boundary: a baseline with one file and one rule" do
      it "writes the one count and reads it back" do
        json = baseline_of({"src/a.cr" => {"library/typed-raise" => 1_u32}}).to_sorted_json
        counts = GrantLintBaseline::Baseline.parse(json).counts

        counts.should_not be_empty
        counts.should eq({"src/a.cr" => {"library/typed-raise" => 1_u32}})
      end
    end
  end
end

describe GrantLintBaseline::Report do
  describe ".parse" do
    it "reads the path, rule and classification of each amber-lsp finding" do
      json = %({"issues": [{"path": "src/grant/a.cr", "line": 3, "column": 5, "classification": "blocking", "rule": "library/typed-raise", "message": "m"}], "blocking_count": 1, "advisory_count": 0})

      report = GrantLintBaseline::Report.parse(json)

      report.list_of_findings.size.should eq(1)
      report.list_of_findings.first.blocking?.should be_true
      report.list_of_findings.first.rule.should eq("library/typed-raise")
    end

    context "at the boundary: a report with no findings" do
      it "reads an empty list" do
        GrantLintBaseline::Report.parse(%({"issues": [], "blocking_count": 0, "advisory_count": 0})).list_of_findings.should be_empty
      end
    end

    context "just past the boundary: a document without the issues list" do
      it "raises InvalidInput" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp report is not valid") do
          GrantLintBaseline::Report.parse(%({"findings": []}))
        end
      end

      it "raises InvalidInput for text that is not JSON" do
        expect_raises(GrantLintBaseline::InvalidInput, "amber-lsp report is not valid") do
          GrantLintBaseline::Report.parse("0 issues (0 blocking, 0 advisory)")
        end
      end
    end
  end
end

private CLI_DIRECTORY = File.join(Dir.tempdir, "grant-amber-lsp-baseline-#{Random::Secure.hex(6)}")
private CLI_BINARY    = File.join(CLI_DIRECTORY, "check_amber_lsp_baseline")

private record CommandResult, exit_code : Int32, output : String, error : String

private def run_checker(list_of_arguments : Array(String)) : CommandResult
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(CLI_BINARY, list_of_arguments, output: output, error: error)
  CommandResult.new(status.exit_code, output.to_s, error.to_s)
end

private def cli_path(name : String) : String
  File.join(CLI_DIRECTORY, name)
end

describe "scripts/check_amber_lsp_baseline.cr" do
  before_all do
    Dir.mkdir_p(CLI_DIRECTORY)
    script = File.expand_path("../../scripts/check_amber_lsp_baseline.cr", __DIR__)
    crystal = ENV.fetch("CRYSTAL", "crystal")
    built = Process.run(crystal, ["build", script, "-o", CLI_BINARY], output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
    raise "could not build #{script}" unless built.success?

    File.write(cli_path("report.json"), GrantLintBaseline::Report.new(three_casts + [blocking("src/grant/a.cr", "library/unchecked-cast")]).to_json)
    File.write(cli_path("three.json"), three_casts_baseline.to_sorted_json)
    File.write(cli_path("not-json.txt"), "0 issues (0 blocking, 0 advisory)\n")
  end

  after_all do
    FileUtils.rm_rf(CLI_DIRECTORY)
  end

  it "exits 1 on a new finding and 0 once the baseline matches" do
    baseline_path = cli_path("written.json")
    File.write(baseline_path, three_casts_baseline.to_sorted_json)

    result = run_checker(["check", cli_path("report.json"), baseline_path, baseline_path, PIN])
    result.exit_code.should eq(1)
    result.output.should contain("src/grant/a.cr: library/unchecked-cast has 4 blocking finding(s), the baseline allows 3")

    run_checker(["write", cli_path("report.json"), baseline_path, PIN]).exit_code.should eq(0)
    run_checker(["check", cli_path("report.json"), baseline_path, baseline_path, PIN]).exit_code.should eq(0)
  end

  context "when it is called the wrong way" do
    it "exits 2 with the usage for no arguments" do
      result = run_checker([] of String)

      result.exit_code.should eq(2)
      result.error.should contain("Usage: check_amber_lsp_baseline check")
    end

    it "exits 2 with the usage for an unknown command" do
      result = run_checker(["compare", cli_path("report.json"), cli_path("three.json"), cli_path("three.json"), PIN])

      result.exit_code.should eq(2)
      result.error.should contain("Usage: check_amber_lsp_baseline check")
    end

    it "exits 2 with the usage for check with one argument too few" do
      result = run_checker(["check", cli_path("report.json"), cli_path("three.json"), cli_path("three.json")])

      result.exit_code.should eq(2)
      result.error.should contain("Usage: check_amber_lsp_baseline check")
    end

    it "exits 2 with the usage for write with one argument too many" do
      result = run_checker(["write", cli_path("report.json"), cli_path("unused.json"), PIN, "extra"])

      result.exit_code.should eq(2)
      result.error.should contain("Usage: check_amber_lsp_baseline check")
      File.exists?(cli_path("unused.json")).should be_false
    end
  end

  context "when a file cannot be read" do
    it "exits 2 for a report that does not exist" do
      result = run_checker(["check", cli_path("missing.json"), cli_path("three.json"), cli_path("three.json"), PIN])

      result.exit_code.should eq(2)
      result.error.should contain("amber-lsp baseline: ")
      result.error.should contain("missing.json")
    end

    it "exits 2 for a baseline that does not exist" do
      result = run_checker(["check", cli_path("report.json"), cli_path("missing.json"), cli_path("three.json"), PIN])

      result.exit_code.should eq(2)
      result.error.should contain("missing.json")
    end

    it "exits 2 for a report that is not JSON" do
      result = run_checker(["check", cli_path("not-json.txt"), cli_path("three.json"), cli_path("three.json"), PIN])

      result.exit_code.should eq(2)
      result.error.should contain("amber-lsp baseline: amber-lsp report is not valid")
    end

    it "exits 2 for a base branch baseline that is not JSON" do
      result = run_checker(["check", cli_path("report.json"), cli_path("three.json"), cli_path("not-json.txt"), PIN])

      result.exit_code.should eq(2)
      result.error.should contain("amber-lsp baseline: amber-lsp baseline is not valid")
    end

    it "exits 2 and writes nothing when write gets a report that is not JSON" do
      result = run_checker(["write", cli_path("not-json.txt"), cli_path("never.json"), PIN])

      result.exit_code.should eq(2)
      result.error.should contain("amber-lsp report is not valid")
      File.exists?(cli_path("never.json")).should be_false
    end
  end
end
