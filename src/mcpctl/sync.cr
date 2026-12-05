module Mcpctl
  # Brings Claude Code and Zed in line with servers.yml. Never prints a value:
  # the report names entries only, since the Zed side may still hold literals.
  class Sync
    MEMBER = "context_servers"

    # Refused: the guard blocked the sync, nothing was written.
    # Pending: changes found in check mode, nothing was written.
    # Clean: both clients already match servers.yml.
    # Applied: changes found and written.
    enum Outcome
      Refused
      Pending
      Clean
      Applied
    end

    # op ('+', '~', '-'), name, entry to add, entry replaced or removed.
    alias ClaudeOp = {Char, String, JSON::Any?, JSON::Any?}

    def initialize(@config : Config, @renderer : Renderer, @zed_settings : String, @claude_json : String,
                   @lookup : Proc(String, String?) = ->(service : String) { Secrets.get(service) },
                   @claude : String? = nil, @out : IO = STDOUT, @err : IO = STDERR, @state : String? = nil)
    end

    def run(check : Bool) : Outcome
      scopes = claude_scopes(root_object(@claude_json, File.read(@claude_json)))
      zed_text = File.read(@zed_settings)
      old_zed = root_object(@zed_settings, zed_text)[MEMBER]?.try(&.as_h?) || {} of String => JSON::Any
      new_zed = @renderer.zed
      new_text = Jsonc.set_member(zed_text, MEMBER, @renderer.zed_block)

      zed_changes = entry_changes(old_zed, new_zed)
      scopes.each { |scope| report(scope.label, scope.ops.map { |op, name, _, _| {op, name} }) }
      report("zed", zed_changes)

      # Each lookup spawns the store's tool: read every entry once for all the checks.
      known = {} of String => String?
      lookup = ->(service : String) { known.has_key?(service) ? known[service] : (known[service] = @lookup.call(service)) }
      errors = Guard.missing_secrets(@config, lookup)
      scopes.each { |scope| errors.concat Guard.dropped(@config, scope.current, scope.desired, lookup).map { |e| "#{scope.label}: #{e}" } }
      errors.concat Guard.dropped(@config, old_zed, new_zed, lookup).map { |e| "zed: #{e}" }
      errors.each { |e| @err.puts "guard: #{e}" }
      return Outcome::Refused unless errors.empty?

      changed = !(scopes.all?(&.ops.empty?) && zed_changes.empty?)
      return changed ? Outcome::Pending : Outcome::Clean if check

      # Local scopes before the user scope: a group moving to projects is only
      # removed from the user scope once its directories have it, so a failed
      # add leaves it where it was. Claude Code accepts a name in both scopes,
      # so the way back to the user scope needs no particular order.
      user, *local = scopes
      local.each { |scope| apply_claude(scope.ops, scope.dir) }
      apply_claude(user.ops)
      save_state(local)
      write_atomically(@zed_settings, new_text, expected: zed_text) unless new_text == zed_text
      changed ? Outcome::Applied : Outcome::Clean
    end

    # One Claude Code scope to bring in line: the user scope (no directory), or
    # the local scope of a directory.
    record ClaudeScope, label : String, dir : String?, current : Hash(String, JSON::Any),
      desired : Hash(String, JSON::Any), ops : Array(ClaudeOp)

    # The user scope first, then each local scope.
    private def claude_scopes(root : Hash(String, JSON::Any)) : Array(ClaudeScope)
      user = root["mcpServers"]?.try(&.as_h?) || {} of String => JSON::Any
      desired = @renderer.claude
      scopes = [ClaudeScope.new("claude", nil, user, desired, claude_operations(user, desired))]
      local = local_servers(root)
      local_targets(local).each do |dir, wanted|
        current = local[dir]? || {} of String => JSON::Any
        scopes << ClaudeScope.new("claude #{dir}", dir, current, wanted, claude_operations(current, wanted))
      end
      scopes
    end

    # Directory -> its local-scope servers, as ~/.claude.json holds them.
    private def local_servers(root : Hash(String, JSON::Any)) : Hash(String, Hash(String, JSON::Any))
      local = {} of String => Hash(String, JSON::Any)
      root["projects"]?.try(&.as_h?).try &.each do |dir, project|
        servers = project["mcpServers"]?.try(&.as_h?)
        local[dir] = servers if servers && !servers.empty?
      end
      local
    end

    # Directory -> the local-scope servers it should end up with. servers.yml
    # owns the local scope of a directory `projects:` declares, as it owns the
    # user scope. Elsewhere it only takes back the servers it declares — a group
    # moved off a directory — and leaves the rest. A declared directory must
    # exist: the CLI writes the local scope from inside it. An undeclared one
    # may be long gone (~/.claude.json keeps every directory ever opened): its
    # servers are left alone, since nothing can run there.
    #
    # "The servers it declares" are those of servers.yml today, plus those the
    # state file says an earlier run wrote there: a server dropped from
    # servers.yml together with its group is still taken back.
    private def local_targets(current : Hash(String, Hash(String, JSON::Any))) : Hash(String, Hash(String, JSON::Any))
      declared = @renderer.claude_local
      @renderer.empty_patterns.each { |pattern| @err.puts "#{pattern} matches no git repository" }
      declared.each_key { |dir| raise Error.new("projects: #{dir} is not a directory") unless Dir.exists?(dir) }
      managed = @config.servers.keys.to_set
      written = load_state
      @kept_state = {} of String => Array(String)
      targets = declared.dup
      current.each do |dir, servers|
        next if declared.has_key?(dir)

        ours = managed + (written[dir]? || [] of String).to_set
        kept = servers.reject { |name, _| ours.includes?(name) }
        next if kept.size == servers.size

        if reason = unreachable(dir)
          @err.puts "claude #{dir}: #{reason}; its servers are left alone"
          # Still ours: a later run may reach the directory again.
          written[dir]?.try { |names| @kept_state[dir] = names }
        else
          targets[dir] = kept
        end
      end
      targets
    end

    # Why the CLI cannot write the local scope of `dir`, if it cannot.
    private def unreachable(dir : String) : String?
      return "no such directory (recreate it and run sync again, or remove its entry from #{@claude_json})" unless Dir.exists?(dir)

      main = Paths.main_worktree(dir)
      "a linked worktree, whose local scope Claude Code keeps under #{main}" unless main == dir
    end

    @kept_state = {} of String => Array(String)

    # Directory -> server names sync wrote at its local scope. No state file
    # (first run, or none configured): only servers.yml's names are ours.
    private def load_state : Hash(String, Array(String))
      path = @state
      return {} of String => Array(String) unless path && File.exists?(path)

      Hash(String, Array(String)).from_json(File.read(path))
    rescue ex : JSON::ParseException
      raise Error.new("#{path}: #{ex.message}")
    end

    # What this run leaves at local scope: the desired servers of each
    # directory it brought in line, and the names of unreachable ones kept.
    private def save_state(scopes : Array(ClaudeScope)) : Nil
      path = @state || return
      state = @kept_state.dup
      scopes.each do |scope|
        dir = scope.dir || next
        names = scope.desired.keys.select { |name| @config.servers.has_key?(name) }
        state[dir] = names unless names.empty?
      end
      Dir.mkdir_p(File.dirname(path))
      tmp = "#{path}.#{Random::Secure.hex(6)}"
      File.write(tmp, state.to_pretty_json)
      File.rename(tmp, path)
    end

    # Errors name the file: two JSON files are read, and a bare "unexpected token"
    # does not say which one.
    private def root_object(path : String, text : String) : Hash(String, JSON::Any)
      root = begin
        Jsonc.parse(text)
      rescue ex : JSON::ParseException | Error
        raise Error.new("#{path}: #{ex.message}")
      end
      root.as_h? || raise Error.new("#{path}: the root of the file is not an object")
    end

    # The servers of a scope are wholly owned by the desired set: anything else is removed.
    # Each operation carries the entry to add and the entry it replaces or removes.
    private def claude_operations(current : Hash(String, JSON::Any), desired : Hash(String, JSON::Any)) : Array(ClaudeOp)
      ops = [] of ClaudeOp
      desired.each do |name, entry|
        next if current[name]? == entry

        ops << {current.has_key?(name) ? '~' : '+', name, entry, current[name]?}
      end
      current.each { |name, entry| ops << {'-', name, nil, entry} unless desired.has_key?(name) }
      ops
    end

    private def entry_changes(old : Hash(String, JSON::Any), new : Hash(String, JSON::Any)) : Array({Char, String})
      changes = [] of {Char, String}
      new.each { |name, entry| changes << {old.has_key?(name) ? '~' : '+', name} unless old[name]? == entry }
      old.each_key { |name| changes << {'-', name} unless new.has_key?(name) }
      changes
    end

    private def report(side : String, changes : Array({Char, String})) : Nil
      if changes.empty?
        @out.puts "#{side}: up to date"
      else
        changes.each { |op, name| @out.puts "#{side}: #{op} #{name}" }
      end
    end

    # Through the CLI, never by writing ~/.claude.json: it is a Seafile symlink
    # that Claude Code rewrites itself — a rename would replace the link.
    # The CLI has no "replace": a `~` is a remove then an add, so a failed add
    # puts the previous entry back rather than leave the server missing.
    # `dir` set: the local scope of that directory, which the CLI only writes
    # from inside it.
    private def apply_claude(ops : Array(ClaudeOp), dir : String? = nil) : Nil
      return if ops.empty?

      claude = @claude || Process.find_executable("claude") || raise Error.new("claude CLI not found in PATH")
      scope = dir ? "local" : "user"
      where = dir ? " (#{dir})" : ""
      ops.each do |op, name, entry, previous|
        unless op == '+'
          raise Error.new("claude mcp remove #{name}#{where} failed") unless cli(claude, ["mcp", "remove", "--scope", scope, name], dir)
        end
        next if entry.nil? || add(claude, scope, name, entry, dir)

        raise Error.new("claude mcp add-json #{name}#{where} failed") unless previous
        restored = add(claude, scope, name, previous, dir)
        raise Error.new("claude mcp add-json #{name}#{where} failed; #{restored ? "the previous entry was restored" : "restoring the previous entry failed too"}")
      end
    end

    private def add(claude : String, scope : String, name : String, entry : JSON::Any, dir : String?) : Bool
      cli(claude, ["mcp", "add-json", "--scope", scope, name, entry.to_json], dir)
    end

    private def cli(command : String, args : Array(String), dir : String? = nil) : Bool
      Process.run(command, args, chdir: dir, output: Process::Redirect::Close, error: @err).success?
    end

    # Same directory, same permissions, then rename: Zed never sees a half-written file.
    # The file was read before the Claude Code calls, seconds ago: if it moved
    # since (a setting saved in Zed), writing would silently revert that change.
    private def write_atomically(path : String, content : String, expected : String) : Nil
      real = File.realpath(path)
      raise Error.new("#{path} changed during the sync: run it again") unless File.read(real) == expected
      # A name of its own per run: two syncs never share a temporary file, and
      # one left by a crash is never reused with its permissions.
      tmp = "#{real}.mcpctl-#{Random::Secure.hex(6)}"
      begin
        # Created owner-only (the file may still hold literal secrets), then
        # given the original permissions, which the umask would otherwise trim.
        File.write(tmp, content, perm: 0o600)
        File.chmod(tmp, File.info(real).permissions)
        File.rename(tmp, real)
      ensure
        File.delete?(tmp)
      end
    end
  end
end
