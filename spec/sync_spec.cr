require "./spec_helper"

# A throwaway home: servers.yml, Zed settings, ~/.claude.json, and a fake
# `claude` CLI that logs each call and fails `add-json` when told to.
private class Sandbox
  getter dir : String
  getter stdout = IO::Memory.new
  getter stderr = IO::Memory.new

  # `@DIR@` in servers.yml and in the projects JSON stands for the sandbox
  # directory, resolved: the fake CLI logs its working directory with `pwd -P`.
  def initialize(servers_yaml : String, claude_servers : String, zed_text : String, claude_projects : String? = nil)
    temp = File.tempname("mcpctl-sync-spec")
    Dir.mkdir(temp)
    @dir = File.realpath(temp)
    File.write(zed_path, zed_text)
    projects = claude_projects.try { |json| %(, "projects": #{json.gsub("@DIR@", @dir)}) }
    File.write(claude_json, %({"mcpServers": #{claude_servers}#{projects}}))
    File.write(claude_bin, <<-SH, perm: 0o755)
      #!/bin/sh
      case "$*" in *"--scope local"*) echo "[$(pwd -P)] $*" >> "#{log_path}" ;; *) echo "$*" >> "#{log_path}" ;; esac
      if [ -e "#{@dir}/zed-edit" ]; then cat "#{@dir}/zed-edit" > "#{zed_path}"; rm "#{@dir}/zed-edit"; fi
      if [ "$2" = add-json ] && [ -e "#{@dir}/fail-add" ] && printf '%s' "$*" | grep -qF -- "$(cat "#{@dir}/fail-add")"; then exit 1; fi
      exit 0
      SH
    @config = Mcpctl::Config.from_yaml(servers_yaml.gsub("@DIR@", @dir))
  end

  # A project directory inside the sandbox, created.
  def project(name : String) : String
    File.join(@dir, name).tap { |path| Dir.mkdir_p(path) }
  end

  def zed_path
    File.join(@dir, "settings.json")
  end

  def claude_json
    File.join(@dir, "claude.json")
  end

  def claude_bin
    File.join(@dir, "claude")
  end

  def log_path
    File.join(@dir, "claude.log")
  end

  # What sync wrote at local scope, kept between runs.
  def state_path
    File.join(@dir, "state", "local-scope.json")
  end

  # Makes every `add-json` whose arguments contain `marker` fail.
  def fail_add!(marker : String)
    File.write(File.join(@dir, "fail-add"), marker)
  end

  # Simulates the user saving Zed's settings while `claude` runs.
  def edit_zed_during_claude!(text : String)
    File.write(File.join(@dir, "zed-edit"), text)
  end

  def calls : Array(String)
    File.exists?(log_path) ? File.read_lines(log_path) : [] of String
  end

  # Keychain reads, one entry per call: each one spawns `security` in production.
  getter lookups = [] of String

  def sync(keychain = {} of String => String) : Mcpctl::Sync
    renderer = Mcpctl::Renderer.new(@config, home: "/H", mcpctl: "/bin/mcpctl")
    lookup = ->(service : String) { @lookups << service; keychain[service]? }
    Mcpctl::Sync.new(@config, renderer, zed_path, claude_json,
      lookup: lookup, claude: claude_bin, out: @stdout, err: @stderr, state: state_path)
  end

  def cleanup
    FileUtils.rm_rf(@dir)
  end
end

private def sandbox(servers_yaml : String, claude_servers = "{}", zed_text = %({"context_servers": {}}), claude_projects : String? = nil, &)
  box = Sandbox.new(servers_yaml, claude_servers, zed_text, claude_projects)
  yield box
ensure
  box.try &.cleanup
end

private PLAIN = <<-YAML
  servers:
    default:
      plain:
        targets: [claude, zed]
        command: /bin/echo
  YAML

describe Mcpctl::Sync do
  it "refuses to remove a Claude Code entry that holds a literal secret" do
    sandbox(PLAIN, %({"legacy": {"type": "stdio", "command": "/x", "env": {"API_KEY": "literal-s3cret"}}})) do |box|
      box.sync.run(false).should eq Mcpctl::Sync::Outcome::Refused

      box.calls.should be_empty
      box.stderr.to_s.should contain "guard: claude: legacy: env.API_KEY would be dropped but is neither declared in servers.yml nor a keychain secret"
      box.stderr.to_s.should_not contain "literal-s3cret"
    end
  end

  it "refuses to replace a Claude Code entry whose literal header is not in the keychain" do
    yaml = <<-YAML
      servers:
        default:
          obs:
            targets: [claude]
            url: https://obs/mcp
            secret_headers:
              Authorization: mcp.obs
      YAML
    current = %({"obs": {"type": "http", "url": "https://obs/mcp", "headers": {"Authorization": "Bearer old"}}})

    sandbox(yaml, current) do |box|
      box.sync({"mcp.obs" => "Bearer new"}).run(false).should eq Mcpctl::Sync::Outcome::Refused

      box.calls.should be_empty
      box.stderr.to_s.should contain "guard: claude: obs: headers.Authorization would be dropped"
    end
  end

  it "puts the previous Claude Code entry back when adding its replacement fails" do
    sandbox(PLAIN, %({"plain": {"type": "stdio", "command": "/bin/old"}})) do |box|
      box.fail_add!("/bin/echo")

      expect_raises(Mcpctl::Error, "claude mcp add-json plain failed; the previous entry was restored") do
        box.sync.run(false)
      end
      box.calls.should eq [
        "mcp remove --scope user plain",
        %(mcp add-json --scope user plain {"type":"stdio","command":"/bin/echo","args":[]}),
        %(mcp add-json --scope user plain {"type":"stdio","command":"/bin/old"}),
      ]
      File.read(box.zed_path).should eq %({"context_servers": {}})
    end
  end

  it "leaves Zed's settings alone when they changed while the sync ran" do
    sandbox(PLAIN) do |box|
      box.edit_zed_during_claude!(%({"theme": "edited", "context_servers": {}}))

      expect_raises(Mcpctl::Error, "changed during the sync") do
        box.sync.run(false)
      end
      File.read(box.zed_path).should eq %({"theme": "edited", "context_servers": {}})
    end
  end

  it "adds context_servers to a Zed settings file that has none yet" do
    sandbox(PLAIN, zed_text: %({\n  "theme": "x"\n}\n)) do |box|
      box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

      File.read(box.zed_path).should eq <<-JSONC
        {
          "theme": "x",
          "context_servers": {
            "plain": {
              "command": "/bin/echo"
            }
          }
        }

        JSONC
    end
  end

  it "reports pending changes in check mode, and applies nothing" do
    sandbox(PLAIN) do |box|
      box.sync.run(true).should eq Mcpctl::Sync::Outcome::Pending

      box.calls.should be_empty
      File.read(box.zed_path).should eq %({"context_servers": {}})
    end
  end

  it "reports a clean state when both clients already match" do
    sandbox("servers: {}") do |box|
      box.sync.run(true).should eq Mcpctl::Sync::Outcome::Clean
      box.stdout.to_s.should eq "claude: up to date\nzed: up to date\n"
    end
  end

  it "keeps the permissions of Zed's settings even over a stale temporary file" do
    sandbox(PLAIN) do |box|
      File.chmod(box.zed_path, 0o644)
      File.write("#{box.zed_path}.mcpctl-tmp", "stale", perm: 0o600)

      box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

      File.info(box.zed_path).permissions.value.should eq 0o644
      Dir.children(box.dir).select(&.starts_with?("settings.json.")).should eq ["settings.json.mcpctl-tmp"]
    end
  end

  it "reads each keychain entry once per sync" do
    yaml = <<-YAML
      servers:
        default:
          obs:
            targets: [claude, zed]
            url: https://obs/mcp
            secret_headers:
              Authorization: mcp.obs
      YAML
    claude = %({"obs": {"type": "http", "url": "https://obs/mcp", "headers": {"Authorization": "Bearer t"}}})
    zed = %({"context_servers": {"obs": {"url": "https://obs/mcp", "headers": {"Authorization": "Bearer t"}}}})

    sandbox(yaml, claude, zed) do |box|
      box.sync({"mcp.obs" => "Bearer t"}).run(true).should eq Mcpctl::Sync::Outcome::Pending

      box.lookups.should eq ["mcp.obs"]
    end
  end

  it "removes a Claude Code entry whose only values are paths, flags and its type" do
    sandbox(PLAIN, %({"old": {"type": "stdio", "command": "/opt/old", "args": ["--stdio"]}})) do |box|
      box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

      box.calls.should eq [
        %(mcp add-json --scope user plain {"type":"stdio","command":"/bin/echo","args":[]}),
        "mcp remove --scope user old",
      ]
    end
  end

  describe "a group scoped to projects" do
    scoped = <<-YAML
      servers:
        shop:
          db:
            targets: [claude]
            command: /bin/db
      projects:
        shop: [@DIR@/shop]
      YAML
    db = %({"type":"stdio","command":"/bin/db","args":[]})

    it "moves its servers from the user scope to the local scope of each directory" do
      sandbox(scoped, %({"shop-db": #{db}})) do |box|
        dir = box.project("shop")

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

        # Local scopes first: a failed add leaves the user-scope entry in place.
        box.calls.should eq [
          %([#{dir}] mcp add-json --scope local shop-db #{db}),
          "mcp remove --scope user shop-db",
        ]
        box.stdout.to_s.should eq "claude: - shop-db\nclaude #{dir}: + shop-db\nzed: up to date\n"
        JSON.parse(File.read(box.state_path)).should eq JSON.parse(%({"#{dir}": ["shop-db"]}))
      end
    end

    it "keeps the user-scope entry when the local add fails" do
      sandbox(scoped, %({"shop-db": #{db}})) do |box|
        dir = box.project("shop")
        box.fail_add!("--scope local")

        expect_raises(Mcpctl::Error, "claude mcp add-json shop-db (#{dir}) failed") do
          box.sync.run(false)
        end
        box.calls.should eq [%([#{dir}] mcp add-json --scope local shop-db #{db})]
      end
    end

    # A server dropped from servers.yml with its group: only the state of past
    # runs still names it.
    it "takes back what it wrote earlier in a directory no longer declared" do
      projects = %({"@DIR@/old": {"mcpServers": {"gone-db": #{db}, "mine": {"type": "stdio", "command": "/bin/mine"}}}})
      sandbox(PLAIN, claude_projects: projects) do |box|
        old = box.project("old")
        Dir.mkdir_p(File.dirname(box.state_path))
        File.write(box.state_path, %({"#{old}": ["gone-db"]}))

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

        box.calls.select(&.includes?("--scope local")).should eq ["[#{old}] mcp remove --scope local gone-db"]
        JSON.parse(File.read(box.state_path)).should eq JSON.parse("{}")
      end
    end

    # The CLI run from a linked worktree writes the main repository's local
    # scope, so an entry keyed by the worktree cannot be reached.
    it "leaves alone the servers of an entry keyed by a linked worktree" do
      sandbox(scoped, claude_projects: %({"@DIR@/wt": {"mcpServers": {"shop-db": #{db}}}})) do |box|
        box.project("shop")
        wt = box.project("wt")
        box.project("main/.git/worktrees/wt")
        File.write(File.join(wt, ".git"), "gitdir: #{box.dir}/main/.git/worktrees/wt\n")

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

        box.calls.none?(&.starts_with?("[#{wt}]")).should be_true
        box.stderr.to_s.should contain "claude #{wt}: a linked worktree, whose local scope Claude Code keeps under #{box.dir}/main; its servers are left alone"
      end
    end

    it "reports a declared directory already in line as up to date" do
      sandbox(scoped, claude_projects: %({"@DIR@/shop": {"mcpServers": {"shop-db": #{db}}}})) do |box|
        dir = box.project("shop")

        box.sync.run(true).should eq Mcpctl::Sync::Outcome::Clean
        box.stdout.to_s.should eq "claude: up to date\nclaude #{dir}: up to date\nzed: up to date\n"
      end
    end

    # servers.yml owns the local scope of a declared directory, as it owns the
    # user scope; elsewhere it only takes back the servers it declares.
    it "removes local servers servers.yml does not declare there" do
      projects = %({"@DIR@/shop": {"mcpServers": {"shop-db": #{db}, "manual": {"type": "stdio", "command": "/bin/manual"}}},
                    "@DIR@/other": {"mcpServers": {"shop-db": #{db}, "mine": {"type": "stdio", "command": "/bin/mine"}}}})
      sandbox(scoped, claude_projects: projects) do |box|
        shop = box.project("shop")
        other = box.project("other")

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

        box.calls.should eq [
          "[#{shop}] mcp remove --scope local manual",
          "[#{other}] mcp remove --scope local shop-db",
        ]
      end
    end

    it "leaves alone the servers of a directory that no longer exists" do
      sandbox(scoped, claude_projects: %({"@DIR@/gone": {"mcpServers": {"shop-db": #{db}}}})) do |box|
        box.project("shop")

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

        box.calls.map(&.sub(/^\[[^\]]*\] /, "")).should eq [%(mcp add-json --scope local shop-db #{db})]
        box.stderr.to_s.should contain "claude #{box.dir}/gone: no such directory (recreate it and run sync again, or remove its entry from #{box.claude_json}); its servers are left alone"
      end
    end

    it "refuses a declared directory that does not exist, before any change" do
      sandbox(scoped, %({"stale": {"type": "stdio", "command": "/bin/stale"}})) do |box|
        expect_raises(Mcpctl::Error, "projects: #{box.dir}/shop is not a directory") do
          box.sync.run(false)
        end
        box.calls.should be_empty
      end
    end

    it "refuses to remove a local entry that holds a literal secret" do
      projects = %({"@DIR@/shop": {"mcpServers": {"legacy": {"type": "stdio", "command": "/x", "env": {"API_KEY": "literal-s3cret"}}}}})
      sandbox(scoped, claude_projects: projects) do |box|
        dir = box.project("shop")

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Refused

        box.calls.should be_empty
        box.stderr.to_s.should contain "guard: claude #{dir}: legacy: env.API_KEY would be dropped"
        box.stderr.to_s.should_not contain "literal-s3cret"
      end
    end

    it "writes a pattern's servers into every repository under its directory" do
      yaml = "servers:\n  shop:\n    db:\n      targets: [claude]\n      command: /bin/db\nprojects:\n  shop: [@DIR@/work/**]\n"
      sandbox(yaml) do |box|
        a = box.project("work/a")
        b = box.project("work/group/b")
        box.project("work/a/.git")
        box.project("work/group/b/.git")
        box.project("work/notes")

        box.sync.run(false).should eq Mcpctl::Sync::Outcome::Applied

        box.calls.should eq [
          %([#{a}] mcp add-json --scope local shop-db #{db}),
          %([#{b}] mcp add-json --scope local shop-db #{db}),
        ]
      end
    end

    # The directory exists, so nothing is refused; but the group, out of the
    # user scope, now reaches no session at all.
    it "warns about a pattern that matches no git repository" do
      yaml = "servers:\n  shop:\n    db:\n      targets: [claude]\n      command: /bin/db\nprojects:\n  shop: [@DIR@/work/**]\n"
      sandbox(yaml) do |box|
        box.project("work/notes")

        box.sync.run(true).should eq Mcpctl::Sync::Outcome::Clean
        box.stderr.to_s.should contain "projects.shop: #{box.dir}/work/** matches no git repository"
      end
    end
  end
end
