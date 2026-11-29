# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "fileutils"
require "stringio"
require_relative "../lib/gem_types"

class MsgCheckTest < Minitest::Test
  RBS = <<~RBS
    module Zz
      class Client
        def initialize: () -> void
        def get: (String key) -> untyped
        def set: (String key, untyped value) -> bool
        def alive?: () -> bool
        def delete: (String key) -> void
      end
    end
  RBS

  def with_sig
    Dir.mktmpdir do |dir|
      sig = File.join(dir, "gems", "zz", "1.2")
      FileUtils.mkdir_p(sig)
      File.write(File.join(sig, "zz.rbs"), RBS)
      yield dir, sig
    end
  end

  def msg(body)
    "Add RBS for zz 1.2\n\n#{body}\n\n## Verification\n\n- ok\n\n## References\n\n- https://example.com/zz/tree/v1.2.0\n"
  end

  def levels(found) = found.map(&:first).tally

  def test_clean_message_passes
    with_sig do |_, sig|
      found = GemTypes::MsgCheck.run(msg("Zz::Client: new, get, set, delete and alive?."), sig: sig, gem: "zz")
      assert_empty found
    end
  end

  def test_format_and_mangled_characters_are_errors
    with_sig do |_, sig|
      text = "Add RBS for zz 1.3\nno blank line\nA &amp; B — Co-Authored-By: x\n"
      errors = GemTypes::MsgCheck.run(text, sig: sig, gem: "zz").select { _1.first == :error }.map(&:last)
      assert(errors.any? { _1.include?("version 1.3") })
      assert(errors.any? { _1.include?("second line") })
      assert(errors.any? { _1.include?("non-ASCII") })
      assert(errors.any? { _1.include?("HTML entity") })
      assert(errors.any? { _1.include?("Co-Authored-By") })
      assert(errors.any? { _1.include?("## Verification") })
    end
  end

  def test_names_not_in_the_rbs_are_flagged
    with_sig do |_, sig|
      found = GemTypes::MsgCheck.run(msg("Zz::Client (get, set, delete, prepare) and cloud_run? and Zz::Client#fetch."), sig: sig, gem: "zz")
      warns = found.map(&:last)
      assert(warns.any? { _1.start_with?("prepare ") })
      assert(warns.any? { _1.start_with?("cloud_run? ") })
      assert(warns.any? { _1.start_with?("Zz::Client#fetch ") })
      refute(warns.any? { _1.start_with?("get ") })
    end
  end

  def test_numbers_must_match_verify_and_live
    with_sig do |dir, sig|
      w = File.join(dir, "w")
      FileUtils.mkdir_p(File.join(w, "evidence"))
      File.write(File.join(w, "evidence", "verify.json"), JSON.generate(checked: { total: 10 }, checks: 99))
      File.write(File.join(w, "evidence", "live.json"), JSON.generate(checked: %w[a b c], unchecked: ["d"]))
      text = msg("- Called every method: 3/4 declarations fail.\n- Suite: 10 examples,\n  98 type checks.")
      errors = GemTypes::MsgCheck.run(text, sig: sig, gem: "zz", workdir: w).select { _1.first == :error }.map(&:last)
      assert_equal ["the message says 98 type checks, verify.json has 99"], errors
    end
  end
end

