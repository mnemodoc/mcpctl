require "./spec_helper"

describe Mcpctl::Paths do
  describe ".config" do
    it "prefers MCPCTL_CONFIG" do
      env = {"MCPCTL_CONFIG" => "/etc/mcp.yml", "XDG_CONFIG_HOME" => "/x"}
      Mcpctl::Paths.config(env, home: "/H").should eq "/etc/mcp.yml"
    end

    it "falls back to XDG_CONFIG_HOME" do
      Mcpctl::Paths.config({"XDG_CONFIG_HOME" => "/x"}, home: "/H").should eq "/x/mcpctl/servers.yml"
    end

    it "falls back to ~/.config when XDG_CONFIG_HOME is unset or empty" do
      Mcpctl::Paths.config({"XDG_CONFIG_HOME" => ""}, home: "/H").should eq "/H/.config/mcpctl/servers.yml"
      Mcpctl::Paths.config({} of String => String, home: "/H").should eq "/H/.config/mcpctl/servers.yml"
    end
  end

  describe ".state" do
    it "lives under XDG_STATE_HOME, else ~/.local/state" do
      Mcpctl::Paths.state({"XDG_STATE_HOME" => "/s"}, home: "/H").should eq "/s/mcpctl/local-scope.json"
      Mcpctl::Paths.state({"XDG_STATE_HOME" => ""}, home: "/H").should eq "/H/.local/state/mcpctl/local-scope.json"
    end
  end

  describe ".expand" do
    it "expands a leading ~/ only" do
      Mcpctl::Paths.expand("~/a/b", home: "/H").should eq "/H/a/b"
      Mcpctl::Paths.expand("/a/~/b", home: "/H").should eq "/a/~/b"
      Mcpctl::Paths.expand("rel", home: "/H").should eq "rel"
    end
  end

  # The directories Claude Code keys a declared project under: its local scope
  # lives under the directory a session opens in, except in a linked worktree,
  # whose sessions read the local scope of the main repository.
  describe ".project_dirs" do
    it "finds every git repository under a /** pattern, nested ones and submodules included" do
      with_tree do |base|
        Dir.mkdir_p(File.join(base, ".git"))
        Dir.mkdir_p(File.join(base, "app", ".git", "objects", "inner", ".git"))
        Dir.mkdir_p(File.join(base, "app", "sub", "nested", ".git"))
        Dir.mkdir_p(File.join(base, "app", "module"))
        File.write(File.join(base, "app", "module", ".git"), "gitdir: ../.git/modules/module\n")
        Dir.mkdir_p(File.join(base, "plain", "deep"))
        Dir.mkdir_p(File.join(base, "elsewhere", "linked", ".git"))
        File.symlink(File.join(base, "elsewhere"), File.join(base, "plain", "link"))
        Dir.mkdir_p(File.join(base, "app", ".bundle", "gems", "vendored", ".git"))

        Mcpctl::Paths.project_dirs("#{base}/**").should eq [
          base,
          File.join(base, "app"),
          File.join(base, "app", "module"),
          File.join(base, "app", "sub", "nested"),
          File.join(base, "elsewhere", "linked"),
        ]
      end
    end

    it "gives a linked worktree as its main repository, once" do
      with_tree do |base|
        Dir.mkdir_p(File.join(base, "main", ".git", "worktrees", "feature"))
        Dir.mkdir_p(File.join(base, "trees", "feature"))
        File.write(File.join(base, "trees", "feature", ".git"), "gitdir: #{base}/main/.git/worktrees/feature\n")
        Dir.mkdir_p(File.join(base, "trees", "relative"))
        File.write(File.join(base, "trees", "relative", ".git"), "gitdir: ../../main/.git/worktrees/relative\n")

        Mcpctl::Paths.project_dirs("#{base}/**").should eq [File.join(base, "main")]
        Mcpctl::Paths.project_dirs(File.join(base, "trees", "feature")).should eq [File.join(base, "main")]
        Mcpctl::Paths.project_dirs(File.join(base, "trees", "relative")).should eq [File.join(base, "main")]
      end
    end

    it "gives any other directory as itself, existing or not" do
      Mcpctl::Paths.project_dirs("/nonexistent/mcpctl").should eq ["/nonexistent/mcpctl"]
    end

    it "refuses a /** pattern whose directory does not exist" do
      expect_raises(Mcpctl::Error, "projects: /nonexistent/mcpctl is not a directory") do
        Mcpctl::Paths.project_dirs("/nonexistent/mcpctl/**")
      end
    end

    # Claude Code keys the local scope by the working directory getcwd(3)
    # gives: the real path, in the case stored on disk.
    it "gives a directory reached through a symlink under its real path" do
      with_tree do |base|
        Dir.mkdir_p(File.join(base, "real", "repo", ".git"))
        File.symlink(File.join(base, "real"), File.join(base, "link"))

        Mcpctl::Paths.project_dirs(File.join(base, "link", "repo")).should eq [File.join(base, "real", "repo")]
        Mcpctl::Paths.project_dirs("#{base}/link/**").should eq [File.join(base, "real", "repo")]
      end
    end
  end
end

private def with_tree(&)
  base = File.realpath(File.tempname("mcpctl-repos-spec").tap { |dir| Dir.mkdir(dir) })
  yield base
ensure
  FileUtils.rm_rf(base) if base
end
