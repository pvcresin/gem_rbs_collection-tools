# frozen_string_literal: true

require "open3"
require "json"
require "shellwords"

module GemTypes
  # The last mile for one gem's RBS in a gem_rbs_collection worktree: the
  # checks CI runs (bin/test, RuboCop, rbs parse, strict_rubocop_config.rb),
  # that only gems/<gem>/ changed, msg-check on the commit message, then the
  # commit (exactly that message, no trailers) and, with push, the push and
  # a check that the remote branch has the commit.
  module Ship
    module_function

    # Variables of the gem's test environment that would make bin/test
    # use the wrong bundle.
    STRIP = %w[BUNDLE_GEMFILE GEM_HOME GEM_PATH RUBYOPT RUBYLIB BUNDLE_BIN_PATH].freeze

    # followup: the subject of a later commit on a branch that already has
    # its "Add RBS for ..." commit (force pushes are refused here), or a
    # file holding that commit's full message; msg is then the updated PR
    # body, still msg-checked.
    def run(workdir:, sig:, msg:, push: false, followup: nil, out: $stdout)
      sig = File.expand_path(sig)
      sigdir = File.directory?(sig) ? sig : File.dirname(sig)
      ver = File.basename(sigdir)
      gem = File.basename(File.dirname(sigdir))
      wt, ok = sh(nil, "git", "-C", sigdir, "rev-parse", "--show-toplevel")
      return fail!(out, "not in a git worktree: #{sigdir}") unless ok

      wt = wt.strip
      branch = sh(wt, "git", "rev-parse", "--abbrev-ref", "HEAD").first.strip
      return fail!(out, "on #{branch}: ship from the add-#{gem} / update-#{gem} branch") if %w[main master HEAD].include?(branch)

      text = File.read(msg, encoding: "UTF-8")
      step(out, "only gems/#{gem}/ changed") do
        lines = sh(wt, "git", "status", "--porcelain", "--untracked-files=all").first.lines.map(&:chomp)
        others = lines.map { _1[3..] }.reject { _1.start_with?("gems/#{gem}/") }
        next "nothing to commit" if lines.empty?
        others.empty? || "other changes: #{others.first(5).join(', ')}"
      end or return false
      step(out, "msg-check") do
        found = MsgCheck.run(text, sig: sigdir, gem: gem, workdir: workdir)
        found.each { |level, m| out.puts "    #{level == :error ? 'ERROR' : 'warn '} #{m}" }
        found.none? { _1.first == :error } || "fix the message"
      end or return false
      step(out, "verify passed (W/evidence/verify.json)") do
        vj = File.join(workdir, "evidence", "verify.json")
        next "no #{vj}: run gem-types verify --workdir W (W is the gem's workdir, not the worktree)" unless File.exist?(vj)

        v = JSON.parse(File.read(vj))
        bad = []
        bad << "exists" unless v["exists"]
        bad << "steep" unless v["steep"]
        bad << "checked run incomplete" if v["suite_complete"] == false
        bad << "type errors not in accepted.yml" unless Array(v.fetch("open_errors", v["errors"])).empty?
        bad << "verify.json is older than the RBS" if Dir[File.join(sigdir, "**", "*.rbs")].any? { File.mtime(_1) > File.mtime(vj) }
        bad.empty? || "#{bad.join(', ')}: fix the RBS or record the reason in W/accepted.yml, then rerun verify"
      end or return false
      step(out, "bin/test gems/#{gem}/#{ver}") { sh(wt, "bin/test", "gems/#{gem}/#{ver}", quiet: true).last || "bin/test failed" } or return false
      step(out, "rubocop gems/#{gem}") { sh(wt, "bundle", "exec", "rubocop", "gems/#{gem}", quiet: true).last || "offenses" } or return false
      files = Dir[File.join(sigdir, "*.rbs")] + Dir[File.join(sigdir, "_test", "*.rbs")]
      step(out, "rbs parse") { sh(wt, "bundle", "exec", "rbs", "parse", *files, quiet: true).last || "parse error" } or return false
      # New gems get the template .rubocop.yml; a gem already in the
      # collection without one keeps it that way (adding it would apply the
      # strict RBS cops to the old version directories too).
      # An in-place update counts its own directory as existing.
      older = Dir[File.join(wt, "gems", gem, "*")].select { File.directory?(_1) && File.basename(_1).match?(/\A\d/) }
      older.select! { _1 != sigdir || !sh(wt, "git", "ls-files", "--", sigdir).first.strip.empty? }
      if older.empty? || File.exist?(File.join(wt, "gems", gem, ".rubocop.yml"))
        step(out, "gems/#{gem}/.rubocop.yml") { File.exist?(File.join(wt, "gems", gem, ".rubocop.yml")) || "missing" } or return false
      else
        out.puts "skip  gems/#{gem}/.rubocop.yml (the gem's existing directories have none)"
      end
      sh(wt, "git", "add", "gems/#{gem}")
      step(out, "strict_rubocop_config.rb") do
        sh(wt, "ruby", ".github/workflows/pr_bot/strict_rubocop_config.rb", quiet: true).last || "rejected"
      end or return false
      step(out, "commit") do
        followup_file = followup && File.file?(followup) ? File.expand_path(followup) : nil
        expected = followup_file ? File.read(followup_file, encoding: "UTF-8") : followup || text
        _, ok = if followup_file then sh(wt, "git", "commit", "-q", "-F", followup_file)
                elsif followup then sh(wt, "git", "commit", "-q", "-m", followup)
                else sh(wt, "git", "commit", "-q", "-F", File.expand_path(msg))
                end
        next "git commit failed" unless ok

        body = sh(wt, "git", "log", "-1", "--format=%B").first
        next "the commit message differs from #{followup ? 'the followup subject' : msg} (a hook or template changed it)" unless body.rstrip == expected.rstrip
        next "the commit has a trailer" if body.match?(/^(Co-authored-by|Signed-off-by):/i)

        true
      end or return false
      return true unless push

      step(out, "push origin #{branch}") do
        _, ok = sh(wt, "git", "push", "-q", "-u", "origin", branch)
        next "git push failed" unless ok

        head = sh(wt, "git", "rev-parse", "HEAD").first.strip
        remote = sh(wt, "git", "ls-remote", "origin", "refs/heads/#{branch}").first.split.first
        next "origin/#{branch} is #{remote.inspect}, HEAD is #{head}" unless remote == head

        main = sh(wt, "git", "rev-parse", "-q", "--verify", "origin/main").first.strip
        base = sh(wt, "git", "merge-base", "HEAD", main.empty? ? "HEAD~1" : main).first.strip
        n = sh(wt, "git", "rev-list", "--count", "#{base}..HEAD").first.strip
        out.puts "      #{branch} #{head[0, 8]} (#{n == '1' ? 'one commit' : "#{n} commits"} on #{base[0, 8]})"
        true
      end
    end

    def step(out, name)
      res = yield
      if res == true
        out.puts "ok    #{name}"
        true
      else
        out.puts "FAIL  #{name}: #{res}"
        false
      end
    end

    def fail!(out, msg)
      out.puts "FAIL  #{msg}"
      false
    end

    # [stdout, success]; quiet keeps the output unless the command fails.
    def sh(dir, *cmd, quiet: false)
      env = STRIP.to_h { [_1, nil] }
      # A C/POSIX locale makes rbs parse fail on non-ASCII comments
      # (sidekiq's), which CI, running with UTF-8, accepts.
      env["LC_ALL"] = "C.UTF-8" unless ENV.values_at("LC_ALL", "LC_CTYPE", "LANG").compact.any? { _1.match?(/utf-?8/i) }
      opts = dir ? { chdir: dir } : {}
      o, s = Open3.capture2e(env, *cmd, **opts)
      $stdout.puts o.lines.last(30).join if quiet && !s.success?
      [o, s.success?]
    end
  end
end