class ShipTest < Minitest::Test
  def repo
    Dir.mktmpdir do |dir|
      system("git", "init", "-q", "-b", "main", dir, exception: true)
      system("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      system("git", "-C", dir, "checkout", "-q", "-b", "add-zz", exception: true)
      sig = File.join(dir, "gems", "zz", "1.2")
      FileUtils.mkdir_p(sig)
      File.write(File.join(sig, "zz.rbs"), "module Zz\n  def self.get: () -> String\nend\n")
      yield dir, sig
    end
  end

  def test_refuses_changes_outside_the_gem
    repo do |dir, sig|
      File.write(File.join(dir, "README.md"), "x")
      File.write(File.join(dir, "msg"), "Add RBS for zz 1.2\n\nZz.get.\n\n## Verification\n\n## References\n")
      out = StringIO.new
      refute GemTypes::Ship.run(workdir: dir, sig: sig, msg: File.join(dir, "msg"), out: out)
      assert_match(/FAIL  only gems\/zz\/ changed: other changes: README.md/, out.string)
    end
  end

  def test_stops_on_message_errors_before_running_anything
    repo do |dir, sig|
      msg = File.join(dir, "..", "msg-#{File.basename(dir)}")
      File.write(msg, "Add RBS for zz 1.3\n\nZz.get — done.\n")
      out = StringIO.new
      refute GemTypes::Ship.run(workdir: dir, sig: sig, msg: msg, out: out)
      assert_match(/FAIL  msg-check/, out.string)
      refute_match(/bin\/test/, out.string)
    ensure
      File.delete(msg) if msg && File.exist?(msg)
    end
  end
end

class SiblingNotesTest < Minitest::Test
  def build_gem(dir, name, deps)
    spec = Gem::Specification.new do |s|
      s.name = name
      s.version = "1.0.0"
      s.summary = "x"
      s.authors = ["x"]
      s.files = []
      deps.each { s.add_runtime_dependency(_1) }
    end
    Dir.chdir(dir) { Gem::Package.build(spec) }
  end

  def test_runtime_dependencies_in_the_same_batch_get_a_note
    Dir.mktmpdir do |base|
      %w[zzhttp zzcurl].each { FileUtils.mkdir_p(File.join(base, _1)) }
      require "rubygems/package"
      Gem::DefaultUserInteraction.ui = Gem::SilentUI.new
      build_gem(File.join(base, "zzhttp"), "zzhttp", %w[zzcurl json])
      build_gem(File.join(base, "zzcurl"), "zzcurl", [])
      b = GemTypes::Batch.new(%w[zzhttp zzcurl], base: base)
      rs = %w[zzhttp zzcurl].map { GemTypes::Batch::Result.new(gem: _1, workdir: File.join(base, _1), status: "ok") }
      assert_match(/\Azzcurl has no RBS in the collection yet/, b.send(:sibling_notes, rs[0], rs))
      assert_nil b.send(:sibling_notes, rs[1], rs)
    end
  end
end

class MsgCheckPackageTest < Minitest::Test
  def test_package_version_must_be_the_full_version
    Dir.mktmpdir do |dir|
      sig = File.join(dir, "gems", "zz", "1.2")
      FileUtils.mkdir_p(sig)
      File.write(File.join(sig, "zz.rbs"), "module Zz\nend\n")
      w = File.join(dir, "w")
      FileUtils.mkdir_p(w)
      File.write(File.join(w, "zz-1.2.3.gem"), "")
      text = "Add RBS for zz 1.2\n\nThe gem does not ship RBS (no sig/ in the 1.2 package).\n\n## Verification\n\n## References\n"
      errors = GemTypes::MsgCheck.run(text, sig: sig, gem: "zz", workdir: w).select { _1.first == :error }.map(&:last)
      assert_equal ["\"no sig/ in the 1.2 package\": the package is 1.2.3"], errors
    end
  end
end

class UpstreamRbsTest < Minitest::Test
  def test_upstream_sig_dirs_stop_the_run
    Dir.mktmpdir do |w|
      b = GemTypes::Batch.new([], base: w)
      FileUtils.mkdir_p(File.join(w, "repo", "lib"))
      assert_nil b.send(:upstream_rbs, w)
      FileUtils.mkdir_p(File.join(w, "repo", "sig"))
      assert_match(/has repo\/sig\//, b.send(:upstream_rbs, w))
    end
    Dir.mktmpdir do |w|
      b = GemTypes::Batch.new([], base: w)
      %w[a b c d].each do |g|
        FileUtils.mkdir_p(File.join(w, "repo", "gems", g))
        File.write(File.join(w, "repo", "gems", g, "#{g}.gemspec"), "")
        FileUtils.mkdir_p(File.join(w, "repo", "gems", g, "sig")) unless g == "a"
      end
      File.write(File.join(w, "repo_dir"), File.join(w, "repo", "gems", "a"))
      assert_equal "3 of 4 gems in its monorepo keep RBS in sig/: add RBS there", b.send(:upstream_rbs, w)
    end
  end
end

class DoubleHintTest < Minitest::Test
  def test_errors_from_stubbed_methods_are_marked
    Dir.mktmpdir do |dir|
      t = File.join(dir, "t_test.rb")
      File.write(t, "def test_x\n  Foo.stub(:win?, true) do\n    Foo.win?\n  end\n  Foo.other\nend\n")
      err = "1x\t[Foo.win?] ReturnTypeError: expected `::Integer?` but returns `true`\t@ #{t}:3:in `block'"
      assert_match(/test double: the test file stubs win\?/, GemTypes::Verify.double_hint(err))
      other = "1x\t[Foo.other] ReturnTypeError: expected `::Integer` but returns `nil`\t@ #{t}:5:in `test_x'"
      assert_equal "", GemTypes::Verify.double_hint(other)
    end
  end

  def test_code_spans_are_not_claims
    Dir.mktmpdir do |dir|
      sig = File.join(dir, "gems", "zz", "1.2")
      FileUtils.mkdir_p(sig)
      File.write(File.join(sig, "zz.rbs"), "module Zz\n  def self.get: () -> String\nend\n")
      text = "Add RBS for zz 1.2\n\nThe tests stub it (`Zz.stub(:get, 1)`); Zz.get is declared.\n\n## Verification\n\n## References\n"
      assert_empty GemTypes::MsgCheck.run(text, sig: sig, gem: "zz")
    end
  end
end

class DetectAndFixTest < Minitest::Test
  DETECT = File.expand_path("../libexec/detect_test_cmd.rb", __dir__)

  def test_runner_frameworks
    Dir.mktmpdir do |dir|
      repo = File.join(dir, "repo")
      FileUtils.mkdir_p(File.join(repo, "tests"))
      File.write(File.join(dir, "Gemfile"), %(gem "shindo" # development\n))
      assert_equal "bundle exec shindo tests", IO.popen([RbConfig.ruby, DETECT, repo, File.join(dir, "Gemfile")], &:read).strip
      FileUtils.mkdir_p(File.join(repo, "test"))
      File.write(File.join(dir, "Gemfile"), %(gem "sus"\n))
      assert_equal "bundle exec sus", IO.popen([RbConfig.ruby, DETECT, repo, File.join(dir, "Gemfile")], &:read).strip
      File.write(File.join(dir, "Gemfile"), %(gem "probatio", "~> 1.6"\n))
      assert_equal "RUBYLIB=lib bundle exec proba", IO.popen([RbConfig.ruby, DETECT, repo, File.join(dir, "Gemfile")], &:read).strip
    end
  end

  def test_generated_file_from_package
    Dir.mktmpdir do |w|
      root = File.join(w, "repo")
      FileUtils.mkdir_p(File.join(w, "pkg", "lib", "zz"))
      File.write(File.join(w, "pkg", "lib", "zz", "scanner.rb"), "")
      b = GemTypes::Batch.new([], base: "/tmp")
      log = "LoadError:\n  cannot load such file -- #{root}/lib/zz/scanner"
      fix = b.send(:next_fix, log, {}, "bundle exec rspec", [], root: root, pkg: File.join(w, "pkg"))
      assert_equal "generated-from-package", fix[:name]
      assert_includes fix[:pre], "cp "
    end
  end

  def test_rake_task_requires_map_to_gems
    b = GemTypes::Batch.new([], base: "/tmp")
    fix = b.send(:next_fix, "cannot load such file -- standard/rake (LoadError)", {}, "bundle exec rake test", [], gemfile: "")
    assert_equal "standard", fix[:gem]
  end

  def test_mocha1_fix
    b = GemTypes::Batch.new([], base: "/tmp")
    fix = b.send(:next_fix, "spec_helper.rb:46: undefined method `prevent' for class Mocha::Configuration (NoMethodError)", {}, "x", [])
    assert_equal ["mocha1", "mocha", "~> 1.0"], [fix[:name], fix[:gem], fix[:req]]
  end
end

class TestCountsFormatsTest < Minitest::Test
  def test_bacon_probatio_sus_shindo
    c = ->(log) { GemTypes::Verify.test_counts(log).values_at(:total, :failed) }
    assert_equal [149, 23], c.("149 specifications (184 requirements), 0 failures, 23 errors")
    assert_equal [269, 3], c.("269 tests, 411 assertions, 3 failures, 0 pending, 3 files.")
    assert_equal [86, 0], c.("86 passed out of 86 total (170 assertions)")
    assert_equal [86, 6], c.("80 passed 6 failed out of 86 total")
    assert_equal [13, 0], c.("  \e[32m13 succeeded\e[0m in \e[1m0.005\e[22m seconds")
    assert_equal [13, 2], c.("  2 failed, 11 succeeded in 0.01 seconds")
  end
end

class RawBlockAliasTest < Minitest::Test
  def test_aliases_of_block_keeping_methods
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), <<~RUBY)
        module Zq
          module DSL
            def append(name, &blk)
              chain << [name, blk]
            end
            alias use append
            alias_method :add, :append
          end
        end
      RUBY
      assert_equal %w[Zq::DSL#append Zq::DSL#use Zq::DSL#add], GemTypes::DefIndex.new([dir]).raw_block_keys
    end
  end
end

class AcceptedTest < Minitest::Test
  Cfg = Struct.new(:out)

  def test_entries_need_a_reason_and_match
    Dir.mktmpdir do |w|
      cfg = Cfg.new(File.join(w, "evidence"))
      File.write(File.join(w, "accepted.yml"), <<~YAML)
        steep:
          - key: "Foo#bar"
            kind: ArgumentTypeMismatch
            reason: "gem code: Steep infers [:multi] as Array[Symbol]"
        type_errors:
          - match: "[Foo.baz] ArgumentTypeError"
            reason: "negative test: the test passes 42 and expects TypeError"
      YAML
      acc = GemTypes::Verify::Accepted.load(cfg)
      assert GemTypes::Verify::Accepted.find(acc, :steep, "Foo#bar", "ArgumentTypeMismatch")
      refute GemTypes::Verify::Accepted.find(acc, :steep, "Foo#bar", "NoMethod")
      assert GemTypes::Verify::Accepted.find(acc, :type_errors, "1x\t[Foo.baz] ArgumentTypeError: expected ...")
      File.write(File.join(w, "accepted.yml"), "steep:\n  - key: Foo#bar\n    reason: ok\n")
      assert_raises(RuntimeError) { GemTypes::Verify::Accepted.load(cfg) }
    end
  end
end
