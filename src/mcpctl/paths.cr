module Mcpctl
  module Paths
    # MCPCTL_CONFIG, then $XDG_CONFIG_HOME/mcpctl/servers.yml, then ~/.config/mcpctl/servers.yml.
    def self.config(env, home : String) : String
      if explicit = env["MCPCTL_CONFIG"]?.presence
        return explicit
      end

      base = env["XDG_CONFIG_HOME"]?.presence || File.join(home, ".config")
      File.join(base, "mcpctl", "servers.yml")
    end

    # What sync wrote at Claude Code's local scope, kept between runs:
    # $XDG_STATE_HOME/mcpctl/local-scope.json, else ~/.local/state/….
    def self.state(env, home : String) : String
      base = env["XDG_STATE_HOME"]?.presence || File.join(home, ".local", "state")
      File.join(base, "mcpctl", "local-scope.json")
    end

    # Expands a leading `~/` only: the generated configs must hold absolute paths.
    def self.expand(path : String, home : String) : String
      path.starts_with?("~/") ? File.join(home, path[2..]) : path
    end

    # The directories Claude Code keys the local scope of a declared project
    # under, sorted. A path ending in `/**` stands for every git repository at
    # or under its directory; any other path stands for itself, existing or not.
    # A linked worktree gives its main repository: Claude Code keeps the local
    # scope of a worktree's sessions under the main repository (verified with
    # claude 2.1.326, while a submodule keeps its own).
    # Every directory comes out as its real path: Claude Code keys the local
    # scope by the working directory getcwd(3) gives, symlinks resolved and in
    # the case stored on disk — `~/projects` would never match `~/PROJECTS`.
    def self.project_dirs(entry : String) : Array(String)
      dirs = entry.ends_with?("/**") ? repositories(entry.rchop("/**")) : [entry]
      dirs.map { |dir| real(main_worktree(dir)) }.uniq!.sort!
    end

    private def self.real(dir : String) : String
      File.realpath(dir)
    rescue File::Error
      # Not there (yet): Sync refuses a declared directory that does not exist.
      dir
    end

    # A `.git` file reading `gitdir: <main>/.git/worktrees/<name>` marks a
    # linked worktree, and gives its main repository; a submodule's points into
    # `.git/modules/` instead. Any other directory gives itself.
    def self.main_worktree(dir : String) : String
      marker = File.join(dir, ".git")
      return dir unless File.file?(marker)

      gitdir = File.read(marker)[/\Agitdir:\s*(.+?)\s*\z/m, 1]?
      return dir unless gitdir

      absolute = Path.new(gitdir).expand(dir).to_s
      absolute[%r{\A(.+)/\.git/worktrees/[^/]+/?\z}, 1]? || dir
    end

    # Every git repository at or under `base`: a directory holding a `.git`
    # directory, or a `.git` file (worktree, submodule). Nested repositories
    # count, since a session can be opened in any of them. The walk never
    # enters a hidden directory (`.git`, `.bundle`: vendored copies nobody
    # opens a session in) and never follows a symlink, which could loop.
    private def self.repositories(base : String) : Array(String)
      raise Error.new("projects: #{base} is not a directory") unless Dir.exists?(base)

      found = [] of String
      walk(base, found)
      found
    end

    private def self.walk(dir : String, found : Array(String)) : Nil
      found << dir if File.exists?(File.join(dir, ".git"))
      Dir.each_child(dir) do |name|
        next if name.starts_with?('.')

        path = File.join(dir, name)
        info = File.info?(path, follow_symlinks: false)
        walk(path, found) if info && info.directory?
      end
    rescue File::Error
      # Unreadable (EACCES, or EPERM from macOS privacy protection) or removed
      # during the walk: no repository a session could be opened in.
    end
  end
end
